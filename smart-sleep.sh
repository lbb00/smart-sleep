#!/bin/bash
#
# smart-sleep - Intelligent clamshell mode manager for macOS
#
# Automatically manages sleep behavior based on external display
# and lid state. Keeps your Mac awake in clamshell mode without
# requiring a power adapter.
#
# https://github.com/lbb00/smart-sleep
# License: Unlicense (public domain)

set -o pipefail
# Intentionally do NOT use set -e: in daemon mode, transient command failures
# (e.g. ioreg, pmset) should not exit the process; we want resilience.

# ─── Configuration ───────────────────────────────────────────────
CONFIG_FILE="${HOME}/.config/smart-sleep/config"
LOG_FILE="${SMART_SLEEP_LOG:-/tmp/smart-sleep.log}"
LOG_MAX_SIZE=1048576  # 1MB max log size before rotation
STATE_DIR="${SMART_SLEEP_STATE_DIR:-${HOME}/.local/state/smart-sleep}"
STATE_FILE="${SMART_SLEEP_STATE_FILE:-${STATE_DIR}/state}"
PID_FILE="${SMART_SLEEP_PID_FILE:-/tmp/smart-sleep.pid}"
LOCK_FILE="${SMART_SLEEP_LOCK_FILE:-/tmp/smart-sleep.lock}"
PMSET_BIN="${SMART_SLEEP_PMSET_BIN:-/usr/bin/pmset}"
SUDO_BIN="${SMART_SLEEP_SUDO_BIN:-/usr/bin/sudo}"
IOREG_BIN="${SMART_SLEEP_IOREG_BIN:-/usr/sbin/ioreg}"
SYSTEM_PROFILER_BIN="${SMART_SLEEP_SYSTEM_PROFILER_BIN:-/usr/sbin/system_profiler}"
SHLOCK_BIN="${SMART_SLEEP_SHLOCK_BIN:-/usr/bin/shlock}"
LAUNCHCTL_BIN="${SMART_SLEEP_LAUNCHCTL_BIN:-/bin/launchctl}"
PS_BIN="${SMART_SLEEP_PS_BIN:-/bin/ps}"
VERSION="1.1.0"

# Defaults (overridden by config file)
INTERVAL="${SMART_SLEEP_INTERVAL:-5}"
DISPLAY_SLEEP="${SMART_SLEEP_DISPLAY_SLEEP:-10}"
ORIGINAL_DISABLESLEEP="${SMART_SLEEP_ORIGINAL_DISABLESLEEP:-0}"
ORIGINAL_DISPLAYSLEEP="${SMART_SLEEP_ORIGINAL_DISPLAYSLEEP:-10}"
ORIGINAL_BATTERY_DISPLAYSLEEP=""
ORIGINAL_AC_DISPLAYSLEEP=""
ORIGINAL_UPS_DISPLAYSLEEP=""

is_positive_integer() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

is_non_negative_integer() {
    [[ "$1" =~ ^[0-9]+$ ]]
}

# Load config file if exists (called every loop for hot-reload)
load_config() {
    if [ -f "$CONFIG_FILE" ]; then
        local new_interval new_displaysleep
        new_interval=$(grep '^INTERVAL=' "$CONFIG_FILE" 2>/dev/null | cut -d= -f2)
        new_displaysleep=$(grep '^DISPLAY_SLEEP=' "$CONFIG_FILE" 2>/dev/null | cut -d= -f2)

        if [ -n "$new_interval" ] && [ "$new_interval" != "$INTERVAL" ]; then
            if is_positive_integer "$new_interval"; then
                INTERVAL="$new_interval"
                log "Config reloaded: interval=${INTERVAL}s"
            else
                log "Ignoring invalid INTERVAL value in config: ${new_interval}"
            fi
        fi
        if [ -n "$new_displaysleep" ] && [ "$new_displaysleep" != "$DISPLAY_SLEEP" ]; then
            if is_non_negative_integer "$new_displaysleep"; then
                DISPLAY_SLEEP="$new_displaysleep"
                APPLIED_DISPLAY_SLEEP=""
                log "Config reloaded: displaysleep=${DISPLAY_SLEEP}m"
            else
                log "Ignoring invalid DISPLAY_SLEEP value in config: ${new_displaysleep}"
            fi
        fi
    fi
}

