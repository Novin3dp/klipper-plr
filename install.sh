#!/bin/bash
# Klipper PLR installer / updater
set -euo pipefail

R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'; B='\033[0;36m'; N='\033[0m'
info(){ echo -e "${B}==>${N} $1"; }
ok(){ echo -e "${G} OK ${N} $1"; }
warn(){ echo -e "${Y}WARN${N} $1"; }
die(){ echo -e "${R}FAIL${N} $1"; exit 1; }

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN_USER="${SUDO_USER:-$(id -un)}"
USER_HOME="${HOME:-/root}"
if [ "$RUN_USER" != "$(id -un)" ]; then
    passwd_home="$(getent passwd "$RUN_USER" 2>/dev/null | cut -d: -f6 || true)"
    [ -n "$passwd_home" ] && USER_HOME="$passwd_home"
fi

# Detect the printer_data and Klipper locations instead of assuming that both
# live directly under HOME. This covers KIAUH/BTT Pi layouts and FlyOS, where
# Klipper commonly lives in /data/klipper and printer_data in
# /usr/share/printer_data (often exposed through ~/ symlinks).
PRINTER_DATA_DIR="${PLR_PRINTER_DATA_DIR:-}"
if [ -z "$PRINTER_DATA_DIR" ]; then
    DATA_CANDIDATES=("$USER_HOME/printer_data" "/usr/share/printer_data")
    for candidate in /home/*/printer_data; do DATA_CANDIDATES+=("$candidate"); done
    for candidate in "${DATA_CANDIDATES[@]}"; do
        if [ -f "$candidate/config/printer.cfg" ]; then
            PRINTER_DATA_DIR="$(cd "$candidate" && pwd -P)"
            break
        fi
    done
else
    [ -f "$PRINTER_DATA_DIR/config/printer.cfg" ] || die "printer.cfg not found under PLR_PRINTER_DATA_DIR=$PRINTER_DATA_DIR"
    PRINTER_DATA_DIR="$(cd "$PRINTER_DATA_DIR" && pwd -P)"
fi
[ -n "$PRINTER_DATA_DIR" ] || die "Could not locate printer_data/config/printer.cfg. Set PLR_PRINTER_DATA_DIR and retry."

# If root was used directly on a conventional BTT Pi installation (without
# sudo/SUDO_USER), infer the Klipper account from printer_data ownership.
# FlyOS normally owns this directory as root, so its root runtime is retained.
if [ "$RUN_USER" = "root" ] && [ -z "${SUDO_USER:-}" ]; then
    data_owner="$(stat -c '%U' "$PRINTER_DATA_DIR" 2>/dev/null || true)"
    if [ -n "$data_owner" ] && [ "$data_owner" != "root" ] && id "$data_owner" >/dev/null 2>&1; then
        RUN_USER="$data_owner"
        passwd_home="$(getent passwd "$RUN_USER" 2>/dev/null | cut -d: -f6 || true)"
        [ -n "$passwd_home" ] && USER_HOME="$passwd_home"
    fi
fi

KLIPPER_DIR="${PLR_KLIPPER_DIR:-}"
if [ -z "$KLIPPER_DIR" ]; then
    KLIPPER_CANDIDATES=("$USER_HOME/klipper" "/data/klipper" "/opt/klipper")
    for candidate in /home/*/klipper; do KLIPPER_CANDIDATES+=("$candidate"); done
    for candidate in "${KLIPPER_CANDIDATES[@]}"; do
        if [ -f "$candidate/klippy/extras/virtual_sdcard.py" ]; then
            KLIPPER_DIR="$(cd "$candidate" && pwd -P)"
            break
        fi
    done
else
    [ -f "$KLIPPER_DIR/klippy/extras/virtual_sdcard.py" ] || die "Klipper source not found under PLR_KLIPPER_DIR=$KLIPPER_DIR"
    KLIPPER_DIR="$(cd "$KLIPPER_DIR" && pwd -P)"
fi
[ -n "$KLIPPER_DIR" ] || die "Could not locate Klipper source. Set PLR_KLIPPER_DIR and retry."

CONFIG_DIR="${PRINTER_DATA_DIR}/config"
GCODE_DIR="${PRINTER_DATA_DIR}/gcodes"
PLR_DIR="${PRINTER_DATA_DIR}/plr"
PRINTER_CFG="${CONFIG_DIR}/printer.cfg"
MOONRAKER_CFG="${CONFIG_DIR}/moonraker.conf"
SETTINGS_FILE="${PLR_DIR}/install.conf"
SHELL_EXT="${KLIPPER_DIR}/klippy/extras/gcode_shell_command.py"
SHELL_URL="https://raw.githubusercontent.com/dw-0/kiauh/master/kiauh/extensions/gcode_shell_cmd/assets/gcode_shell_command.py"
SHUTDOWN_BIN="$(command -v shutdown 2>/dev/null || true)"
[ -n "$SHUTDOWN_BIN" ] || SHUTDOWN_BIN="/sbin/shutdown"
SUDO_BIN="$(command -v sudo 2>/dev/null || true)"
[ -n "$SUDO_BIN" ] || SUDO_BIN="/usr/bin/sudo"

[ -f "$PRINTER_CFG" ] || die "printer.cfg not found: $PRINTER_CFG"
[ -f "${KLIPPER_DIR}/klippy/extras/virtual_sdcard.py" ] || die "Klipper not found: $KLIPPER_DIR"
[ -d "$CONFIG_DIR" ] || die "Config directory not found: $CONFIG_DIR"

echo ""
echo "============================================================"
echo "  Klipper PLR - Exact Power Loss Recovery"
echo "============================================================"
echo ""
info "Runtime user: $RUN_USER"
info "Klipper source: $KLIPPER_DIR"
info "Printer data: $PRINTER_DATA_DIR"

if ! grep -q "file_position" "${KLIPPER_DIR}/klippy/extras/virtual_sdcard.py" 2>/dev/null; then
    die "This Klipper build does not expose virtual_sdcard.file_position. Update Klipper first."
fi
ok "Klipper file_position support detected"

mkdir -p "$PLR_DIR" "$GCODE_DIR/plr"

# Saved settings are reused by Moonraker's unattended updater. Interactive
# runs always show every setting, using the previous value as the default.
PLR_PIN=""
PLR_PIN_INVERT="1"   # Legacy config used pin: !PIN (active-low).
Z_LIFT=""
DEF_BED="60"
DEF_EXT="240"
PLR_SHUTDOWN="0"
SHUTDOWN_DELAY="3"
if [ -f "$SETTINGS_FILE" ]; then
    # shellcheck disable=SC1090
    . "$SETTINGS_FILE"
fi
PLR_PIN_INVERT="${PLR_PIN_INVERT:-1}"
DEF_BED="${DEF_BED:-60}"
DEF_EXT="${DEF_EXT:-240}"
PLR_SHUTDOWN="${PLR_SHUTDOWN:-0}"
SHUTDOWN_DELAY="${SHUTDOWN_DELAY:-3}"

INTERACTIVE=0
if [[ -t 0 && -t 1 && -r /dev/tty ]]; then INTERACTIVE=1; fi
for arg in "$@"; do
    case "$arg" in
        --non-interactive) INTERACTIVE=0 ;;
        --help|-h)
            echo "Usage: ./install.sh [--non-interactive]"
            echo "Interactive runs ask for printer settings; unattended updates reuse install.conf."
            exit 0
            ;;
        *) die "Unknown option: $arg" ;;
    esac
