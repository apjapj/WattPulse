#!/usr/bin/env bash
# WattPulse: Session teardown: the end of run summary, the JSON report and the exit.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# Session teardown and summary.
# ---------------------------------------------------------------------------
print_summary() {
    local sag_total sag_loaded sag_idle floor session_label
    sag_total=$(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")
    sag_loaded=$(sag_loaded_pct)   # empty when no sample was taken under load
    sag_idle=$(sag_idle_pct)
    local sag_loaded_disp=${sag_loaded:+$sag_loaded%}
    local sag_idle_disp=${sag_idle:+$sag_idle%}
    floor=$(floor_volt)
    compute_verdict
    if (( RUN_DURATION > 0 )); then
        session_label="timed run, ${RUN_DURATION}s"
    else
        session_label="continuous, $(hms "$(( $(date +%s) - START_TIME ))")"
    fi

    printf '\n%s\n' "$(rule '=')"
    printf '%s\n' "$(center "SESSION SUMMARY & ANALYSIS")"
    printf '%s\n' "$(rule '=')"
    printf '  %-16s %s\n' "SESSION:" "$session_label"
    printf '  %-16s %s\n' "SAMPLES:" "$SAMPLE_COUNT (idle $SAMPLE_COUNT_IDLE, under load $SAMPLE_COUNT_LOAD)"
    [[ -n $CONFIG_LOADED ]] && printf '  %-16s %s\n' "CONFIG:" "$CONFIG_LOADED"
    [[ ${#ACTIVE_PLUGINS[@]} -gt 0 ]] && printf '  %-16s %s\n' "SINKS:" "${ACTIVE_PLUGINS[*]}"

    if [[ $MATE_DIM_SUSPENDED == true ]]; then
        printf '  %-16s %s\n' "MATE SETUP:" "idle-dim-ac was suspended and restored ($ORIG_MATE_DIM)"
    fi
    if [[ $XSET_SUSPENDED == true ]]; then
        printf '  %-16s %s\n' "X11 SETUP:" "screen saver restored to ${ORIG_XSET_TIMEOUT}s"
    fi
    if [[ $STRESS_FINISHED == true ]]; then
        printf '  %-16s %s\n' "LOAD TEST:" "stress-ng ran and was stopped cleanly"
    elif $RUN_STRESS; then
        printf '  %-16s %s\n' "LOAD TEST:" "not run (stress-ng unavailable)"
    fi

    printf '\n'
    printf '  %-16s min %-10s max %-10s\n' "VOLTAGE:" "$(vformat "$MIN_V_UV")" "$(vformat "$MAX_V_UV")"
    $HAVE_PCT && printf '  %-16s min %-10s max %-10s\n' "CHARGE:" "$(pformat "$MIN_PERC")" "$(pformat "$MAX_PERC")"
    if (( NOMINAL_V_UV > 0 )); then
        printf '  %-16s nominal %-8s critical floor %-8s (%s)\n' "REFERENCE:" "$(vformat "$NOMINAL_V_UV")" "$(vformat "$floor")" "${NOMINAL_SOURCE:-derived}"
    fi
    if [[ -n ${PS_CURRENT_UA:-} ]] && (( PS_CURRENT_UA > 0 )); then
        printf '  %-16s %-10s draw %s\n' "CURRENT:" "$(jdec "$LAST_CURRENT_UA" 1000000 3)A" "$(jdec "${PS_POWER_MW:-0}" 1000 3)W"
    fi
    if [[ -n ${PS_HEALTH_PCT:-} ]]; then
        printf '  %-16s %s%% of design%s\n' "CAPACITY:" "$(bp_str "$PS_HEALTH_PCT")" "${PS_CYCLES:+ (${PS_CYCLES} cycles)}"
    fi
    printf '  %-16s total %s%%   idle %s   under load %s\n' "SAG:" "$sag_total" "${sag_idle_disp:-n/a}" "${sag_loaded_disp:-n/a}"
    # A sag figure means nothing without the load it was taken at, and a load
    # test that got throttled part way through produces a flattering number.
    printf '  %-16s %s   ripple %smV' "LOAD:" "$(tenths_str "$LOAD_AVG_TENTHS")" "$(ripple_stddev_mv)"
    if (( SAMPLE_COUNT_LOAD > 0 )); then
        printf '   under test %s (peak %s)' "$(tenths_str "$(load_loaded_avg)")" "$(tenths_str "$LOAD_PEAK_TENTHS")"
        printf '   on %s of %s cores' "$LOAD_CPUS_APPLIED" "$LOAD_CPUS_TOTAL"
        printf ', %s left free' "$LOAD_CPUS_RESERVED"
        printf ', %s runnable at peak' "$LOAD_RUNNING_MAX"
    fi
    printf '\n'
    $LOAD_SUSTAINED || printf '  %-16s load was not sustained, so the sag figure is optimistic\n' ""
    if $LOAD_CONTAMINATED; then
        printf '  %-16s the machine was already at %s before the test started, so the sag\n' \
            "OTHER WORK:" "$(tenths_str "$LOAD_AVG_BEFORE_TENTHS")"
        printf '  %-16s figure carries that demand on the supply too. Repeat it on an idle\n' ""
        printf '  %-16s machine before trusting it.\n' ""
    fi

    printf '\n  %s\n' "$(dim "--- ANALYSIS ---")"
    case "$VERDICT" in
        BROWNOUT)
            printf '  %s\n' "${C_RED}[!] DIAGNOSIS: BROWNOUT / CAPACITY ISSUE${C_RESET}"
            printf '      %s\n' "$VERDICT_REASON"
            case "$VERDICT_CAUSE" in
                capacity)
                    printf '      Worn cells sag under load exactly like a bad adapter does.\n'
                    printf '      A replacement battery or cell pack is the fix; a new adapter\n'
                    printf '      will not help. Compare with a known-good pack to confirm.\n'
                    ;;
                floor)
                    printf '      The rail went below its own limit, which the firmware or the Pi\n'
                    printf '      under-voltage detector also considers a fault. Fix the supply or\n'
                    printf '      the cable before suspecting the board.\n'
                    ;;
                undervoltage_flag)
                    printf '      The firmware reports under-voltage right now. On a Pi this is the\n'
                    printf '      flag the kernel warns about, and it is often set even when the\n'
                    printf '      supply class publishes no voltage. Use a 3A supply and a short,\n'
                    printf '      thick cable: that pair is the fix far more often than not.\n'
                    ;;
                adapter_undersized)
                    printf '      The adapter cannot supply what the machine asks for under load, so\n'
                    printf '      the battery makes up the difference. That is why it drains while\n'
                    printf '      plugged in. Compare the label wattage with the draw shown above,\n'
                    printf '      and try the charger that shipped with the machine first.\n'
                    ;;
                mains_unstable)
                    printf '      The UPS is on battery, so the mains input is not holding. On a home\n'
                    printf '      lab this is the same fault as a bad adapter, one level up. Check\n'
                    printf '      input.transfer.reason on the UPS for what it objected to.\n'
                    ;;
                *)
                    printf '      Load sag of %s%% at or above the %s%% threshold means the supply\n' \
                        "$sag_loaded" "$WATTPULSE_SAG_WARN_PCT"
                    printf '      cannot hold its rail under load. Test with a known-good adapter\n'
                    printf '      before suspecting the board.\n'
                    ;;
            esac
            ;;
        INTERMITTENT)
            printf '  %s\n' "${C_YELLOW}[!] DIAGNOSIS: INTERMITTENT CONNECTION / HANDSHAKE${C_RESET}"
            printf '      %s\n' "$VERDICT_REASON"
            printf '      Idle dimming and screen blanking were suspended for this session and\n'
            printf '      restored afterwards, so these events are likely genuine hardware\n'
            printf '      disconnects rather than power saving behaviour.\n'
            ;;
        HEALTHY)
            printf '  %s\n' "${C_GREEN}[ok] DIAGNOSIS: SYSTEM HEALTHY${C_RESET}"
            printf '      %s\n' "$VERDICT_REASON"
            ;;
        *)
            printf '  %s\n' "[?] DIAGNOSIS: NO DATA"
            printf '      No power supply readings were captured. Try --doctor.\n'
            ;;
    esac

    printf '\n%s\n' "$(rule '-')"
    printf '  POWER EVENTS: %s total\n' "$EVENT_TOTAL"
    local k
    for k in undervoltage connection acpi throttling thermal power battery other; do
        (( ${EVENT_KINDS[$k]:-0} > 0 )) && printf '    %-14s %s\n' "$k" "${EVENT_KINDS[$k]}"
    done
    if [[ -s $WATTPULSE_EVENT_LOG ]]; then
        printf '  Recorded journal events (unique, tail of %s):\n' "$WATTPULSE_EVENT_LOG"
        sort -u "$WATTPULSE_EVENT_LOG" 2>/dev/null | tail -n 20 | sed 's/^/    /'
    fi
    if (( PLUGIN_ERRORS > 0 || PLUGIN_SKIPPED > 0 )); then
        printf '  SINKS: %s error(s), %s skipped as not configured, details in %s\n' \
            "$PLUGIN_ERRORS" "$PLUGIN_SKIPPED" "$WATTPULSE_PLUGIN_LOG"
        tail -n 5 "$WATTPULSE_PLUGIN_LOG" 2>/dev/null | sed 's/^/    /'
    fi
    printf '%s\n' "$(rule '=')"
    return 0
}