# ─── State tracking ─────────────────────────────────────────────
LAST_STATE="unknown"
LAST_HARDWARE_STATE="unknown"
TIMER_END=0
APPLIED_DISPLAY_SLEEP=""

# ─── Logging ─────────────────────────────────────────────────────
log() {
    local msg
    msg="$(date '+%Y-%m-%d %H:%M:%S') $1"
    echo "$msg" >> "$LOG_FILE"
    [ -t 1 ] && echo "$msg"

    # Rotate log if too large (single daemon = single writer, no cross-process race)
    if [ -f "$LOG_FILE" ]; then
        local size
        size=$(stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)
        if [ "$size" -gt "$LOG_MAX_SIZE" ]; then
            mv "$LOG_FILE" "${LOG_FILE}.old"
            echo "$(date '+%Y-%m-%d %H:%M:%S') Log rotated" >> "$LOG_FILE"
        fi
    fi
}

# ─── Display detection ───────────────────────────────────────────
# Apple Silicon exposes embedded/external display locations through DCPAVServiceProxy.
# Fall back to system_profiler on Intel and older macOS versions.
has_external_display() {
    local display_services display_count
    display_services=$("$IOREG_BIN" -r -c DCPAVServiceProxy -l -w0 2>/dev/null)
    if [ -n "$display_services" ]; then
        grep -q '"Location" = "External"' <<< "$display_services"
        return
    fi

    display_count=$(set +o pipefail; "$SYSTEM_PROFILER_BIN" SPDisplaysDataType 2>/dev/null | grep -c "Resolution:")
    display_count="${display_count:-0}"

    if is_lid_closed; then
        # Lid closed: built-in not reported, any display = external
        [ "$display_count" -ge 1 ]
    else
        # Lid open: more than 1 display = has external
        [ "$display_count" -gt 1 ]
    fi
}

is_lid_closed() {
    (set +o pipefail; "$IOREG_BIN" -l 2>/dev/null | grep -q '"AppleClamshellState" = Yes')
}

# ─── Sleep management ────────────────────────────────────────────
get_sleep_disabled() {
    local value
    value=$("$PMSET_BIN" -g 2>/dev/null | awk '/SleepDisabled/{print $2; exit}')
    case "$value" in
        0|1) echo "$value" ;;
        *) return 1 ;;
    esac
}

run_pmset() {
    local output
    if ! output=$("$SUDO_BIN" "$PMSET_BIN" "$@" 2>&1); then
        log "ERROR: pmset $* failed${output:+: $output}"
        return 1
    fi
}

set_sleep_disabled() {
    local target="$1" current
    current=$(get_sleep_disabled 2>/dev/null || true)
    [ "$current" = "$target" ] && return 0

    run_pmset -a disablesleep "$target" || return 1
    current=$(get_sleep_disabled 2>/dev/null || true)
    if [ "$current" != "$target" ]; then
        log "ERROR: expected SleepDisabled=${target}, got ${current:-unknown}"
        return 1
    fi
}

ensure_awake() {
    set_sleep_disabled 1
}

restore_sleep_policy() {
    set_sleep_disabled "${ORIGINAL_DISABLESLEEP:-0}"
}

force_sleep() {
    set_sleep_disabled 0 || return 1
    run_pmset sleepnow
}

apply_display_sleep() {
    run_pmset -a displaysleep "$DISPLAY_SLEEP" || return 1
    APPLIED_DISPLAY_SLEEP="$DISPLAY_SLEEP"
}

# ─── Timer feature ───────────────────────────────────────────────
# Disable sleep for a specified duration regardless of display state.
is_timer_active() {
    [ "$TIMER_END" -gt 0 ] && [ "$(date +%s)" -lt "$TIMER_END" ]
}

# Handle USR1 signal: extend timer by 1 hour
handle_timer_signal() {
    TIMER_END=$(( $(date +%s) + 3600 ))
    log "Timer set: sleep disabled for 1 hour (until $(date -r "$TIMER_END" '+%H:%M:%S'))"
}

