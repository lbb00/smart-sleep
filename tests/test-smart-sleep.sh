#!/bin/bash

# Test cases intentionally replace sourced globals and functions.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2034,SC2329

set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

mkdir -p "$TEST_TMP/bin" "$TEST_TMP/home" "$TEST_TMP/mock"

cat > "$TEST_TMP/bin/sudo" <<'EOF'
#!/bin/bash
exec "$@"
EOF

cat > "$TEST_TMP/bin/pmset" <<'EOF'
#!/bin/bash
set -u

if [ -n "${MOCK_FAIL_PMSET:-}" ] && [[ "$*" == *"$MOCK_FAIL_PMSET"* ]]; then
    echo "simulated pmset failure" >&2
    exit 1
fi

case "${1:-} ${2:-}" in
    "-g custom")
        cat <<OUT
Battery Power:
 displaysleep         $(cat "$MOCK_DIR/battery")
AC Power:
 displaysleep         $(cat "$MOCK_DIR/ac")
OUT
        if [ -f "$MOCK_DIR/ups" ]; then
            cat <<OUT
UPS Power:
 displaysleep         $(cat "$MOCK_DIR/ups")
OUT
        fi
        ;;
    "-g ")
        echo "System-wide power settings:"
        printf ' SleepDisabled\t\t%s\n' "$(cat "$MOCK_DIR/sleep_disabled")"
        ;;
    "-a disablesleep")
        echo "$3" > "$MOCK_DIR/sleep_disabled"
        ;;
    "-a displaysleep")
        echo "$3" > "$MOCK_DIR/battery"
        echo "$3" > "$MOCK_DIR/ac"
        [ ! -f "$MOCK_DIR/ups" ] || echo "$3" > "$MOCK_DIR/ups"
        ;;
    "-b displaysleep") echo "$3" > "$MOCK_DIR/battery" ;;
    "-c displaysleep") echo "$3" > "$MOCK_DIR/ac" ;;
    "-u displaysleep") echo "$3" > "$MOCK_DIR/ups" ;;
    "sleepnow ")
        count=$(cat "$MOCK_DIR/sleep_requests" 2>/dev/null || echo 0)
        echo $((count + 1)) > "$MOCK_DIR/sleep_requests"
        ;;
    *)
        echo "unexpected pmset arguments: $*" >&2
        exit 2
        ;;
esac
EOF

cat > "$TEST_TMP/bin/ioreg" <<'EOF'
#!/bin/bash
if [[ "$*" == *DCPAVServiceProxy* ]]; then
    cat "$MOCK_DIR/dcp"
else
    cat "$MOCK_DIR/lid"
fi
EOF

cat > "$TEST_TMP/bin/system_profiler" <<'EOF'
#!/bin/bash
echo called >> "$MOCK_DIR/system_profiler_calls"
cat "$MOCK_DIR/displays"
EOF

cat > "$TEST_TMP/bin/ps" <<'EOF'
#!/bin/bash
cat "$MOCK_DIR/ps_output"
EOF

chmod +x "$TEST_TMP/bin/"*

export HOME="$TEST_TMP/home"
export MOCK_DIR="$TEST_TMP/mock"
export SMART_SLEEP_SOURCE_ONLY=1
export SMART_SLEEP_LOG="$TEST_TMP/smart-sleep.log"
export SMART_SLEEP_STATE_DIR="$TEST_TMP/state"
export SMART_SLEEP_PID_FILE="$TEST_TMP/smart-sleep.pid"
export SMART_SLEEP_LOCK_FILE="$TEST_TMP/smart-sleep.lock"
export SMART_SLEEP_PMSET_BIN="$TEST_TMP/bin/pmset"
export SMART_SLEEP_SUDO_BIN="$TEST_TMP/bin/sudo"
export SMART_SLEEP_IOREG_BIN="$TEST_TMP/bin/ioreg"
export SMART_SLEEP_SYSTEM_PROFILER_BIN="$TEST_TMP/bin/system_profiler"
export SMART_SLEEP_PS_BIN="$TEST_TMP/bin/ps"

