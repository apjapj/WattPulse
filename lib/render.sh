#!/usr/bin/env bash
# WattPulse: Dashboard, session summary and report rendering.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The whole module split runs on one set of globals: a variable assigned here is
# read by a different file, which shellcheck cannot see without -x. Every SC2034
# in this file is therefore a false positive, so the check is disabled for the
# file rather than with a growing list of line level exceptions.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.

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
    printf '%s host=%s sample volt=%s charge=%s sag_total=%s%% sag_loaded=%s%% state=%s verdict=%s events=%s' \
        "$(now_iso)" "$(hostname_s)" "$(vformat "$LAST_VOLT_UV")" "$(charge_pct_str)" \
        "$(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")" "$(sag_loaded_pct)" \
        "${PS_STATE:-unknown}" "$VERDICT" "$EVENT_TOTAL"
}
render_dashboard() {
    local now elapsed remaining stress_note line limit i hcolor
    # Qualified rather than always shown: a sag number measured at a load that
    # dropped mid test is flattering, and saying so once is enough.
    local LOAD_NOTE=""
    if (( SAMPLE_COUNT_LOAD > 0 )); then
        LOAD_NOTE="   test $(bp_str "$(load_loaded_avg)") peak $(bp_str "$LOAD_PEAK_TENTHS")"
        $LOAD_SUSTAINED || LOAD_NOTE="$LOAD_NOTE NOT SUSTAINED"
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
        row "$(kv_line "SAG:" "total $(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")%   idle $(sag_idle_pct)%   under load $(sag_loaded_pct)%")"
        row "$(kv_line "LOAD:" "$(bp_str "$LOAD_AVG_TENTHS")   ripple $(ripple_stddev_mv)mV$LOAD_NOTE")"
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
    stress-ng --cpu "$(nproc)" --timeout "${secs}s" --quiet &>/dev/null &
    STRESS_PID=$!
    STRESS_DEADLINE=$(( $(date +%s) + secs ))
    msg "stress-ng running for ${secs}s (pid $STRESS_PID)"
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
# ---------------------------------------------------------------------------
# Session teardown and summary.
# ---------------------------------------------------------------------------
print_summary() {
    local sag_total sag_loaded sag_idle floor session_label
    sag_total=$(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")
    sag_loaded=$(sag_loaded_pct)
    sag_idle=$(sag_idle_pct)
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
    printf '  %-16s total %s%%   idle %s%%   under load %s%%\n' "SAG:" "$sag_total" "$sag_idle" "$sag_loaded"
    # A sag figure means nothing without the load it was taken at, and a load
    # test that got throttled part way through produces a flattering number.
    printf '  %-16s %s   ripple %smV' "LOAD:" "$(bp_str "$LOAD_AVG_TENTHS")" "$(ripple_stddev_mv)"
    if (( SAMPLE_COUNT_LOAD > 0 )); then
        printf '   under test %s (peak %s)' "$(bp_str "$(load_loaded_avg)")" "$(bp_str "$LOAD_PEAK_TENTHS")"
    fi
    printf '\n'
    $LOAD_SUSTAINED || printf '  %-16s load was not sustained, so the sag figure is optimistic\n' ""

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