# Handle USR2 signal: cancel timer
handle_cancel_signal() {
    TIMER_END=0
    log "Timer cancelled"
}

trap handle_timer_signal USR1
trap handle_cancel_signal USR2

# ─── Saved settings and cleanup ───────────────────────────────────
state_value() {
    local key="$1" value
    value=$(grep -m1 "^${key}=" "$STATE_FILE" 2>/dev/null | cut -d= -f2)
    is_non_negative_integer "$value" && echo "$value"
}

validate_state_file() {
    awk -F= '
        NF != 2 { invalid=1; next }
        $1 !~ /^(ORIG_DISABLESLEEP|ORIG_DISPLAYSLEEP|ORIG_BATTERY_DISPLAYSLEEP|ORIG_AC_DISPLAYSLEEP|ORIG_UPS_DISPLAYSLEEP)$/ { invalid=1; next }
        $2 !~ /^[0-9]+$/ { invalid=1; next }
        seen[$1]++ { invalid=1 }
        $1 == "ORIG_DISABLESLEEP" && $2 !~ /^[01]$/ { invalid=1 }
        END {
            has_display = seen["ORIG_DISPLAYSLEEP"] || seen["ORIG_BATTERY_DISPLAYSLEEP"] || seen["ORIG_AC_DISPLAYSLEEP"] || seen["ORIG_UPS_DISPLAYSLEEP"]
            if (invalid || seen["ORIG_DISABLESLEEP"] != 1 || !has_display) exit 1
        }
    ' "$STATE_FILE"
}

load_original_settings() {
    validate_state_file || return 1
    ORIGINAL_DISABLESLEEP="$(state_value ORIG_DISABLESLEEP)"
    case "$ORIGINAL_DISABLESLEEP" in
        0|1) ;;
        *) return 1 ;;
    esac
    ORIGINAL_DISPLAYSLEEP="$(state_value ORIG_DISPLAYSLEEP)"
    ORIGINAL_BATTERY_DISPLAYSLEEP="$(state_value ORIG_BATTERY_DISPLAYSLEEP)"
    ORIGINAL_AC_DISPLAYSLEEP="$(state_value ORIG_AC_DISPLAYSLEEP)"
    ORIGINAL_UPS_DISPLAYSLEEP="$(state_value ORIG_UPS_DISPLAYSLEEP)"

    [ -n "$ORIGINAL_DISPLAYSLEEP$ORIGINAL_BATTERY_DISPLAYSLEEP$ORIGINAL_AC_DISPLAYSLEEP$ORIGINAL_UPS_DISPLAYSLEEP" ]
}

snapshot_profile_displaysleep() {
    "$PMSET_BIN" -g custom 2>/dev/null | awk '
        /^Battery Power:/ { source="BATTERY" }
        /^AC Power:/      { source="AC" }
        /^UPS Power:/     { source="UPS" }
        source && $1 == "displaysleep" && $2 ~ /^[0-9]+$/ {
            print "ORIG_" source "_DISPLAYSLEEP=" $2
        }
    '
}

save_original_settings() {
    if [ -f "$STATE_FILE" ]; then
        if ! load_original_settings; then
            log "ERROR: invalid saved power settings in $STATE_FILE"
            return 1
        fi
        return 0
    fi

    local orig_disablesleep profile_settings state_tmp
    if ! orig_disablesleep=$(get_sleep_disabled 2>/dev/null); then
        log "ERROR: unable to read current SleepDisabled setting"
        return 1
    fi
    profile_settings=$(snapshot_profile_displaysleep)
    if [ -z "$profile_settings" ]; then
        log "ERROR: unable to snapshot display sleep settings"
        return 1
    fi

    mkdir -p "$STATE_DIR" || return 1
    state_tmp="${STATE_FILE}.$$"
    if ! (umask 077; {
        echo "ORIG_DISABLESLEEP=${orig_disablesleep}"
        echo "$profile_settings"
    } > "$state_tmp" && mv "$state_tmp" "$STATE_FILE"); then
        rm -f "$state_tmp"
        log "ERROR: unable to save original power settings"
        return 1
    fi

    if ! load_original_settings; then
        log "ERROR: invalid saved power settings in $STATE_FILE"
        return 1
    fi
    log "Saved original settings: disablesleep=${ORIGINAL_DISABLESLEEP}, battery=${ORIGINAL_BATTERY_DISPLAYSLEEP:-n/a}, ac=${ORIGINAL_AC_DISPLAYSLEEP:-n/a}, ups=${ORIGINAL_UPS_DISPLAYSLEEP:-n/a}"
}