done

prompt_value() {
    local label="$1" default="$2" variable="$3" answer=""
    if [ -n "$default" ]; then
        read -r -p "$label [$default]: " answer < /dev/tty || true
    else
        read -r -p "$label: " answer < /dev/tty || true
    fi
    answer="${answer:-$default}"
    printf -v "$variable" '%s' "$answer"
}

if [ "$INTERACTIVE" -eq 1 ]; then
    echo ""
    echo "Printer-specific PLR settings"
    echo "Press Enter to keep a value in brackets."
    prompt_value "Power-loss MCU GPIO (e.g. PB2 or host:gpiochip0/gpio260)" "$PLR_PIN" PLR_PIN
    prompt_value "Invert input polarity? (1=active-low, 0=active-high)" "$PLR_PIN_INVERT" PLR_PIN_INVERT
    prompt_value "Safe Z lift in mm (must be measured on this printer)" "$Z_LIFT" Z_LIFT
    prompt_value "Default bed temperature in °C" "$DEF_BED" DEF_BED
    prompt_value "Default nozzle temperature in °C" "$DEF_EXT" DEF_EXT
    prompt_value "Enable safe host shutdown after capture? (1=yes, 0=no)" "$PLR_SHUTDOWN" PLR_SHUTDOWN
    if [ "$PLR_SHUTDOWN" = "1" ]; then
        prompt_value "Seconds to wait before host shutdown" "$SHUTDOWN_DELAY" SHUTDOWN_DELAY
    fi
