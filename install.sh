#!/usr/bin/env bash
#
# install.sh — install lang2lang with all dependencies (Wayland edition).
#
# Usage:
#   ./install.sh              # full install (system packages + uv + sync + ydotool daemon)
#   ./install.sh --no-system  # skip system packages (needs sudo)
#   ./install.sh --no-uv      # skip uv installation
#   ./install.sh --no-daemon  # skip ydotool daemon / udev / group setup
#
set -euo pipefail

# ---------- colors ----------
if [[ -t 1 ]]; then
    RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; BLUE=$'\e[34m'; NC=$'\e[0m'
else
    RED=''; GREEN=''; YELLOW=''; BLUE=''; NC=''
fi

info()  { printf '%s==>%s %s\n' "$BLUE" "$NC" "$*"; }
ok()    { printf '%s✔%s %s\n' "$GREEN" "$NC" "$*"; }
warn()  { printf '%s⚠%s %s\n' "$YELLOW" "$NC" "$*"; }
err()   { printf '%s✘%s %s\n' "$RED" "$NC" "$*" >&2; }
die()   { err "$*"; exit 1; }

# ---------- argument parsing ----------
DO_SYSTEM=1
DO_UV=1
DO_DAEMON=1
for arg in "$@"; do
    case "$arg" in
        --no-system) DO_SYSTEM=0 ;;
        --no-uv)     DO_UV=0 ;;
        --no-daemon) DO_DAEMON=0 ;;
        -h|--help)
            sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "Unknown argument: $arg" ;;
    esac
done

# ---------- sanity checks ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

[[ -f "pyproject.toml" ]] || die "pyproject.toml not found in $SCRIPT_DIR — run this script from the project directory."
[[ -f "lang2lang.py" ]]  || die "lang2lang.py not found in $SCRIPT_DIR."

if [[ "$(uname -s)" != "Linux" ]]; then
    die "This script targets Linux (detected: $(uname -s))."
fi

# Detect distribution
DISTRO=""
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    DISTRO_ID="${ID:-}"
    DISTRO_LIKE="${ID_LIKE:-}"
else
    DISTRO_ID=""; DISTRO_LIKE=""
fi

detect_pkg_family() {
    case " $DISTRO_ID $DISTRO_LIKE " in
        *" debian "*|*" ubuntu "*|*" linuxmint "*|*" pop "*|*" elementary "*) echo "debian" ;;
        *" fedora "*|*" rhel "*|*" centos "*|*" nobara "*)                    echo "fedora" ;;
        *" arch "*|*" archlinux "*|*" manjaro "*|*" endeavouros "*)             echo "arch" ;;
        *" opensuse "*|*" suse "*)                                             echo "suse" ;;
        *)                                                                     echo "unknown" ;;
    esac
}
PKG_FAMILY="$(detect_pkg_family)"

# ---------- check required system dependencies ----------
REQUIRED_BINS=(gsettings gdbus wl-copy wl-paste ydotool ydotoold)
OPTIONAL_BINS=(paplay)

missing_bins=()
for b in "${REQUIRED_BINS[@]}"; do
    command -v "$b" >/dev/null 2>&1 || missing_bins+=("$b")
done

# GNOME Shell + Shyriiwook check
check_shyriiwook() {
    if ! command -v gdbus >/dev/null 2>&1; then
        return 1
    fi
    local out
    out="$(gdbus introspect --session \
        --dest org.gnome.Shell \
        --object-path /me/madhead/Shyriiwook 2>&1 || true)"
    if [[ "$out" == *"me.madhead.Shyriiwook"* ]]; then
        return 0
    fi
    return 1
}