restore_sleep_settings() {
    if [ ! -f "$STATE_FILE" ]; then
        return 0
    fi

    if ! load_original_settings; then
        log "ERROR: invalid saved power settings in $STATE_FILE"
        return 1
    fi
    local failed=0
    set_sleep_disabled "$ORIGINAL_DISABLESLEEP" || failed=1

    if [ -n "$ORIGINAL_DISPLAYSLEEP" ]; then
        run_pmset -a displaysleep "$ORIGINAL_DISPLAYSLEEP" || failed=1
    else
        [ -z "$ORIGINAL_BATTERY_DISPLAYSLEEP" ] || run_pmset -b displaysleep "$ORIGINAL_BATTERY_DISPLAYSLEEP" || failed=1
        [ -z "$ORIGINAL_AC_DISPLAYSLEEP" ] || run_pmset -c displaysleep "$ORIGINAL_AC_DISPLAYSLEEP" || failed=1
        [ -z "$ORIGINAL_UPS_DISPLAYSLEEP" ] || run_pmset -u displaysleep "$ORIGINAL_UPS_DISPLAYSLEEP" || failed=1
    fi

    if [ "$failed" -ne 0 ]; then
        log "ERROR: original power settings were not fully restored; keeping $STATE_FILE"
        return 1
    fi

    rm -f "$STATE_FILE"
    log "Original power settings restored"
}

cleanup() {
    log "Shutting down, restoring sleep settings..."
    local exit_code=0
    restore_sleep_settings || exit_code=1
    rm -f "$PID_FILE" "$LOCK_FILE"
    exit "$exit_code"
}

trap cleanup INT TERM

# ─── Usage ───────────────────────────────────────────────────────
usage() {
    cat <<EOF
smart-sleep v${VERSION} - Intelligent clamshell mode manager for macOS

Usage: smart-sleep [command]

Commands:
  start                  Start the daemon (default)
  stop                   Stop the running daemon
  install                Set up LaunchAgent and sudoers (run after Homebrew install)
  uninstall              Remove LaunchAgent and sudoers (run before brew uninstall)
  status                 Show current status
  set interval <secs>    Set polling interval (takes effect immediately)
  set displaysleep <min> Set display sleep timeout (takes effect immediately)
  timer                  Disable sleep for 1 hour (send USR1 to daemon)
  timer-off              Cancel active timer (send USR2 to daemon)
  version                Show version

Config file: ~/.config/smart-sleep/config
  Edit directly or use 'smart-sleep set' commands.
  Changes are picked up automatically without restart.

EOF
    exit 0
}

get_pid() {
    [ -f "$PID_FILE" ] || return 1

    local pid command
    pid=$(cat "$PID_FILE" 2>/dev/null)
    if ! [[ "$pid" =~ ^[0-9]+$ ]] || ! kill -0 "$pid" 2>/dev/null; then
        rm -f "$PID_FILE"
        return 1
    fi

    command=$("$PS_BIN" -p "$pid" -o command= 2>/dev/null)
    case "$command" in
        *smart-sleep*" daemon") echo "$pid" ;;
        *)
            rm -f "$PID_FILE"
            return 1
            ;;
    esac
}

get_launch_agent_path() {
    echo "$HOME/Library/LaunchAgents/com.smart-sleep.plist"
}

launch_agent_exists() {
    [ -f "$(get_launch_agent_path)" ]
}

launch_domain() {
    echo "gui/$(id -u)"
}

