#!/usr/bin/env bash
# WattPulse: Test sink mode: prove an alert path works before it is needed.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# test_sink: prove an alert path works before it is needed.
#
# A monitoring tool that has never delivered a message is a monitoring tool you
# find out about at the worst moment. This sends a synthetic fault to one sink and
# reports what the sink said, so the plumbing is verified while nothing is wrong.
# ---------------------------------------------------------------------------
test_sink() {
    local name=$1
    local script
    if ! script=$(resolve_plugin "$name"); then
        err "no sink named $name (searched $(plugin_dirs | tr '\n' ' '))"
        return "$EXIT_USAGE"
    fi

    printf '%s\n' "${C_CYAN}Testing sink${C_RESET} $name"
    printf '  script:  %s\n' "$script"
    if timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --check >/dev/null 2>&1; then
        printf '  %sconfigured%s\n' "$C_GREEN" "$C_RESET"
    else
        printf '  %snot configured%s\n' "$C_RED" "$C_RESET"
        printf '  --check said:\n'
        timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --check 2>&1 | sed 's/^/    /'
        printf '  Set its environment variables, then run this again.\n'
        return "$EXIT_USAGE"
    fi

    printf '  events:  %s\n' "$(timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --describe 2>/dev/null | head -n 1)"

    local dir payload rc
    dir=$(mktemp -d "${TMPDIR:-/tmp}/wattpulse-sinktest.XXXXXX") || return "$EXIT_USAGE"
    payload="$dir/payload.json"
    # A deliberate fault: a floor breach on a rail that is obviously wrong, so a
    # message arriving anywhere is proof the path works and nothing else.
    cat > "$payload" <<EOF
{"schema":"wattpulse/4","event":"threshold_breach","ts":"$(now_iso)","epoch":$(date +%s),"host":"$(hostname_s)","version":"$WATTPULSE_VERSION","verdict":"BROWNOUT","verdict_exit":1,"verdict_reason":"WattPulse test message, not a real fault","verdict_cause":"test","duration_s":0,"supply":"TEST","source":"test","state":"discharging","on_ac":false,"voltage_v":1.000,"voltage_min_v":1.000,"voltage_max_v":1.000,"voltage_nominal_v":12.600,"voltage_floor_v":11.340,"floor_breach":true,"floor_breach_since":"$(now_iso)","last_event":"under-voltage","charge_pct":50,"charge_min_pct":50,"charge_max_pct":50,"current_a":1.000,"power_w":1.000,"health_pct":9000,"cycles":0,"sag_pct":92.06,"sag_loaded_pct":92.06,"sag_idle_pct":92.06,"samples":1,"samples_idle":1,"samples_load":0,"stressed":false,"events_total":0,"ev_undervoltage":1,"ev_connection":0,"ev_acpi":0,"ev_throttling":0,"ev_thermal":0,"ev_power":0,"ev_battery":0,"ev_other":0}
EOF

    printf '  sending a synthetic fault (event threshold_breach)\n'
    timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" threshold_breach "$payload" \
        < "$payload" 1>>"$WATTPULSE_PLUGIN_LOG" 2>&1
    rc=$?
    rm -rf "$dir"

    if (( rc == 0 )); then
        printf '  %sdelivered%s\n' "$C_GREEN" "$C_RESET"
        printf '  If you expected a notification, check the sink and then %s\n' "$WATTPULSE_PLUGIN_LOG"
        return 0
    fi
    printf '  %sfailed with status %s%s\n' "$C_RED" "$rc" "$C_RESET"
    printf '  Sink output:\n'
    tail -n 10 "$WATTPULSE_PLUGIN_LOG" 2>/dev/null | sed 's/^/    /'
    return 1
}