# shellcheck source=../smart-sleep.sh
source "$ROOT_DIR/smart-sleep.sh"

passed=0
failed=0

fail() {
    echo "    $*" >&2
    return 1
}

assert_eq() {
    [ "$1" = "$2" ] || fail "expected '$2', got '$1'"
}

assert_file_contains() {
    grep -q "$2" "$1" || fail "$1 does not contain: $2"
}

assert_contains() {
    case "$1" in
        *"$2"*) return 0 ;;
        *) fail "output does not contain: $2" ;;
    esac
}

reset_mock() {
    rm -rf "$STATE_DIR" "$STATE_FILE" "$PID_FILE" "$LOCK_FILE"
    rm -f "$LOG_FILE" "$MOCK_DIR/"*
    echo 0 > "$MOCK_DIR/sleep_disabled"
    echo 5 > "$MOCK_DIR/battery"
    echo 20 > "$MOCK_DIR/ac"
    : > "$MOCK_DIR/dcp"
    : > "$MOCK_DIR/lid"
    : > "$MOCK_DIR/displays"
    : > "$MOCK_DIR/ps_output"
    unset MOCK_FAIL_PMSET
    LAST_STATE="unknown"
    LAST_HARDWARE_STATE="unknown"
    TIMER_END=0
    DISPLAY_SLEEP=10
    APPLIED_DISPLAY_SLEEP=""
    ORIGINAL_DISABLESLEEP=0
    ORIGINAL_DISPLAYSLEEP=""
    ORIGINAL_BATTERY_DISPLAYSLEEP=""
    ORIGINAL_AC_DISPLAYSLEEP=""
    ORIGINAL_UPS_DISPLAYSLEEP=""
}

run_test() {
    local name="$1"
    shift
    if (reset_mock; "$@"); then
        echo "ok - $name"
        passed=$((passed + 1))
    else
        echo "not ok - $name"
        failed=$((failed + 1))
    fi
}

test_preserves_power_profiles() {
    save_original_settings
    assert_file_contains "$STATE_FILE" '^ORIG_DISABLESLEEP=0$'
    assert_file_contains "$STATE_FILE" '^ORIG_BATTERY_DISPLAYSLEEP=5$'
    assert_file_contains "$STATE_FILE" '^ORIG_AC_DISPLAYSLEEP=20$'

    apply_display_sleep
    set_sleep_disabled 1
    assert_eq "$(cat "$MOCK_DIR/battery")" 10
    assert_eq "$(cat "$MOCK_DIR/ac")" 10
    assert_eq "$(cat "$MOCK_DIR/sleep_disabled")" 1

    restore_sleep_settings
    assert_eq "$(cat "$MOCK_DIR/battery")" 5
    assert_eq "$(cat "$MOCK_DIR/ac")" 20
    assert_eq "$(cat "$MOCK_DIR/sleep_disabled")" 0
    [ ! -f "$STATE_FILE" ] || fail "state snapshot was not removed after successful restore"
}

test_snapshot_survives_restart() {
    save_original_settings
    echo 1 > "$MOCK_DIR/sleep_disabled"
    echo 10 > "$MOCK_DIR/battery"
    echo 10 > "$MOCK_DIR/ac"
    save_original_settings
    assert_eq "$ORIGINAL_DISABLESLEEP" 0
    assert_eq "$ORIGINAL_BATTERY_DISPLAYSLEEP" 5
    assert_eq "$ORIGINAL_AC_DISPLAYSLEEP" 20
}

test_snapshot_requires_current_sleep_state() {
    get_sleep_disabled() { return 1; }

    if save_original_settings; then
        fail "snapshot unexpectedly succeeded without SleepDisabled"
    fi
    [ ! -f "$STATE_FILE" ] || fail "invalid state snapshot was created"
    assert_file_contains "$LOG_FILE" 'unable to read current SleepDisabled'
}

test_invalid_snapshot_is_retained() {
    mkdir -p "$STATE_DIR"
    echo 'ORIG_BATTERY_DISPLAYSLEEP=5' > "$STATE_FILE"

    if restore_sleep_settings; then
        fail "restore unexpectedly accepted an invalid snapshot"
    fi
    [ -f "$STATE_FILE" ] || fail "invalid snapshot was deleted"
    assert_file_contains "$LOG_FILE" 'invalid saved power settings'
}