service_loaded() {
    "$LAUNCHCTL_BIN" print "$(launch_domain)/com.smart-sleep" >/dev/null 2>&1
}

bootout_service() {
    service_loaded || return 1
    "$LAUNCHCTL_BIN" bootout "$(launch_domain)/com.smart-sleep"
}

bootstrap_service() {
    "$LAUNCHCTL_BIN" bootstrap "$(launch_domain)" "$(get_launch_agent_path)"
}

cmd_install() {
    local script_path
    script_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    local launch_agent_dir="$HOME/Library/LaunchAgents"
    local plist_name="com.smart-sleep.plist"
    local sudoers_file="/etc/sudoers.d/smart-sleep"

    [ "$(uname)" = "Darwin" ] || { echo "This tool only works on macOS"; exit 1; }

    # Stop both launchd-managed and manually started instances.
    bootout_service >/dev/null 2>&1 || true
    sleep 1
    stop_daemon_process || true

    # Configure sudoers for passwordless pmset
    if [ ! -f "$sudoers_file" ]; then
        echo "Configuring passwordless sudo for pmset (requires your password)..."
        echo "$(whoami) ALL = NOPASSWD : /usr/bin/pmset" | sudo tee "$sudoers_file" > /dev/null
        sudo chmod 440 "$sudoers_file"
        echo "[✓] Sudoers configured"
    else
        echo "[✓] Sudoers already configured"
    fi

    # Install LaunchAgent
    mkdir -p "$launch_agent_dir"
    cat > "$launch_agent_dir/$plist_name" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.smart-sleep</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${script_path}</string>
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
    <string>${LOG_FILE}.launchd</string>
    <key>StandardErrorPath</key>
    <string>${LOG_FILE}.launchd</string>
</dict>
</plist>
PLIST
    echo "[✓] LaunchAgent installed"

    bootstrap_service
    echo "[✓] Service started"
    echo ""
    echo "Usage: smart-sleep status | timer | timer-off | stop"
    echo "Logs:  $LOG_FILE"
}

cmd_uninstall() {
    local launch_agent_dir="$HOME/Library/LaunchAgents"
    local plist_name="com.smart-sleep.plist"
    local sudoers_file="/etc/sudoers.d/smart-sleep"

    # Stop service
    local was_running=0
    service_loaded && was_running=1
    bootout_service >/dev/null 2>&1 || true
    sleep 1
    stop_daemon_process || true
    [ "$was_running" -eq 0 ] || echo "[✓] Service stopped"

    # Restore sleep settings
    if ! restore_sleep_settings; then
        echo "[✗] Power settings could not be restored; uninstall aborted"
        return 1
    fi
    echo "[✓] Sleep settings restored"

    # Remove LaunchAgent and temp files
    local plist_path="$launch_agent_dir/$plist_name"
    local log_path="$LOG_FILE"
    if [ -f "$plist_path" ]; then
        rm "$plist_path" && echo "[✓] LaunchAgent removed"
    fi
    [ -f "$PID_FILE" ] && rm "$PID_FILE"
    [ -f "$LOCK_FILE" ] && rm "$LOCK_FILE"
    [ -f "$log_path" ] && rm "$log_path" && echo "[✓] Log removed"
    [ -f "${log_path}.old" ] && rm "${log_path}.old"
    [ -f "${log_path}.launchd" ] && rm "${log_path}.launchd"

    # Remove sudoers
    if [ -f "$sudoers_file" ]; then
        echo "Removing sudoers config (requires your password)..."
        sudo rm "$sudoers_file"
        echo "[✓] Sudoers cleaned up"
    fi
    echo "[✓] Uninstall complete"
}

