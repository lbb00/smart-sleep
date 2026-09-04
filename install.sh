#!/bin/bash
#
# smart-sleep installer
#

set -e

INSTALL_DIR="$HOME/.local/bin"
LAUNCH_AGENT_DIR="$HOME/Library/LaunchAgents"
SCRIPT_NAME="smart-sleep"
PLIST_NAME="com.smart-sleep.plist"
SUDOERS_FILE="/etc/sudoers.d/smart-sleep"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LOG_FILE="${SMART_SLEEP_LOG:-/tmp/smart-sleep.log}"
LAUNCH_LOG="${LOG_FILE}.launchd"
LAUNCH_DOMAIN="gui/$(id -u)"
LAUNCHCTL_BIN="${SMART_SLEEP_LAUNCHCTL_BIN:-launchctl}"
SLEEP_BIN="${SMART_SLEEP_SLEEP_BIN:-sleep}"
BOOTSTRAP_ATTEMPTS="${SMART_SLEEP_BOOTSTRAP_ATTEMPTS:-5}"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

info()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
error() { echo -e "${RED}[✗]${NC} $1"; exit 1; }

bootstrap_service_with_retry() {
    local attempt=1
    while ! "$LAUNCHCTL_BIN" bootstrap "$LAUNCH_DOMAIN" "$LAUNCH_AGENT_DIR/$PLIST_NAME"; do
        if [ "$attempt" -ge "$BOOTSTRAP_ATTEMPTS" ]; then
            return 1
        fi
        warn "LaunchAgent start failed; retrying (${attempt}/${BOOTSTRAP_ATTEMPTS})..."
        "$SLEEP_BIN" 1
        attempt=$((attempt + 1))
    done
}

if [ "${SMART_SLEEP_INSTALL_SOURCE_ONLY:-0}" = "1" ]; then
    return 0
fi

echo ""
echo "  smart-sleep installer"
echo "  ─────────────────────"
echo ""

# Check macOS
[ "$(uname)" = "Darwin" ] || error "This tool only works on macOS"

# Stop any existing service, including a registered service whose executable is missing.
if "$LAUNCHCTL_BIN" print "$LAUNCH_DOMAIN/com.smart-sleep" > /dev/null 2>&1; then
    warn "Stopping existing smart-sleep service..."
    "$LAUNCHCTL_BIN" bootout "$LAUNCH_DOMAIN/com.smart-sleep" 2>/dev/null || true
fi
"$SLEEP_BIN" 1
if [ -f /tmp/smart-sleep.pid ]; then
    old_pid=$(cat /tmp/smart-sleep.pid 2>/dev/null)
    old_command=$(ps -p "$old_pid" -o command= 2>/dev/null || true)
    case "$old_command" in
        *smart-sleep*" daemon") kill "$old_pid" 2>/dev/null || true ;;
    esac
fi

# Install script
mkdir -p "$INSTALL_DIR"
cp "$SCRIPT_DIR/smart-sleep.sh" "$INSTALL_DIR/$SCRIPT_NAME"
chmod +x "$INSTALL_DIR/$SCRIPT_NAME"
info "Installed $SCRIPT_NAME to $INSTALL_DIR/"

# Configure sudoers for passwordless pmset
if [ ! -f "$SUDOERS_FILE" ]; then
    warn "Configuring passwordless sudo for pmset (requires your password)..."
    echo "$(whoami) ALL = NOPASSWD : /usr/bin/pmset" | sudo tee "$SUDOERS_FILE" > /dev/null
    sudo chmod 440 "$SUDOERS_FILE"
    info "Sudoers configured"
else
    info "Sudoers already configured"
fi

# Install LaunchAgent
mkdir -p "$LAUNCH_AGENT_DIR"
cat > "$LAUNCH_AGENT_DIR/$PLIST_NAME" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.smart-sleep</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${INSTALL_DIR}/${SCRIPT_NAME}</string>
        <string>daemon</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ThrottleInterval</key>
    <integer>30</integer>
    <key>EnvironmentVariables</key>
    <dict>
        <key>SMART_SLEEP_LOG</key>
        <string>${LOG_FILE}</string>
    </dict>
    <key>StandardOutPath</key>
    <string>${LAUNCH_LOG}</string>
    <key>StandardErrorPath</key>
    <string>${LAUNCH_LOG}</string>
</dict>
</plist>
EOF
info "LaunchAgent installed"

# Start service
bootstrap_service_with_retry
info "Service started"

# Add to PATH hint
if ! echo "$PATH" | grep -q "$INSTALL_DIR"; then
    echo ""
    warn "Add $INSTALL_DIR to your PATH for easy access:"
    echo "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zshrc"
fi

echo ""
info "Installation complete!"
echo ""
echo "  Usage:"
echo "    smart-sleep status     # Check status"
echo "    smart-sleep start      # Start or re-enable service"
echo "    smart-sleep timer      # Disable sleep for 1 hour"
echo "    smart-sleep timer-off  # Cancel timer"
echo "    smart-sleep stop       # Stop daemon"
echo ""
echo "  Logs: $LOG_FILE"
echo ""