test_partially_invalid_snapshot_is_retained() {
    mkdir -p "$STATE_DIR"
    cat > "$STATE_FILE" <<OUT
ORIG_DISABLESLEEP=0
ORIG_BATTERY_DISPLAYSLEEP=broken
ORIG_AC_DISPLAYSLEEP=20
OUT

    if restore_sleep_settings; then
        fail "restore unexpectedly accepted a partially invalid snapshot"
    fi
    [ -f "$STATE_FILE" ] || fail "partially invalid snapshot was deleted"
}

test_missing_snapshot_does_not_change_sleep_state() {
    echo 1 > "$MOCK_DIR/sleep_disabled"

    restore_sleep_settings
    assert_eq "$(cat "$MOCK_DIR/sleep_disabled")" 1
}

test_failed_restore_keeps_snapshot() {
    save_original_settings
    apply_display_sleep
    export MOCK_FAIL_PMSET="-b displaysleep"
    if restore_sleep_settings; then
        fail "restore unexpectedly succeeded"
    fi
    [ -f "$STATE_FILE" ] || fail "state snapshot was deleted after failed restore"
    assert_file_contains "$LOG_FILE" 'not fully restored'
}

test_failed_transition_is_retried() {
    has_external_display() { return 0; }
    is_lid_closed() { return 1; }
    APPLIED_DISPLAY_SLEEP="$DISPLAY_SLEEP"
    export MOCK_FAIL_PMSET="-a disablesleep 1"

    run_cycle
    assert_eq "$LAST_STATE" error_awake
    if grep -q 'External display detected, sleep disabled' "$LOG_FILE"; then
        fail "success was logged after pmset failed"
    fi

    unset MOCK_FAIL_PMSET
    run_cycle
    assert_eq "$LAST_STATE" display_connected
    assert_eq "$(cat "$MOCK_DIR/sleep_disabled")" 1
    assert_file_contains "$LOG_FILE" 'External display detected, sleep disabled'
}

test_closed_lid_sleep_repeats_after_wake() {
    has_external_display() { return 1; }
    is_lid_closed() { return 0; }
    ensure_display_sleep() { return 0; }
    force_sleep() {
        count=$(cat "$MOCK_DIR/sleep_requests" 2>/dev/null || echo 0)
        echo $((count + 1)) > "$MOCK_DIR/sleep_requests"
    }

    run_cycle
    run_cycle
    assert_eq "$(cat "$MOCK_DIR/sleep_requests")" 2
}

test_hardware_state_changes_are_logged_once() {
    local lid_closed=0 count
    has_external_display() { return 0; }
    is_lid_closed() { [ "$lid_closed" -eq 1 ]; }
    APPLIED_DISPLAY_SLEEP="$DISPLAY_SLEEP"

    run_cycle
    lid_closed=1
    run_cycle
    run_cycle

    assert_file_contains "$LOG_FILE" 'Hardware state: external_display=yes, lid=open'
    assert_file_contains "$LOG_FILE" 'Hardware state: external_display=yes, lid=closed'
    count=$(grep -c 'Hardware state:' "$LOG_FILE")
    assert_eq "$count" 2
}

test_fast_apple_silicon_display_detection() {
    cat > "$MOCK_DIR/dcp" <<OUT
"Location" = "Embedded"
"Location" = "External"
OUT
    has_external_display || fail "external DCP display was not detected"
    [ ! -f "$MOCK_DIR/system_profiler_calls" ] || fail "slow fallback was used despite DCP data"

    echo '"Location" = "Embedded"' > "$MOCK_DIR/dcp"
    if has_external_display; then
        fail "embedded display was detected as external"
    fi
}

test_fallback_display_detection() {
    : > "$MOCK_DIR/dcp"
    cat > "$MOCK_DIR/displays" <<OUT
Resolution: 2560 x 1600
Resolution: 3840 x 2160
OUT
    has_external_display || fail "system_profiler fallback missed external display"
    assert_file_contains "$MOCK_DIR/system_profiler_calls" called
}