cmd_status() {
    local pid
    pid=$(get_pid)
    local sleep_disabled sleep_status
    if sleep_disabled=$(get_sleep_disabled); then
        case "$sleep_disabled" in
            1) sleep_status="disabled" ;;
            0) sleep_status="enabled" ;;
            *) sleep_status="unknown" ;;
        esac
    else
        sleep_status="unknown"
    fi

    echo "smart-sleep v${VERSION}"
    echo "─────────────────────────"

    if [ -n "$pid" ]; then
        echo "Daemon:    running (PID $pid)"
    else
        echo "Daemon:    not running"
    fi

    echo "Sleep:     $sleep_status"

    if has_external_display; then
        echo "Display:   external detected"
    else
        echo "Display:   built-in only"
    fi

    echo "Lid:       $(is_lid_closed && echo "closed" || echo "open")"

    # Read live config values
    local live_interval="$INTERVAL" live_displaysleep="$DISPLAY_SLEEP"
    if [ -f "$CONFIG_FILE" ]; then
        live_interval=$(grep '^INTERVAL=' "$CONFIG_FILE" 2>/dev/null | cut -d= -f2)
        live_displaysleep=$(grep '^DISPLAY_SLEEP=' "$CONFIG_FILE" 2>/dev/null | cut -d= -f2)
    fi
    echo "Interval:  ${live_interval:-5}s"
    echo "DispSleep: ${live_displaysleep:-10}m"
    echo "Config:    $CONFIG_FILE"

    if [ -f "$LOG_FILE" ]; then
        echo ""
        echo "Recent log:"
        tail -5 "$LOG_FILE"
    fi
}

stop_daemon_process() {
    local pid
    pid=$(get_pid)
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null
        return 0
    else
        return 1
    fi
}

cmd_stop() {
    local stopped=0 pid
    service_loaded && stopped=1
    pid=$(get_pid 2>/dev/null || true)
    [ -n "$pid" ] && stopped=1

    bootout_service >/dev/null 2>&1 || true
    sleep 1
    stop_daemon_process || true

    if [ "$stopped" -eq 1 ]; then
        echo "Stopped smart-sleep"
    else
        echo "smart-sleep is not running"
    fi
}

cmd_timer() {
    local pid
    pid=$(get_pid)
    if [ -n "$pid" ]; then
        if kill -USR1 "$pid" 2>/dev/null; then
            echo "Timer set: sleep disabled for 1 hour"
        else
            echo "Failed to signal smart-sleep (PID $pid)" >&2
            return 1
        fi
    else
        echo "smart-sleep is not running. Start it first."
        exit 1
    fi
}

cmd_timer_off() {
    local pid
    pid=$(get_pid)
    if [ -n "$pid" ]; then
        if kill -USR2 "$pid" 2>/dev/null; then
            echo "Timer cancelled"
        else
            echo "Failed to signal smart-sleep (PID $pid)" >&2
            return 1
        fi
    else
        echo "smart-sleep is not running"
    fi
}

cmd_set() {
    local key="$1" value="$2"
    if [ -z "$key" ] || [ -z "$value" ]; then
        echo "Usage: smart-sleep set <interval|displaysleep> <value>"
        exit 1
    fi

    mkdir -p "$(dirname "$CONFIG_FILE")"

    case "$key" in
        interval)
            if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "$value" -lt 1 ]; then
                echo "Error: interval must be a positive integer (seconds)"
                exit 1
            fi
            if [ -f "$CONFIG_FILE" ] && grep -q '^INTERVAL=' "$CONFIG_FILE"; then
                sed -i '' "s/^INTERVAL=.*/INTERVAL=$value/" "$CONFIG_FILE"
            else
                echo "INTERVAL=$value" >> "$CONFIG_FILE"
            fi
            echo "Interval set to ${value}s (takes effect within current cycle)"
            ;;
        displaysleep)
            if ! [[ "$value" =~ ^[0-9]+$ ]]; then
                echo "Error: displaysleep must be a non-negative integer (minutes)"
                exit 1
            fi
            if [ -f "$CONFIG_FILE" ] && grep -q '^DISPLAY_SLEEP=' "$CONFIG_FILE"; then
                sed -i '' "s/^DISPLAY_SLEEP=.*/DISPLAY_SLEEP=$value/" "$CONFIG_FILE"
            else
                echo "DISPLAY_SLEEP=$value" >> "$CONFIG_FILE"
            fi
            echo "Display sleep set to ${value}m (takes effect within current cycle)"
            ;;
        *)
            echo "Unknown setting: $key"
            echo "Available: interval, displaysleep"
            exit 1
            ;;
    esac
}