# ---------- detect ydotool version / syntax ----------
detect_ydotool_version() {
    # 0.1.x: no --version, prints "Unknown tool: --version"
    # 1.x:   supports -V / --version
    if command -v ydotool >/dev/null 2>&1; then
        local out
        out="$(ydotool -V 2>&1 || true)"
        if [[ "$out" =~ ^ydotool\ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
            echo "${BASH_REMATCH[1]}"
            return 0
        fi
    fi
    # fall back to package manager
    if command -v dpkg >/dev/null 2>&1; then
        local ver
        ver="$(dpkg -l ydotool 2>/dev/null | awk '/^ii/ {print $3; exit}')"
        [[ -n "$ver" ]] && { echo "$ver"; return 0; }
    fi
    echo "unknown"
}

# ---------- install system packages ----------
install_system_packages() {
    info "Installing system packages (family: ${PKG_FAMILY})..."

    local need_sudo=0
    [[ "$(id -u)" -ne 0 ]] && need_sudo=1
    local SUDO=""
    [[ $need_sudo -eq 1 ]] && SUDO="sudo"

    case "$PKG_FAMILY" in
        debian)
            $SUDO apt-get update
            $SUDO apt-get install -y \
                wl-clipboard ydotool pulseaudio-utils libglib2.0-bin \
                curl ca-certificates
            ;;
        fedora)
            $SUDO dnf install -y \
                wl-clipboard ydotool pulseaudio-utils glib2 \
                curl ca-certificates
            ;;
        arch)
            $SUDO pacman -Sy --needed --noconfirm \
                wl-clipboard ydotool libpulse glib2 \
                curl ca-certificates
            ;;
        suse)
            $SUDO zypper install -y \
                wl-clipboard ydotool pulseaudio-utils glib2-tools \
                curl ca-certificates
            ;;
        *)
            warn "Unknown distribution. Install these manually:"
            warn "  wl-clipboard, ydotool, pulseaudio-utils (paplay), glib2 (gsettings/gdbus)"
            return 1
            ;;
    esac
    ok "System packages installed."
}