test_stale_pid_cannot_target_unrelated_process() {
    echo $$ > "$PID_FILE"
    echo '/usr/bin/unrelated-process' > "$MOCK_DIR/ps_output"
    if get_pid >/dev/null; then
        fail "unrelated process was accepted from stale PID file"
    fi
    [ ! -f "$PID_FILE" ] || fail "stale PID file was not removed"

    echo $$ > "$PID_FILE"
    echo '/bin/bash /tmp/smart-sleep daemon' > "$MOCK_DIR/ps_output"
    assert_eq "$(get_pid)" "$$"
}

test_status_reports_unknown_when_pmset_query_fails() {
    get_pid() { return 1; }
    get_sleep_disabled() { return 1; }
    has_external_display() { return 1; }
    is_lid_closed() { return 1; }

    output=$(cmd_status)
    assert_contains "$output" 'Sleep:     unknown'
}

test_timer_reports_signal_failure() {
    get_pid() { echo 12345; }
    kill() { return 1; }

    output=$(cmd_timer 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "timer unexpectedly succeeded when signaling failed"
    case "$output" in
        *'Timer set:'*) fail "timer reported success when signaling failed" ;;
    esac
}

test_timer_off_reports_signal_failure() {
    get_pid() { echo 12345; }
    kill() { return 1; }

    output=$(cmd_timer_off 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "timer-off unexpectedly succeeded when signaling failed"
    case "$output" in
        *'Timer cancelled'*) fail "timer-off reported success when signaling failed" ;;
    esac
}

test_installer_retries_transient_bootstrap_failure() {
    local attempts_file="$TEST_TMP/bootstrap-attempts"
    echo 0 > "$attempts_file"

    mock_launchctl() {
        local attempts
        attempts=$(cat "$attempts_file")
        attempts=$((attempts + 1))
        echo "$attempts" > "$attempts_file"
        [ "$attempts" -ge 2 ]
    }
    mock_sleep() { :; }

    export SMART_SLEEP_INSTALL_SOURCE_ONLY=1
    # shellcheck source=../install.sh
    source "$ROOT_DIR/install.sh"
    LAUNCHCTL_BIN=mock_launchctl
    SLEEP_BIN=mock_sleep
    BOOTSTRAP_ATTEMPTS=3
    LAUNCH_DOMAIN="gui/501"
    LAUNCH_AGENT_DIR="$TEST_TMP/LaunchAgents"

    bootstrap_service_with_retry
    assert_eq "$(cat "$attempts_file")" 2
}

run_test "preserves battery and AC display settings" test_preserves_power_profiles
run_test "persistent snapshot survives daemon restart" test_snapshot_survives_restart
run_test "snapshot requires a readable current sleep state" test_snapshot_requires_current_sleep_state
run_test "invalid snapshot is retained for recovery" test_invalid_snapshot_is_retained
run_test "partially invalid snapshot is retained for recovery" test_partially_invalid_snapshot_is_retained
run_test "missing snapshot does not overwrite the current sleep state" test_missing_snapshot_does_not_change_sleep_state
run_test "failed restore retains recovery snapshot" test_failed_restore_keeps_snapshot
run_test "failed transition is not reported as success and retries" test_failed_transition_is_retried
run_test "closed-lid sleep is requested again after wake" test_closed_lid_sleep_repeats_after_wake
run_test "hardware state changes are logged without repetition" test_hardware_state_changes_are_logged_once
run_test "Apple Silicon display detection avoids system_profiler" test_fast_apple_silicon_display_detection
run_test "display detection falls back on older systems" test_fallback_display_detection
run_test "stale PID cannot signal an unrelated process" test_stale_pid_cannot_target_unrelated_process
run_test "status reports unknown when pmset cannot be queried" test_status_reports_unknown_when_pmset_query_fails
run_test "timer reports signal delivery failure" test_timer_reports_signal_failure
run_test "timer-off reports signal delivery failure" test_timer_off_reports_signal_failure
run_test "installer retries a transient launchctl bootstrap failure" test_installer_retries_transient_bootstrap_failure

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
