#!/usr/bin/env bash
# WattPulse: Delivering events: alert policy, cooldown and fan out to the loaded sinks.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

dispatch() {
    local event=$1 payload=$2
    local i name script rc
    for (( i = 0; i < ${#ACTIVE_PLUGINS[@]}; i++ )); do
        script=${PLUGIN_SCRIPTS[i]}
        [[ -n $script ]] || continue
        plugin_subscribes "${ACTIVE_PLUGINS[i]}" "${PLUGIN_EVENTS[i]}" "$event" || continue
        # 1>> not >> so the log is only ever appended to, never truncated, even
        # in the impossible case that it is the payload being read on stdin.
        timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" "$event" "$payload" \
            < "$payload" 1>>"$WATTPULSE_PLUGIN_LOG" 2>&1
        rc=$?
        # 69 (missing dependency) and 78 (not configured) mean the sink had
        # nothing to do, which is not a delivery failure. The status is captured
        # before any test, because $? inside "if ! cmd" is the status of the
        # negation, not of the command.
        case $rc in
            0) ;;
            69|78) PLUGIN_SKIPPED=$(( PLUGIN_SKIPPED + 1 )) ;;
            *)
                PLUGIN_ERRORS=$(( PLUGIN_ERRORS + 1 ))
                # A killed or silent sink leaves nothing in its own stderr, so
                # say which one failed: 124 is timeout's "took too long".
                if (( rc == 124 )); then
                    printf 'wattpulse: sink %s timed out after %ss on event %s\n' \
                        "${ACTIVE_PLUGINS[i]}" "$WATTPULSE_PLUGIN_TIMEOUT" "$event" \
                        >> "$WATTPULSE_PLUGIN_LOG"
                else
                    printf 'wattpulse: sink %s failed on event %s with status %s\n' \
                        "${ACTIVE_PLUGINS[i]}" "$event" "$rc" >> "$WATTPULSE_PLUGIN_LOG"
                fi
                ;;
        esac
    done
    return 0
}

emit_payload() {
    local event=$1 started=${2:-$START_TIME}
    [[ ${#ACTIVE_PLUGINS[@]} -gt 0 ]] || return 0
    local dir
    dir=$(mktemp -d "${TMPDIR:-/tmp}/wattpulse.XXXXXX") || return 0
    PAYLOAD_FILE="$dir/payload.json"
    build_payload "$event" "$started" > "$PAYLOAD_FILE"
    dispatch "$event" "$PAYLOAD_FILE"
    rm -rf "$dir"
    PAYLOAD_FILE=""
}

emit_fault_if_needed() {
    local kind=${1:-}
    $FAULT_EMITTED && return 0
    case "$kind" in
        connection|undervoltage) ;;
        *) return 0 ;;
    esac
    FAULT_EMITTED=true
    VERDICT="INTERMITTENT"
    VERDICT_EXIT=$EXIT_INTERMITTENT
    VERDICT_REASON="power state changed without a voltage drop: connector, cable or handshake fault"
    emit_payload fault
    return 0
}

declare -A LAST_ALERT_AT=()
alert_allowed() { # alert_allowed <event> : honour WATTPULSE_ALERT_COOLDOWN_S
    local event=$1 now last
    now=$(date +%s)
    last=${LAST_ALERT_AT[$event]:-0}
    if (( last > 0 && now - last < WATTPULSE_ALERT_COOLDOWN )); then
        return 1
    fi
    LAST_ALERT_AT[$event]=$now
    return 0
}

emit_threshold() {
    local label=${1:-threshold}
    FLOOR_LABEL=$label
    # Keyed by label, not by event name. A flapping connector must not silence a
    # stalled pack: they are different faults with different fixes, and one shared
    # cooldown meant whichever came second inside the window was silently dropped.
    alert_allowed "threshold_breach:$label" || return 0
    emit_payload threshold_breach
}

FLOOR_LABEL=""
emit_recovered() {
    FLOOR_LABEL=${1:-}
    emit_payload recovered
}
