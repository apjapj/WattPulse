#!/usr/bin/env bash
# WattPulse: Journal capture: watching, draining and classifying kernel and firmware lines.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# Journal watcher. A single journalctl follower feeds a FIFO that the dashboard
# loop drains non-blocking, so events land in their own panel instead of racing
# the redraw. The previous version ran two identical followers, one of which
# printed straight over the dashboard and neither of which was ever killed.
# ---------------------------------------------------------------------------
JOURNAL_SUDO=""

# Resolve how journalctl is invoked. The default is sudo for a non root user,
# because reading the system journal normally needs it. WATTPULSE_JOURNAL_SUDO
# overrides that: set it empty on a system where your own user journal is already
# readable, which avoids a password prompt on every session.
journal_resolve_sudo() {
    if [[ ${WATTPULSE_JOURNAL_SUDO+set} ]]; then
        JOURNAL_SUDO=$WATTPULSE_JOURNAL_SUDO
    elif [[ $EUID -eq 0 ]]; then
        JOURNAL_SUDO=""
    else
        JOURNAL_SUDO="sudo"
    fi
    if [[ $JOURNAL_SUDO != sudo ]]; then
        return 0
    fi
    sudo -n true 2>/dev/null && return 0
    if ! sudo -v; then
        warn "no sudo for journalctl, event capture disabled (voltage analysis still runs)"
        return 1
    fi
    return 0
}

journal_watch_start() {
    [[ -n $FIFO_PATH ]] && return 0
    FIFO_PATH=$(mktemp -u "${TMPDIR:-/tmp}/wattpulse.fifo.XXXXXX") || return 1
    mkfifo "$FIFO_PATH" || { FIFO_PATH=""; return 1; }
    (
        exec 3>"$FIFO_PATH"
        ${JOURNAL_SUDO:+$JOURNAL_SUDO }journalctl -n 0 -f -o short-iso 2>/dev/null \
            | grep -i --line-buffered -E "$WATTPULSE_JOURNAL_FILTER" >&3
    ) &
    WATCH_PID=$!
    exec 4<"$FIFO_PATH"
    FIFO_FD=4
    return 0
}

journal_watch_stop() {
    kill_tree "$WATCH_PID"
    WATCH_PID=""
    if [[ -n $FIFO_FD ]]; then
        exec 4<&- 2>/dev/null || true
        FIFO_FD=""
    fi
    if [[ -n $FIFO_PATH ]]; then
        rm -f "$FIFO_PATH"
        FIFO_PATH=""
    fi
    return 0
}

journal_drain() {
    [[ -n $FIFO_FD ]] || return 0
    local line kind
    while IFS= read -r -t 0.05 -u "$FIFO_FD" line; do
        [[ -n $line ]] || continue
        EVENT_TOTAL=$(( EVENT_TOTAL + 1 ))
        kind=$(classify_event "$line")
        EVENT_KINDS[$kind]=$(( ${EVENT_KINDS[$kind]:-0} + 1 ))
        printf '%s\n' "$line" >> "$WATTPULSE_EVENT_LOG"
        EVENT_TAIL+=("$line")
        while (( ${#EVENT_TAIL[@]} > WATTPULSE_TAIL_LINES )); do
            EVENT_TAIL=("${EVENT_TAIL[@]:1}")
        done
        emit_fault_if_needed "$kind"
    done
    return 0
}

classify_event() {
    local l=${1,,}
    case "$l" in
        *under-voltage*|*under_voltage*|*voltage_low*|*brownout*) printf 'undervoltage' ;;
        *connect*|*plugged*|*unplug*|*cord*|*adapter*) printf 'connection' ;;
        *throttl*|*cpufreq*) printf 'throttling' ;;
        *thermal*|*overheat*|*temp_thresh*) printf 'thermal' ;;
        *acpi*) printf 'acpi' ;;
        *battery*) printf 'battery' ;;
        *voltage*|*power*|*current*) printf 'power' ;;
        *) printf 'other' ;;
    esac
}

init_event_kinds() {
    local k
    for k in undervoltage throttling thermal acpi connection battery power other; do
        EVENT_KINDS[$k]=0
    done
}