write_report() {
    local file=$1 event=${2:-session_end} started=${3:-$START_TIME}
    local json
    json=$(build_payload "$event" "$started")
    if [[ $file == "-" ]]; then
        printf '%s\n' "$json"
    else
        printf '%s\n' "$json" > "$file" || { warn "cannot write report to $file"; return 1; }
    fi
    return 0
}

finish() {
    local code=${1:-0}
    $INFO_MODE && return 0
    $FINISHED && return 0
    if $ABORTED; then
        trap - EXIT INT TERM HUP
        exit "$EXIT_USAGE"
    fi
    FINISHED=true
    trap - EXIT INT TERM HUP

    stop_stress
    journal_watch_stop
    restore_idle_settings

    compute_verdict
    if [[ $VERDICT != UNKNOWN ]]; then
        TERMINATE_CODE=$VERDICT_EXIT
    elif (( SAMPLE_COUNT == 0 )); then
        TERMINATE_CODE=$EXIT_USAGE
    else
        TERMINATE_CODE=$code
    fi

    if [[ -t 1 ]] && $SHOW_DASHBOARD; then
        tput rmcup 2>/dev/null
        tput cnorm 2>/dev/null
    fi

    if $RUN_ONCE; then
        :
    elif [[ -n $LOG_FILE ]]; then
        print_summary | tee -a "$LOG_FILE"
    else
        print_summary
    fi

    if [[ -n $REPORT_FILE ]]; then
        write_report "$REPORT_FILE" session_end
        msg "JSON report written to $REPORT_FILE"
    fi
    emit_payload session_end

    exit "$TERMINATE_CODE"
}

