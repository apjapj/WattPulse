#!/usr/bin/env bash
# WattPulse: The live dashboard. Lines are assembled once and printed either into the alternate screen buffer or as plain log lines, so one code path serves both.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# Dashboard rendering. Lines are assembled once and printed either into the
# alternate screen buffer (interactive) or as plain log lines (piped, systemd,
# CI), so one code path serves both.
# ---------------------------------------------------------------------------
declare -a ROWS=()
declare -a EVENT_VIEW=()
row() { ROWS+=("$1"); }

rule() {
    local ch=$1 line="" i
    for (( i = 0; i < 74; i++ )); do line+=$ch; done
    printf '%s' "$line"
}

center() {
    local text=$1 width=${2:-74} pad
    (( ${#text} >= width )) && { printf '%s' "$text"; return; }
    pad=$(( (width - ${#text}) / 2 ))
    printf '%*s%s' "$pad" '' "$text"
}

pad_to() { local s=$1; while (( ${#s} < $2 )); do s+=' '; done; printf '%s' "$s"; }
dim() { printf '%s%s%s' "$C_DIM" "$1" "$C_RESET"; }
hms() { printf '%d:%02d:%02d' "$(($1 / 3600))" "$(( ($1 % 3600) / 60 ))" "$(($1 % 60))"; }
kv_line() { printf '%s %s' "$(pad_to "$1" 14)" "$2"; }

event_view_limit() {
    local lines
    lines=$(tput lines 2>/dev/null) || lines=24
    [[ $lines =~ ^[0-9]+$ ]] || lines=24
    local limit=$(( lines - 16 ))
    (( limit < 1 )) && limit=1
    (( limit > WATTPULSE_TAIL_LINES )) && limit=$WATTPULSE_TAIL_LINES
    printf '%d' "$limit"
}

STATUS_LINE=""
sample_line() {
    local sag_loaded
    sag_loaded=$(sag_loaded_pct)
    sag_loaded=${sag_loaded:+$sag_loaded%}
    printf '%s host=%s sample volt=%s charge=%s sag_total=%s%% sag_loaded=%s state=%s verdict=%s events=%s' \
        "$(now_iso)" "$(hostname_s)" "$(vformat "$LAST_VOLT_UV")" "$(charge_pct_str)" \
        "$(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")" "${sag_loaded:-n/a}" \
        "${PS_STATE:-unknown}" "$VERDICT" "$EVENT_TOTAL"
}
render_dashboard() {
    local now elapsed remaining stress_note line limit i hcolor
    # Qualified rather than always shown: a sag number measured at a load that
    # dropped mid test is flattering, and saying so once is enough.
    local LOAD_NOTE=""
    if (( SAMPLE_COUNT_LOAD > 0 )); then
        # What the test asked for, beside what the machine was doing. Without the
        # first number the second cannot be read: a load average means something
        # different when the test asked for fifteen workers than when something
        # else was already saturating the box.
        LOAD_NOTE="   test $(tenths_str "$(load_loaded_avg)") peak $(tenths_str "$LOAD_PEAK_TENTHS")"
        LOAD_NOTE="$LOAD_NOTE on ${LOAD_CPUS_APPLIED}/${LOAD_CPUS_TOTAL} cores"
        $LOAD_SUSTAINED || LOAD_NOTE="$LOAD_NOTE NOT SUSTAINED"
        $LOAD_CONTAMINATED && LOAD_NOTE="$LOAD_NOTE OTHER WORK ALREADY RUNNING"
    fi
    now=$(date +%s)
    elapsed=$(( now - START_TIME ))
    compute_verdict
    ROWS=()
    EVENT_VIEW=()
    STATUS_LINE=""

    if [[ -n $STRESS_PID ]]; then
        stress_note="  stress active"
    elif $STRESS_FINISHED; then
        stress_note="  stress finished"
    else
        stress_note=""
    fi

    if [[ $RUN_DURATION -gt 0 ]]; then
        remaining=$(( RUN_DURATION - elapsed ))
        (( remaining < 0 )) && remaining=0
        STATUS_LINE="TIMED RUN ${remaining}s remaining"
    else
        STATUS_LINE="CONTINUOUS MONITORING (Ctrl-C to finish)"
    fi

    row "$(rule '=')"
    # Centring needs the visible width, so pad from the plain text and then print
    # the coloured header: banner_compact emits escapes that must not be counted.
    local title="_/\/\_/\_ WattPulse v$WATTPULSE_VERSION  DIAGNOSTIC DASHBOARD"
    row "$(printf '%*s%s' $(( (74 - ${#title}) / 2 )) '' "$(banner_compact)  DIAGNOSTIC DASHBOARD")"
    row "$(dim "  STATUS:  [$STATUS_LINE$stress_note]  elapsed $(hms "$elapsed")  samples $SAMPLE_COUNT  every ${WATTPULSE_INTERVAL}s")"
    row "$(rule '=')"

    if [[ -z $PS_SUPPLY_NAME ]]; then
        row "  ${C_YELLOW}NO RAIL OR CONTEXT DETECTED${C_RESET}"
        row "  Use --doctor to see what this kernel exposes."
    else
        # With no rail, name the readers that did contribute rather than "none".
        row "$(kv_line "SUPPLY:" "$PS_SUPPLY_NAME (${PS_PRIMARY_READER:-${ACTIVE_READERS[*]:-no reader}})")"
        if [[ -n $PS_STATE ]]; then
            row "$(kv_line "POWER STATE:" "${PS_STATE}$( [[ ${PS_ONLINE:-0} == 1 ]] && printf '  (on AC)' )")"
        fi
        row "$(kv_line "VOLTAGE:" "$(vformat "$LAST_VOLT_UV")   min $(vformat "$MIN_V_UV")   max $(vformat "$MAX_V_UV")")"
        if (( ${NOMINAL_V_UV:-0} > 0 )); then
            row "$(kv_line "NOMINAL:" "$(vformat "$NOMINAL_V_UV") (${NOMINAL_SOURCE:-unknown})   critical floor $(vformat "$(floor_volt)")")"
        fi
        if $HAVE_PCT; then
            row "$(kv_line "CHARGE:" "$(pformat "$LAST_PERC")   min $(pformat "$MIN_PERC")   max $(pformat "$MAX_PERC")")"
        fi
        if [[ -n ${PS_CURRENT_UA:-} ]] && (( PS_CURRENT_UA > 0 )); then
            row "$(kv_line "CURRENT:" "$(jdec "$LAST_CURRENT_UA" 1000000 3)A   draw $(jdec "${PS_POWER_MW:-0}" 1000 3)W")"
        fi
        if [[ -n ${PS_HEALTH_PCT:-} ]]; then
            hcolor=$C_GREEN
            (( PS_HEALTH_PCT < $(pct_bp "$WATTPULSE_HEALTH_WARN_PCT") )) && hcolor=$C_YELLOW
            row "$(kv_line "HEALTH:" "${hcolor}$(bp_str "$PS_HEALTH_PCT")% of design${C_RESET}${PS_CYCLES:+   cycles $PS_CYCLES}")"
        fi
        local sag_loaded sag_idle
        sag_loaded=$(sag_loaded_pct); sag_loaded=${sag_loaded:+$sag_loaded%}
        sag_idle=$(sag_idle_pct); sag_idle=${sag_idle:+$sag_idle%}
        row "$(kv_line "SAG:" "total $(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")%   idle ${sag_idle:-n/a}   under load ${sag_loaded:-n/a}")"
        row "$(kv_line "LOAD:" "$(tenths_str "$LOAD_AVG_TENTHS")   ripple $(ripple_stddev_mv)mV$LOAD_NOTE")"
        local charge_note=""
        # The rate is only worth printing once there are two readings to compare.
        # "null%/h" on the first frame of a session is noise, not information.
        if (( ${MINUTES_TO_FULL:-0} > 0 )) && $CHARGE_RATE_SET; then
            charge_note="   $(time_left_human "$MINUTES_TO_FULL") to full at $(charge_rate_pct_hour)%/h"
        elif (( ${MINUTES_TO_FULL:-0} > 0 )); then
            charge_note="   $(time_left_human "$MINUTES_TO_FULL") to full"
        fi
        $CHARGE_STALLED && charge_note="   CHARGING BUT NOT MOVING"
        [[ -n $charge_note ]] && row "$(kv_line "CHARGE:" "$(pformat "$LAST_PERC")$charge_note")"
        if (( ${CAPACITY_LOST_MWH:-0} > 0 )); then
            local lost_note
            lost_note="$(capacity_lost_wh) Wh of design lost"
            [[ -n $CAPACITY_COST ]] && lost_note+="   about $CAPACITY_COST to replace"
            row "$(kv_line "LOST:" "$lost_note")"
        fi
        local throttle; throttle=$(throttle_reason)
        [[ $throttle != none ]] && row "$(kv_line "CPU:" "$throttle$( [[ -n $(wp_ctx_get cpufreq_cpu_governor) ]] && printf ' under %s' "$(wp_ctx_get cpufreq_cpu_governor)" )")"
        local pd; pd=$(wp_ctx_get sysfs_pd_voltage_changes)
        [[ -n $pd ]] && [[ $pd -gt 0 ]] && row "$(kv_line "USB-C PD:" "$(wp_ctx_get sysfs_pd_voltage_v)V   $pd renegotiation(s)")"
        if [[ -n $ADAPTER_RATED_W ]]; then
            local draw="unknown"
            [[ -n ${PS_POWER_MW:-} ]] && draw=$(jdec "$PS_POWER_MW" 1000 1)
            row "$(kv_line "ADAPTER:" "rated ${ADAPTER_RATED_W}W   drawing ${draw}W   ${ADAPTER_ADEQUATE}")"
        fi
        row "$(kv_line "SAMPLES:" "idle $SAMPLE_COUNT_IDLE   under load $SAMPLE_COUNT_LOAD")"
        # Context only appears when a reader found something worth a line, so the
        # dashboard stays short on a plain laptop.
        local ctx key val note
        for ctx in vcgencmd_throttle_reason_now nut_ups_status hwmon_rail_label; do
            val=$(wp_ctx_get "$ctx")
            [[ -n $val ]] || continue
            key=${ctx%%_*}
            note=$val
            [[ $ctx == nut_ups_status ]] && note="UPS $val"
            [[ $ctx == hwmon_rail_label ]] && note="hwmon rail $val"
            row "$(kv_line "$(printf '%s:' "$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')")" "$(wp_ctx_colourise "$ctx" "$note")")"
        done
    fi

    row "$(rule '-')"
    row "$(dim "  POWER EVENTS ($EVENT_TOTAL):  under-voltage ${EVENT_KINDS[undervoltage]}   connection ${EVENT_KINDS[connection]}   acpi ${EVENT_KINDS[acpi]}   throttling ${EVENT_KINDS[throttling]}   thermal ${EVENT_KINDS[thermal]}")"
    limit=$(event_view_limit)
    if (( ${#EVENT_TAIL[@]} > limit )); then
        EVENT_VIEW=("${EVENT_TAIL[@]: -limit}")
    else
        EVENT_VIEW=("${EVENT_TAIL[@]}")
    fi
    if (( ${#EVENT_VIEW[@]} == 0 )); then
        row "$(dim "  none yet (watching the journal for ACPI, power and thermal events)")"
    else
        for line in "${EVENT_VIEW[@]}"; do
            row "$(dim "  ${line:0:96}")"
        done
    fi
    row "$(rule '=')"
    case "$VERDICT" in
        HEALTHY)      row "  ${C_GREEN}[ ok ] $VERDICT: $VERDICT_REASON${C_RESET}" ;;
        INTERMITTENT) row "  ${C_YELLOW}[ !  ] $VERDICT: $VERDICT_REASON${C_RESET}" ;;
        BROWNOUT)     row "  ${C_RED}[ !!  ] $VERDICT: $VERDICT_REASON${C_RESET}" ;;
        *)            row "  $VERDICT" ;;
    esac

    if [[ -t 1 ]] && $SHOW_DASHBOARD; then
        tput cup 0 0 2>/dev/null
        for line in "${ROWS[@]}"; do
            printf '%s\n' "$line"
            tput el 2>/dev/null
        done
        for (( i = ${#ROWS[@]}; i < PREV_ROWS; i++ )); do
            printf '%*s' 74 ''
            tput el 2>/dev/null
        done
        PREV_ROWS=${#ROWS[@]}
        tput cup "$(( PREV_ROWS - 1 ))" 0 2>/dev/null
else
        sample_line
        printf '\n'
    fi
}
