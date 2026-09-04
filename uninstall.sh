#!/bin/bash
#
# smart-sleep uninstaller
#

INSTALL_DIR="$HOME/.local/bin"
LAUNCH_AGENT_DIR="$HOME/Library/LaunchAgents"
SCRIPT_NAME="smart-sleep"
PLIST_NAME="com.smart-sleep.plist"
SUDOERS_FILE="/etc/sudoers.d/smart-sleep"
STATE_FILE="${HOME}/.local/state/smart-sleep/state"
LEGACY_STATE_FILE="/tmp/smart-sleep.state"
LOG_FILE="${SMART_SLEEP_LOG:-/tmp/smart-sleep.log}"
LAUNCH_DOMAIN="gui/$(id -u)"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }

echo ""
echo "  smart-sleep uninstaller"
echo "  ───────────────────────"
echo ""

# Stop service
if launchctl print "$LAUNCH_DOMAIN/com.smart-sleep" > /dev/null 2>&1; then
    launchctl bootout "$LAUNCH_DOMAIN/com.smart-sleep" 2>/dev/null
    info "Service stopped"
fi
sleep 1
if [ -f /tmp/smart-sleep.pid ]; then
    old_pid=$(cat /tmp/smart-sleep.pid 2>/dev/null)
    old_command=$(ps -p "$old_pid" -o command= 2>/dev/null || true)
    case "$old_command" in
        *smart-sleep*" daemon") kill "$old_pid" 2>/dev/null || true ;;
    esac
fi

# Restore sleep settings. Keep the snapshot if any command fails.
[ -f "$STATE_FILE" ] || STATE_FILE="$LEGACY_STATE_FILE"
restore_failed=0
if [ -f "$STATE_FILE" ]; then
    orig_disablesleep=$(grep '^ORIG_DISABLESLEEP=' "$STATE_FILE" | cut -d= -f2 | tr -cd '0-9')
    orig_displaysleep=$(grep '^ORIG_DISPLAYSLEEP=' "$STATE_FILE" | cut -d= -f2 | tr -cd '0-9')
    orig_battery=$(grep '^ORIG_BATTERY_DISPLAYSLEEP=' "$STATE_FILE" | cut -d= -f2 | tr -cd '0-9')
    orig_ac=$(grep '^ORIG_AC_DISPLAYSLEEP=' "$STATE_FILE" | cut -d= -f2 | tr -cd '0-9')
    orig_ups=$(grep '^ORIG_UPS_DISPLAYSLEEP=' "$STATE_FILE" | cut -d= -f2 | tr -cd '0-9')
    orig_disablesleep="${orig_disablesleep:-0}"
    sudo /usr/bin/pmset -a disablesleep "$orig_disablesleep" || restore_failed=1
    if [ -n "$orig_displaysleep" ]; then
        sudo /usr/bin/pmset -a displaysleep "$orig_displaysleep" || restore_failed=1
    else
        [ -z "$orig_battery" ] || sudo /usr/bin/pmset -b displaysleep "$orig_battery" || restore_failed=1
        [ -z "$orig_ac" ] || sudo /usr/bin/pmset -c displaysleep "$orig_ac" || restore_failed=1
        [ -z "$orig_ups" ] || sudo /usr/bin/pmset -u displaysleep "$orig_ups" || restore_failed=1
    fi
fi

if [ "$restore_failed" -ne 0 ]; then
    warn "Power settings were not fully restored; keeping $STATE_FILE"
    exit 1
fi
rm -f "$STATE_FILE"
info "Sleep settings restored"

# Remove files
plist_path="$LAUNCH_AGENT_DIR/$PLIST_NAME"
if [ -f "$plist_path" ]; then
    rm "$plist_path" && info "LaunchAgent removed"
fi
[ -f "$INSTALL_DIR/$SCRIPT_NAME" ] && rm "$INSTALL_DIR/$SCRIPT_NAME" && info "Script removed"
[ -f "/tmp/smart-sleep.pid" ] && rm "/tmp/smart-sleep.pid"
[ -f "/tmp/smart-sleep.lock" ] && rm "/tmp/smart-sleep.lock"
[ -f "$LOG_FILE" ] && rm "$LOG_FILE" && info "Log removed"
[ -f "${LOG_FILE}.old" ] && rm "${LOG_FILE}.old"
[ -f "${LOG_FILE}.launchd" ] && rm "${LOG_FILE}.launchd"

# Remove sudoers
if [ -f "$SUDOERS_FILE" ]; then
    warn "Removing sudoers config (requires your password)..."
    sudo rm "$SUDOERS_FILE"
    info "Sudoers cleaned up"
fi

echo ""
info "Uninstall complete!"
echo ""