if [[ $DO_SYSTEM -eq 1 ]]; then
    if [[ ${#missing_bins[@]} -gt 0 ]]; then
        warn "Missing utilities: ${missing_bins[*]}"
        install_system_packages || warn "Automatic install failed — please install manually."
    else
        ok "System dependencies are already present."
    fi
else
    info "Skipping system package installation (--no-system)."
fi

# ---------- ydotool daemon setup ----------
setup_ydotool_daemon() {
    info "Setting up ydotool daemon..."

    if ! command -v ydotoold >/dev/null 2>&1; then
        warn "ydotoold not found — skipping daemon setup. Install ydotool first."
        return 1
    fi

    # 1. udev rule for /dev/uinput
    local udev_rule="/etc/udev/rules.d/99-uinput.rules"
    if [[ ! -f "$udev_rule" ]]; then
        echo 'KERNEL=="uinput", GROUP="input", MODE="0660"' | sudo tee "$udev_rule" >/dev/null
        sudo udevadm control --reload
        sudo udevadm trigger
        ok "Created udev rule: $udev_rule"
    else
        ok "udev rule already exists: $udev_rule"
    fi

    # 2. Add user to input group
    if id -nG "$USER" | grep -qw input; then
        ok "User $USER is already in the 'input' group."
    else
        sudo usermod -aG input "$USER"
        warn "Added $USER to the 'input' group."
        warn "You must log out and back in for this to take effect."
    fi

    # 3. user systemd service
    local service_dir="$HOME/.config/systemd/user"
    local service_file="$service_dir/ydotool.service"
    mkdir -p "$service_dir"
    if [[ ! -f "$service_file" ]]; then
        cat > "$service_file" <<'EOF'
[Unit]
Description=ydotool user daemon
[Service]
ExecStart=/usr/bin/ydotoold --socket-perm=0660
Restart=always
[Install]
WantedBy=default.target
EOF
        systemctl --user daemon-reload
        systemctl --user enable --now ydotool
        ok "Created and started ydotool.service"
    else
        ok "ydotool.service already exists"
        systemctl --user daemon-reload
        systemctl --user restart ydotool || true
    fi

    # 4. Check daemon status
    if systemctl --user is-active --quiet ydotool; then
        ok "ydotoold is running."
    else
        warn "ydotoold is not running. Start it with: systemctl --user start ydotool"
    fi

    # 5. Check /dev/uinput permissions
    if [[ -e /dev/uinput ]]; then
        local perms
        perms="$(stat -c '%A %U:%G' /dev/uinput 2>/dev/null || true)"
        if [[ "$perms" == *"input"* ]]; then
            ok "/dev/uinput permissions: $perms"
        else
            warn "/dev/uinput permissions look unusual: $perms"
            warn "You may need to reboot or re-plug the uinput module."
        fi
    else
        warn "/dev/uinput does not exist. Is the uinput module loaded?"
        warn "Try: sudo modprobe uinput"
    fi
}

if [[ $DO_DAEMON -eq 1 ]]; then
    setup_ydotool_daemon || warn "ydotool daemon setup incomplete — see warnings above."
else
    info "Skipping ydotool daemon setup (--no-daemon)."
fi

# ---------- install uv ----------
install_uv() {
    if command -v uv >/dev/null 2>&1; then
        ok "uv already installed: $(uv --version)"
        return 0
    fi

    info "Installing uv..."

    if command -v pipx >/dev/null 2>&1; then
        info "Found pipx — using pipx install uv."
        pipx install uv
    else
        info "Installing uv via the official script."
        curl -LsSf https://astral.sh/uv/install.sh | sh
    fi

    # Update PATH for the current session
    export PATH="$HOME/.local/bin:$PATH"

    if ! command -v uv >/dev/null 2>&1; then
        for p in "$HOME/.local/bin/uv" "$HOME/.cargo/bin/uv" "/usr/local/bin/uv"; do
            if [[ -x "$p" ]]; then
                export PATH="$(dirname "$p"):$PATH"
                break
            fi
        done
    fi

    command -v uv >/dev/null 2>&1 || die "uv was installed but is not on PATH. Add ~/.local/bin to PATH and re-run the script."

    ok "uv installed: $(uv --version)"
}

if [[ $DO_UV -eq 1 ]]; then
    install_uv
else
    command -v uv >/dev/null 2>&1 || die "uv not found and installation was skipped (--no-uv)."
    info "Skipping uv installation (--no-uv)."
fi

# ---------- check Python 3.12 ----------
info "Checking Python 3.12..."
if ! uv python list 2>/dev/null | grep -q '^cpython-3\.12'; then
    info "Python 3.12 not found in uv — installing it."
    uv python install 3.12
fi
ok "Python 3.12 is available."

# ---------- install project dependencies ----------
info "Syncing project environment (uv sync)..."
uv sync
ok "Project environment is synced."

# ---------- check error.wav ----------
if [[ ! -f "$SCRIPT_DIR/error.wav" ]]; then
    warn "error.wav not found in $SCRIPT_DIR — the error sound will be silently skipped."
fi

# ---------- check GNOME/Shyriiwook ----------
info "Checking GNOME Shyriiwook extension..."
if check_shyriiwook; then
    ok "Shyriiwook is reachable via D-Bus."
else
    warn "Could not confirm that Shyriiwook is available."
    warn "Make sure the extension is installed:"
    warn "  https://github.com/madhead/shyriiwook"
    warn "and that more than one input source is configured in GNOME."
fi

# ---------- ydotool version / syntax check ----------
YDOTOOL_VER="$(detect_ydotool_version)"
info "Detected ydotool version: $YDOTOOL_VER"
case "$YDOTOOL_VER" in
    0.1.*)
        ok "ydotool 0.1.x detected — the script uses 'ydotool key ctrl+v' (correct)."
        ;;
    1.*)
        warn "ydotool 1.x detected — the script uses 0.1.x syntax ('ctrl+v')."
        warn "If pasting types '2442' instead of pasting, change the ydotool call in lang2lang.py to:"
        warn "  ydotool key 29:1 47:1 47:0 29:0"
        ;;
    *)
        warn "Could not determine ydotool version. If pasting types '2442', check the syntax in lang2lang.py."
        ;;
esac

# ---------- summary ----------
echo
ok "Installation complete."
echo
printf 'Manual test (select some text with the mouse, then run):\n'
printf '  %s\n' "uv run python lang2lang.py --convert en"
printf '  %s\n' "uv run python lang2lang.py --convert ru"
printf '  %s\n' "uv run python lang2lang.py --convert ua"
echo
printf 'Assign hotkeys in GNOME (prefer Super+Alt+<key> to avoid stuck-modifier issues):\n'
printf '  Settings → Keyboard → Keyboard Shortcuts → Custom Shortcuts\n'
printf 'Example command:\n'
printf '  %s\n' "$HOME/.local/bin/uv run $SCRIPT_DIR/.venv/bin/python $SCRIPT_DIR/lang2lang.py --convert ru"
echo
printf 'Logs: %s\n' "/tmp/lang2lang.log"
echo
printf 'If this is a fresh install, log out and back in so the input group takes effect.\n'
