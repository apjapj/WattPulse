#!/usr/bin/env bash
# WattPulse: Child process lifecycle and the OS idle settings the session borrows.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# Child process lifecycle. The original leaked a sudo journalctl follower and
# an un-killed stress-ng on every exit, and restored the idle-dim settings only
# for SIGINT and SIGTERM.
# ---------------------------------------------------------------------------
kill_tree() {
    local pid=${1:-} sig=${2:-TERM}
    [[ -n $pid ]] || return 0
    if have pkill; then pkill "-$sig" -P "$pid" 2>/dev/null || true; fi
    kill "-$sig" "$pid" 2>/dev/null || true
    return 0
}

stop_stress() {
    [[ -n $STRESS_PID ]] || return 0
    kill_tree "$STRESS_PID" TERM
    local waited=0
    while kill -0 "$STRESS_PID" 2>/dev/null && (( waited < 20 )); do
        sleep 0.1
        waited=$(( waited + 1 ))
    done
    if kill -0 "$STRESS_PID" 2>/dev/null; then
        kill_tree "$STRESS_PID" KILL
    fi
    wait "$STRESS_PID" 2>/dev/null || true
    STRESS_PID=""
    STRESS_FINISHED=true
    return 0
}

start_stress() {
    local secs=$1
    if ! have stress-ng; then
        warn "stress-ng is not installed, load test skipped (apt install stress-ng)"
        return 1
    fi
    # What the machine was doing before this test, so that a reading can be judged
    # against it afterwards. Taken here because this is the last moment before the
    # test changes anything.
    load_cpus_decide
    LOAD_AVG_BEFORE_TENTHS=$(load_avg_tenths)
    load_contamination_check
    stress-ng --cpu "$LOAD_CPUS_APPLIED" --timeout "${secs}s" --quiet &>/dev/null &
    STRESS_PID=$!
    STRESS_DEADLINE=$(( $(date +%s) + secs ))
    if (( LOAD_CPUS_RESERVED > 0 )); then
        msg "stress-ng on $LOAD_CPUS_APPLIED of $LOAD_CPUS_TOTAL cores for ${secs}s, $LOAD_CPUS_RESERVED left free (pid $STRESS_PID)"
    else
        msg "stress-ng on all $LOAD_CPUS_TOTAL cores for ${secs}s (pid $STRESS_PID)"
    fi
    return 0
}

restore_idle_settings() {
    if [[ $MATE_DIM_SUSPENDED == true && -n $ORIG_MATE_DIM ]]; then
        gsettings set org.mate.power-manager idle-dim-ac "$ORIG_MATE_DIM" 2>/dev/null || true
    fi
    if [[ $XSET_SUSPENDED == true && $ORIG_XSET_TIMEOUT =~ ^[0-9]+$ ]]; then
        xset s "$ORIG_XSET_TIMEOUT" "$ORIG_XSET_CYCLE" &>/dev/null || true
    fi
    MATE_DIM_SUSPENDED=false
    XSET_SUSPENDED=false
    return 0
}

suspend_idle_settings() {
    $SUSPEND_IDLE_DIM || return 0
    if have gsettings && gsettings list-schemas 2>/dev/null | grep -q "org.mate.power-manager"; then
        ORIG_MATE_DIM=$(gsettings get org.mate.power-manager idle-dim-ac 2>/dev/null)
        if [[ -n $ORIG_MATE_DIM ]]; then
            MATE_DIM_SUSPENDED=true
            gsettings set org.mate.power-manager idle-dim-ac false 2>/dev/null || true
        fi
    fi
    if have xset && [[ -n ${DISPLAY:-} ]]; then
        local data
        data=$(xset q 2>/dev/null | grep -A 1 "Screen Saver" | tail -n 1)
        ORIG_XSET_TIMEOUT=$(printf '%s' "$data" | awk '{print $2}')
        ORIG_XSET_CYCLE=$(printf '%s' "$data" | awk '{print $4}')
        if [[ $ORIG_XSET_TIMEOUT =~ ^[0-9]+$ ]]; then
            XSET_SUSPENDED=true
            xset s off &>/dev/null
        fi
    fi
    return 0
}