else
    if [ ! -f "$SETTINGS_FILE" ]; then
        die "No saved settings found for a non-interactive install. Run ./install.sh from an SSH terminal first."
    fi
    ok "Non-interactive mode: reusing saved printer settings"
fi

[[ "$PLR_PIN" =~ ^[A-Za-z0-9_./:-]+$ ]] || die "Invalid PLR_PIN. Use a Klipper pin such as PB2 or host:gpiochip0/gpio260."
[[ "$PLR_PIN_INVERT" =~ ^[01]$ ]] || die "PLR_PIN_INVERT must be 1 (active-low) or 0 (active-high)."
[[ "$Z_LIFT" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "Z_LIFT must be a positive number."
awk -v v="$Z_LIFT" 'BEGIN { exit !(v > 0) }' || die "Z_LIFT must be greater than zero."
[[ "$DEF_BED" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "Default bed temperature must be numeric."
[[ "$DEF_EXT" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "Default nozzle temperature must be numeric."
[[ "$PLR_SHUTDOWN" =~ ^[01]$ ]] || die "PLR_SHUTDOWN must be 1 or 0."
[[ "$SHUTDOWN_DELAY" =~ ^[0-9]+$ ]] || die "Shutdown delay must be a whole number of seconds."

if [ "$PLR_PIN_INVERT" = "1" ]; then PLR_PIN_SPEC="!$PLR_PIN"; else PLR_PIN_SPEC="$PLR_PIN"; fi

# Install the external G-Code Shell Command extension only when needed.
# It is not bundled here because KIAUH is GPL-3.0 licensed.
#
# A local KIAUH checkout is preferred over downloading: it is faster, works
# offline, and matches the version the user already has.
shell_ext_valid() {
    grep -q "load_config_prefix" "$1" 2>/dev/null
}

if [ -f "$SHELL_EXT" ]; then
    ok "gcode_shell_command.py already installed"
else
    installed=0

    for candidate in \
        "${USER_HOME}/kiauh/kiauh/extensions/gcode_shell_cmd/assets/gcode_shell_command.py" \
        "${USER_HOME}/kiauh/resources/gcode_shell_command.py"
    do
        if [ -f "$candidate" ] && shell_ext_valid "$candidate"; then
            info "Using local KIAUH copy..."
            cp "$candidate" "$SHELL_EXT"
            chmod 644 "$SHELL_EXT"
            ok "gcode_shell_command.py installed from ${candidate}"
            installed=1
            break
        fi
    done

    if [ "$installed" -eq 0 ]; then
        info "Downloading gcode_shell_command.py from KIAUH..."
        command -v curl >/dev/null 2>&1 || die "curl is required to download gcode_shell_command.py"
        tmp="$(mktemp)"
        trap 'rm -f "$tmp"' EXIT
        curl -fsSL --retry 3 "$SHELL_URL" -o "$tmp" \
            || die "Could not download gcode_shell_command.py from ${SHELL_URL}"

        if ! shell_ext_valid "$tmp"; then
            echo -e "${R}FAIL${N} The downloaded file is not a valid Klipper extension."
            echo ""
            echo "The KIAUH repository layout may have changed."
            echo "Install the extension manually, then re-run this script:"
            echo ""
            echo "  through KIAUH:  Advanced -> G-Code Shell Command"
            echo ""
            echo "  or, if you already have KIAUH cloned:"
            echo "    cp ~/kiauh/kiauh/extensions/gcode_shell_cmd/assets/gcode_shell_command.py \\"
            echo "       ${SHELL_EXT}"
            echo ""
            exit 1
        fi

        cp "$tmp" "$SHELL_EXT"
        chmod 644 "$SHELL_EXT"
        ok "gcode_shell_command.py installed"
    fi
fi

sed_escape() {
    printf '%s' "$1" | sed 's/[\\&|]/\\&/g'
}

subst(){
    local data_dir_escaped
    data_dir_escaped="$(sed_escape "$PRINTER_DATA_DIR")"
    sed -e "s|__PRINTER_DATA_DIR__|$data_dir_escaped|g" \
        -e "s|__USER_HOME__|$(sed_escape "$USER_HOME")|g" \
        -e "s|__PLR_PIN_SPEC__|$PLR_PIN_SPEC|g" \
        -e "s|__PLR_PIN__|$PLR_PIN|g" \
        -e "s|__Z_LIFT__|$Z_LIFT|g" \
        -e "s|__DEF_BED__|$DEF_BED|g" \
        -e "s|__DEF_EXT__|$DEF_EXT|g" \
        -e "s|__SHUTDOWN_DELAY__|$SHUTDOWN_DELAY|g" \
        -e "s|__SHUTDOWN_BIN__|$(sed_escape "$SHUTDOWN_BIN")|g" \
        -e "s|__SUDO_BIN__|$(sed_escape "$SUDO_BIN")|g" "$1" > "$2"
}

info "Installing PLR files..."
subst "$REPO_DIR/config/plr.cfg" "$CONFIG_DIR/plr.cfg.new"
python3 - "$PRINTER_CFG" "$CONFIG_DIR/plr.cfg.new" <<'PY'
import glob
import os
import re
import sys

root_cfg, plr_cfg = sys.argv[1:3]
seen = set()

def has_respond(path):
    path = os.path.realpath(os.path.expanduser(path))
    if path in seen or os.path.basename(path) == "plr.cfg" or not os.path.isfile(path):
        return False
    seen.add(path)
    try:
        lines = open(path, encoding="utf-8").read().splitlines()
    except OSError:
        return False
    for line in lines:
        if re.match(r"^\s*\[respond\]\s*(?:#.*)?$", line, re.I):
            return True
    for line in lines:
        match = re.match(r"^\s*\[include\s+(.+?)\]\s*(?:#.*)?$", line, re.I)
        if not match:
            continue
        pattern = os.path.expandvars(os.path.expanduser(match.group(1).strip()))
        if not os.path.isabs(pattern):
            pattern = os.path.join(os.path.dirname(path), pattern)
        for included in glob.glob(pattern):
            if has_respond(included):
                return True
    return False

if has_respond(root_cfg):
    text = open(plr_cfg, encoding="utf-8").read()
    text, count = re.subn(r"(?ms)^\[respond\][ \t]*\n.*?(?=^\[|\Z)", "", text, count=1)
    if count:
        open(plr_cfg, "w", encoding="utf-8").write(text)
        print("Existing [respond] section detected in printer.cfg includes; omitted duplicate from plr.cfg.")
PY
subst "$REPO_DIR/scripts/plr_build.sh" "$PLR_DIR/plr_build.sh.new"
subst "$REPO_DIR/scripts/clear_plr.sh" "$PLR_DIR/clear_plr.sh.new"
subst "$REPO_DIR/scripts/plr_shutdown.sh" "$PLR_DIR/plr_shutdown.sh.new"
chmod +x "$PLR_DIR/plr_build.sh.new" "$PLR_DIR/clear_plr.sh.new" "$PLR_DIR/plr_shutdown.sh.new"

if [ -f "$CONFIG_DIR/plr.cfg" ]; then
    cp "$CONFIG_DIR/plr.cfg" "$CONFIG_DIR/plr.cfg.bak.$(date +%Y%m%d_%H%M%S)"
fi
mv "$CONFIG_DIR/plr.cfg.new" "$CONFIG_DIR/plr.cfg"
mv "$PLR_DIR/plr_build.sh.new" "$PLR_DIR/plr_build.sh"
mv "$PLR_DIR/clear_plr.sh.new" "$PLR_DIR/clear_plr.sh"
mv "$PLR_DIR/plr_shutdown.sh.new" "$PLR_DIR/plr_shutdown.sh"
ok "PLR configuration and scripts installed"

# ============================================================
# Safe host shutdown (optional; support both root-run FlyOS and
# non-root KIAUH installations such as BTT Pi).
# ============================================================
SUDOERS_FILE="/etc/sudoers.d/klipper-plr"
SHUTDOWN_BIN="$(command -v shutdown 2>/dev/null || true)"
if [ -z "$SHUTDOWN_BIN" ] || [ ! -x "$SHUTDOWN_BIN" ]; then
    SHUTDOWN_BIN=""
    for candidate in /sbin/shutdown /usr/sbin/shutdown /bin/shutdown; do
        if [ -x "$candidate" ]; then SHUTDOWN_BIN="$candidate"; break; fi
    done
fi

if [ "$PLR_SHUTDOWN" = "1" ]; then
    if [ -z "$SHUTDOWN_BIN" ]; then
        warn "No shutdown command found - safe host shutdown disabled"
        PLR_SHUTDOWN=0
    elif [ "$EUID" -eq 0 ] && [ "$RUN_USER" = "root" ]; then
        ok "Klipper runs as root; shutdown will be invoked directly"
    else
        have_sudo=0
        if [ "$EUID" -eq 0 ]; then
            have_sudo=1
        elif command -v sudo >/dev/null 2>&1; then
            # Check permission for the exact shutdown binary. Testing
            # "sudo -n true" would fail with the deliberately narrow sudoers
            # rule installed below, breaking unattended Moonraker updates.
            if sudo -n -l "$SHUTDOWN_BIN" >/dev/null 2>&1; then
                have_sudo=1
            elif [ "$INTERACTIVE" -eq 1 ]; then
                echo ""
                info "The shutdown rule needs root. You may be asked for your password."
                sudo -v && have_sudo=1
            fi
        fi

        if [ "$have_sudo" -eq 1 ]; then
            tmp_sudo="$(mktemp)"
            printf '%s ALL=(root) NOPASSWD: %s\n' "$RUN_USER" "$SHUTDOWN_BIN" > "$tmp_sudo"
            if [ "$EUID" -eq 0 ]; then
                VISUDO_BIN="$(command -v visudo 2>/dev/null || true)"
                if [ -n "$VISUDO_BIN" ] && "$VISUDO_BIN" -c -f "$tmp_sudo" >/dev/null 2>&1; then
                    install -m 0440 -o root -g root "$tmp_sudo" "$SUDOERS_FILE"
                    ok "Passwordless shutdown rule installed for $RUN_USER"
                else
                    warn "Generated sudoers rule failed validation - shutdown disabled"
                    PLR_SHUTDOWN=0
                fi
            elif sudo visudo -c -f "$tmp_sudo" >/dev/null 2>&1; then
                sudo install -m 0440 -o root -g root "$tmp_sudo" "$SUDOERS_FILE"
                ok "Passwordless shutdown rule installed for $RUN_USER"
            else
                warn "Generated sudoers rule failed validation - shutdown disabled"
                PLR_SHUTDOWN=0
            fi
            rm -f "$tmp_sudo"
        else
            warn "No usable sudo access - safe host shutdown disabled"
            PLR_SHUTDOWN=0
        fi
    fi
fi

cat > "$SETTINGS_FILE" <<EOF
PLR_PIN='$PLR_PIN'
PLR_PIN_INVERT='$PLR_PIN_INVERT'
PLR_SHUTDOWN='$PLR_SHUTDOWN'
SHUTDOWN_DELAY='$SHUTDOWN_DELAY'
Z_LIFT='$Z_LIFT'
DEF_BED='$DEF_BED'
DEF_EXT='$DEF_EXT'
EOF
chmod 600 "$SETTINGS_FILE"

if [ "$PLR_SHUTDOWN" != "1" ]; then
    sed -i \
        -e 's|^\( *\)M118 PLR shutting down host|\1#M118 PLR shutting down host|' \
        -e 's|^\( *\)RUN_SHELL_COMMAND CMD=PLR_SHUTDOWN|\1#RUN_SHELL_COMMAND CMD=PLR_SHUTDOWN|' \
        "${CONFIG_DIR}/plr.cfg"
    ok "Safe shutdown disabled (host stays powered after capture)"
fi

# Add include once, before SAVE_CONFIG.
if ! grep -qE '^\[include[[:space:]]+plr\.cfg\]$' "$PRINTER_CFG"; then
    cp "$PRINTER_CFG" "$PRINTER_CFG.bak.$(date +%Y%m%d_%H%M%S)"
    python3 - "$PRINTER_CFG" <<'PY'
import sys
p=sys.argv[1]
s=open(p,encoding='utf-8').read()
line='[include plr.cfg]\n\n'
marker='#*# <---------------------- SAVE_CONFIG'
if marker in s:
    i=s.index(marker)
    s=s[:i]+line+s[i:]
else:
    s=s.rstrip()+"\n\n"+line
open(p,'w',encoding='utf-8').write(s)
PY
    ok "Added [include plr.cfg]"
else
    ok "[include plr.cfg] already present"
fi

# Patch END_PRINT only if an END_PRINT macro exists.
cp "$REPO_DIR/scripts/patch_end_print.py" "$PLR_DIR/patch_end_print.py"
chmod +x "$PLR_DIR/patch_end_print.py"
set +e
PATCH_OUT=$(python3 "$PLR_DIR/patch_end_print.py" "$CONFIG_DIR")
PATCH_RC=$?
set -e
case "$PATCH_RC" in
    0) ok "END_PRINT patched: $PATCH_OUT" ;;
    2) ok "END_PRINT already contains PLR cleanup: $PATCH_OUT" ;;
    *) warn "No END_PRINT macro was found. Add the PLR cleanup snippet manually." ;;
esac

# Moonraker Update Manager entry.
if [ -f "$MOONRAKER_CFG" ] && ! grep -q '^\[update_manager klipper-plr\]$' "$MOONRAKER_CFG"; then
    cp "$MOONRAKER_CFG" "$MOONRAKER_CFG.bak.$(date +%Y%m%d_%H%M%S)"
    cat >> "$MOONRAKER_CFG" <<EOF

[update_manager klipper-plr]
type: git_repo
path: ${REPO_DIR}
origin: https://github.com/Novin3dp/klipper-plr.git
primary_branch: main
managed_services: klipper
install_script: install.sh
EOF
    ok "Moonraker Update Manager entry added"
fi

# If this installer ran as root for a non-root Klipper account, hand back
# ownership of writable PLR work directories to the account that runs Klipper.
if [ "$EUID" -eq 0 ] && [ "$RUN_USER" != "root" ] && id "$RUN_USER" >/dev/null 2>&1; then
    RUN_GROUP="$(id -gn "$RUN_USER")"
    chown -R "$RUN_USER:$RUN_GROUP" "$PLR_DIR" "$GCODE_DIR/plr"
    ok "PLR writable directories assigned to $RUN_USER"
fi

# Make repository-local installer updates work even if the file was cloned
# without executable metadata.
chmod +x "$REPO_DIR/install.sh" 2>/dev/null || true

info "Installation files are ready."
echo ""
echo "Next: RESTART"
echo "Then: QUERY_BUTTON BUTTON=power_loss"
echo "Then: PLR_STATUS"
echo ""
echo "Before a real print, follow TESTING.md and perform the dry run."
echo ""