# ─── Main loop ────────────────────────────────────────────────────
ensure_display_sleep() {
    [ "$APPLIED_DISPLAY_SLEEP" = "$DISPLAY_SLEEP" ] && return 0
    apply_display_sleep
}

run_cycle() {
    local external_display="no" lid="open" hardware_state

    load_config
    ensure_display_sleep || true

    has_external_display && external_display="yes"
    is_lid_closed && lid="closed"
    hardware_state="${external_display}:${lid}"
    if [ "$hardware_state" != "$LAST_HARDWARE_STATE" ]; then
        log "Hardware state: external_display=${external_display}, lid=${lid}"
        LAST_HARDWARE_STATE="$hardware_state"
    fi

    if is_timer_active; then
        if ensure_awake; then
            if [ "$LAST_STATE" != "timer" ]; then
                log "Timer active, keeping awake"
            fi
            LAST_STATE="timer"
        else
            LAST_STATE="error_timer"
        fi
        return
    elif [ "$LAST_STATE" = "timer" ]; then
        log "Timer expired, resuming normal detection"
        LAST_STATE="unknown"
    fi

    if [ "$external_display" = "yes" ]; then
        if ensure_awake; then
            if [ "$LAST_STATE" != "display_connected" ]; then
                log "External display detected, sleep disabled"
            fi
            LAST_STATE="display_connected"
        else
            LAST_STATE="error_awake"
        fi
    elif [ "$lid" = "closed" ]; then
        if [ "$LAST_STATE" != "sleeping" ]; then
            log "No external display + lid closed, requesting sleep"
        fi
        # Repeat after every wake while this unsafe state persists.
        if force_sleep; then
            LAST_STATE="sleeping"
        else
            LAST_STATE="error_sleep"
        fi
    else
        if restore_sleep_policy; then
            if [ "$LAST_STATE" != "no_external" ]; then
                log "No external display, lid open, restored idle sleep"
            fi
            LAST_STATE="no_external"
        else
            LAST_STATE="error_restore"
        fi
    fi
}

run_daemon() {
    # shlock atomically replaces stale locks and is included with macOS.
    if ! "$SHLOCK_BIN" -f "$LOCK_FILE" -p "$$"; then
        echo "Another instance is starting"
        exit 1
    fi

    local existing_pid
    existing_pid=$(get_pid)
    if [ -n "$existing_pid" ] && [ "$existing_pid" != "$$" ]; then
        rm -f "$LOCK_FILE"
        echo "smart-sleep is already running (PID $existing_pid)"
        exit 1
    fi

    echo $$ > "$PID_FILE"

    log "smart-sleep v${VERSION} started (interval=${INTERVAL}s, displaysleep=${DISPLAY_SLEEP}m)"

    if ! save_original_settings; then
        rm -f "$PID_FILE" "$LOCK_FILE"
        exit 1
    fi

    while true; do
        run_cycle
        sleep "$INTERVAL"
    done
}

cmd_start() {
    local plist_path
    plist_path="$(get_launch_agent_path)"

    if launch_agent_exists; then
        if service_loaded; then
            echo "smart-sleep is already running"
        elif bootstrap_service; then
            echo "Started smart-sleep LaunchAgent"
        else
            echo "Failed to start LaunchAgent"
            return 1
        fi
        return 0
    fi

    run_daemon
}

# ─── Entry point ─────────────────────────────────────────────────
if [ "${SMART_SLEEP_SOURCE_ONLY:-0}" != "1" ]; then
    case "${1:-start}" in
        start)      cmd_start ;;
        daemon)     run_daemon ;;
        stop)       cmd_stop ;;
        install)    cmd_install ;;
        uninstall)  cmd_uninstall ;;
        status)     cmd_status ;;
        set)        cmd_set "$2" "$3" ;;
        timer)      cmd_timer ;;
        timer-off)  cmd_timer_off ;;
        version)    echo "smart-sleep v${VERSION}" ;;
        help|-h|--help) usage ;;
        *)          echo "Unknown command: $1"; usage ;;
    esac
fi