trap 'finish 130' INT
trap 'finish 143' TERM
trap 'finish 129' HUP
trap 'finish $?' EXIT

# wp_ctx_colourise <context key> <text> : colour a context value by whether it is
# a fault. A dashboard line nobody notices is a dashboard line that does nothing.
wp_ctx_colourise() {
    local key=$1 text=$2
    case "$key" in
        vcgencmd_under_voltage_now|vcgencmd_throttled_now|vcgencmd_thermal_active_now)
            [[ $text == 1 ]] && { printf '%s%s%s' "$C_RED" "$text" "$C_RESET"; return; }
            ;;
        nut_ups_status)
            case "${text,,}" in *ob*|*batt*) printf '%s%s%s' "$C_RED" "$text" "$C_RESET"; return ;; esac
            ;;
    esac
    printf '%s' "$text"
}

# time_left_human <minutes> : the form a person would say out loud.
time_left_human() {
    local m=${1:-0}
    (( m <= 0 )) && { printf '0m'; return; }
    if (( m < 90 )); then
        printf '%dm' "$m"
    elif (( m < 1440 )); then
        printf '%dh%02dm' "$(( m / 60 ))" "$(( m % 60 ))"
    else
        printf '%dd%02dh' "$(( m / 1440 ))" "$(( (m % 1440) / 60 ))"
    fi
}
