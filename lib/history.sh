#!/usr/bin/env bash
# WattPulse: health history, the report mode and sink self test.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# These modules share one set of globals across files.

# ---------------------------------------------------------------------------
# History.
#
# One row per day per machine. The point is not a pretty graph, it is answering
# "is this adapter worse than it was last month": capacitors fail slowly, a rail
# drifts a few percent over months, and by the time it browns out the damage is
# long done. A single reading cannot show a trend; a row a day can.
#
# Written only when --history is asked for, never as a side effect of monitoring,
# because writing into a user's home directory unasked is not a diagnostic's job.
# ---------------------------------------------------------------------------
# tag is last so a file written before it existed still parses: the reader counts
# the header columns rather than assuming a position.
HISTORY_HEADER="date,host,supply,voltage_v,sag_loaded_pct,health_pct,cycles,power_w,adapter_w,verdict,verdict_cause,charge_pct,floor_breach,tag"

# A tag goes into a CSV, so anything that could break the row is replaced. A comma
# here would shift every later field into the wrong column, which is the same
# failure mode this tool exists to catch in hardware.
#
# Everything outside a conservative allow list becomes one underscore, so the
# result is predictable: a tag typed on a phone keyboard comes out the same on a
# desktop, and no input can invent a column or a quote.
history_sanitise_tag() {
    local t=$1 out="" i ch
    for (( i = 0; i < ${#t}; i++ )); do
        ch=${t:i:1}
        case $ch in
            [A-Za-z0-9._+-]) out+=$ch ;;
            *) out+="_" ;;
        esac
    done
    printf '%s' "${out:0:32}"
}

history_append() {
    [[ -n $HISTORY_FILE ]] || return 0
    [[ $HISTORY_FILE == /dev/null ]] && return 0

    local dir=${HISTORY_FILE%/*}
    if [[ -n $dir && $dir != "$HISTORY_FILE" && ! -d $dir ]]; then
        mkdir -p "$dir" 2>/dev/null || { warn "cannot create $dir, history disabled"; HISTORY_FILE=""; return 1; }
    fi

    # One row per day per tag. A machine that runs hourly for a month should not
    # produce 720 rows that all say the same thing, and the tag is part of the key
    # precisely so that a dock and undock comparison can be made on the same day.
    local today host tag
    today=$(date +%F)
    host=$(hostname_s)
    tag=$(history_sanitise_tag "$HISTORY_TAG")
    if [[ -r $HISTORY_FILE ]]; then
        if [[ $(cut -d, -f1,2,14 < "$HISTORY_FILE" | grep -c "^$today,$host,$tag\$") -gt 0 ]]; then
            return 0
        fi
    else
        printf '%s\n' "$HISTORY_HEADER" > "$HISTORY_FILE" 2>/dev/null \
            || { warn "cannot write $HISTORY_FILE, history disabled"; HISTORY_FILE=""; return 1; }
    fi

    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$today" "$host" "${PS_SUPPLY_NAME:-unknown}" \
        "$(jdec "$LAST_VOLT_UV" 1000000 3)" \
        "$(sag_loaded_pct)" \
        "$( [[ -n ${PS_HEALTH_PCT:-} ]] && bp_str "$PS_HEALTH_PCT" || printf 'null')" \
        "$( [[ -n ${PS_CYCLES:-} ]] && printf '%s' "${PS_CYCLES}" || printf 'null')" \
        "$( [[ -n ${PS_POWER_MW:-} ]] && jdec "$PS_POWER_MW" 1000 3 || printf 'null')" \
        "$( [[ -n ${ADAPTER_RATED_W:-} ]] && printf '%s' "${ADAPTER_RATED_W}" || printf 'null')" \
        "$VERDICT" "${VERDICT_CAUSE:-none}" \
        "$( $HAVE_PCT && printf '%s' "$LAST_PERC" || printf 'null')" \
        "$FLOOR_BREACH" "$tag" >> "$HISTORY_FILE" 2>/dev/null \
        || warn "cannot append to $HISTORY_FILE"
    return 0
}

# history_column <file> <column number, 1 based>
history_column() {
    [[ -r $1 ]] || return 1
    tail -n +2 "$1" | cut -d, -f"$2" 2>/dev/null
}

# sparkline <values...> : eight block characters, so a trend is readable in a
# terminal without any dependency. Rescales to the window, because the absolute
# numbers are in the table beside it.
sparkline() {
    local -a vals=("$@")
    (( ${#vals[@]} > 0 )) || { printf ''; return 0; }
    local blocks='▁▂▃▄▅▆▇█'
    # Scaled to thousandths, not truncated to whole numbers: a supply drifting
    # from 12.58V to 12.22V is invisible if every reading collapses to "12".
    local -a ints=()
    local v min max i out=''
    for v in "${vals[@]}"; do
        [[ $v =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || v=0
        split_decimal "$v"
        ints+=( $(( D_WHOLE * 1000 + D_FRAC / 1000 )) )
    done
    min=${ints[0]}
    max=${ints[0]}
    for v in "${ints[@]}"; do
        (( v < min )) && min=$v
        (( v > max )) && max=$v
    done
    for v in "${ints[@]}"; do
        i=0
        (( max > min )) && i=$(( (v - min) * 7 / (max - min) ))
        out+=${blocks:i:1}
    done
    printf '%s' "$out"
}

# ---------------------------------------------------------------------------
# report: what the history says, including drift against the first window.
#
# Drift is reported as a percentage change in median loaded voltage, because that
# is the number that moves first on a supply that is dying. A month of history is
# what makes it visible at all.
# ---------------------------------------------------------------------------
# median_tenths: median as an integer number of tenths, so callers that need to
# do arithmetic do not have to parse a decimal string.
median_tenths() {
    local -a sorted=()
    local v
    for v in "$@"; do
        [[ $v =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || continue
        split_decimal "$v"
        # Tenths of a unit: enough resolution for a rail and for a percentage.
        sorted+=( $(( D_WHOLE * 10 + D_FRAC / 100000 )) )
    done
    (( ${#sorted[@]} == 0 )) && return 1
    printf '%s\n' "${sorted[@]}" | sort -n \
        | awk '{a[NR]=$1} END {print (NR%2) ? a[(NR+1)/2] : int((a[NR/2]+a[NR/2+1])/2)}'
}

median_of() {
    local m
    m=$(median_tenths "$@") || return 1
    [[ $m =~ ^-?[0-9]+$ ]] || return 1
    printf '%d.%d' "$(( m / 10 ))" "$(( m % 10 ))"
}

report() {
    local file=${1:-$WATTPULSE_HISTORY} days=${2:-90}
    if [[ ! -r $file ]]; then
        printf 'No history yet at %s\n' "$file"
        printf 'Run a session with --history to start one, for example:\n'
        printf '  %s -s -t 120 --history\n\n' "${0##*/}"
        return 0
    fi

    local host; host=$(hostname_s)
    local cutoff; cutoff=$(date -d "-$days days" +%F 2>/dev/null || date +%F)

    # A file written before the tag column has one field fewer, and hard coding
    # the position would shift every column after it.
    local tag_col=14 header
    header=$(head -1 "$file")
    [[ $header == *,tag ]] || tag_col=13

    local -a volts=() healths=() sags=() dates=() tags=()
    local line tag=""
    # Field order must match HISTORY_HEADER exactly, supply included.
    while IFS=, read -r d h sup v sag hp cy pw ad vd cause ch fb tag; do
        [[ $d == date || -z ${d:-} ]] && continue
        [[ $h != "$host" ]] && continue
        [[ -n $cutoff && $d < $cutoff ]] && continue
        dates+=("$d"); volts+=("$v")
        sags+=("$sag"); healths+=("$hp")
        if (( tag_col == 14 )); then tags+=("$tag"); else tags+=(""); fi
    done < "$file"

    printf '%s\n' "$HISTORY_HEADER"
    local i
    for (( i = 0; i < ${#dates[@]}; i++ )); do
        printf '%s\n' "$(sed -n "$(( i + 2 ))p" "$file")"
    done

    if (( ${#volts[@]} == 0 )); then
        printf '\nNo rows for this host in the last %s days.\n' "$days"
        return 0
    fi

    printf '\nHealth trend, %s over %s days (%s samples):\n' "$host" "$days" "${#volts[@]}"
    printf '  loaded voltage  %s   %sV\n' "$(sparkline "${volts[@]}")" "$(median_of "${volts[@]}")"
    printf '  loaded sag      %s   median %s%%\n' "$(sparkline "${sags[@]}")" "$(median_of "${sags[@]}")"
    local real_health=()
    for i in "${healths[@]}"; do [[ $i == null ]] || real_health+=("$i"); done
    if (( ${#real_health[@]} > 0 )); then
        printf '  capacity        %s   median %s%%\n' "$(sparkline "${real_health[@]}")" "$(median_of "${real_health[@]}")"
    fi

    # Drift: the newest third against the oldest third, so one odd day cannot
    # decide the answer.
    local n=${#volts[@]}
    local third=$(( n / 3 ))
    if (( n >= 6 && third >= 1 )); then
        local -a old=("${volts[@]:0:third}") new=("${volts[@]: -third}")
        local old_med new_med delta
        old_med=$(median_tenths "${old[@]}")
        new_med=$(median_tenths "${new[@]}")
        if [[ $old_med =~ ^-?[0-9]+$ && $new_med =~ ^-?[0-9]+$ ]] && (( old_med > 0 )); then
            # Both medians are tenths of a volt, so the ratio is the same.
            delta=$(( (new_med - old_med) * 10000 / old_med ))
            printf '\n  drift: %sV -> %sV median loaded voltage, %s%%\n' \
                "$(median_of "${old[@]}")" "$(median_of "${new[@]}")" "$(bp_str "$delta")"
            if (( delta <= -300 )); then
                printf '  That is a real decline. A supply rarely recovers, so treat the\n'
                printf '  adapter or cells as consumable rather than looking for a fault.\n'
            elif (( delta <= -100 )); then
                printf '  A slow decline worth watching. Nothing to replace yet.\n'
            else
                printf '  Stable.\n'
            fi
        fi
    else
        printf '\n  Need at least 6 rows to measure drift; %s so far.\n' "${#volts[@]}"
    fi
    return 0
}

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
# ---------------------------------------------------------------------------
# explain: the verdict in plain English, with the steps to take.
#
# Everything here is already computed; this only phrases it. The point is that
# "loaded sag 22% with health 94%: the adapter, not the battery" is an answer
# someone can act on without knowing what a sag percentage is.
# ---------------------------------------------------------------------------
explain() {
    local cause=${VERDICT_CAUSE:-none}
    local sag_loaded health_pct adapter health
    sag_loaded=$(sag_loaded_pct)
    health_pct=${PS_HEALTH_PCT:-}
    health="unknown"
    [[ -n $health_pct ]] && health="$(bp_str "$health_pct")%"
    adapter=${ADAPTER_RATED_W:-}

    banner_compact
    printf '\n'
    printf '  %s\n' "${C_BOLD}What WattPulse measured${C_RESET}"
    printf '    supply        %s\n' "${PS_SUPPLY_NAME:-unknown}"
    printf '    voltage       %s (min %s, max %s, floor %s)\n' \
        "$(vformat "$LAST_VOLT_UV")" "$(vformat "$MIN_V_UV")" "$(vformat "$MAX_V_UV")" "$(vformat "$(floor_volt)")"
    printf '    capacity      %s' "$health"
    [[ -n ${PS_CYCLES:-} ]] && printf ' over %s cycles' "${PS_CYCLES}"
    printf '\n'
    printf '    loaded sag    %s%% over %s sample(s) under load\n' "$sag_loaded" "$SAMPLE_COUNT_LOAD"
    if (( SAMPLE_COUNT_LOAD > 0 )); then
        printf '    load          %s average, peak %s, %s\n' \
            "$(bp_str "$(load_loaded_avg)")" "$(bp_str "$LOAD_PEAK_TENTHS")" \
            "$( $LOAD_SUSTAINED && printf 'sustained' || printf 'NOT SUSTAINED, so the sag figure is optimistic' )"
    fi
    printf '    rail noise    %s mV\n' "$(ripple_stddev_mv)"
    local lost; lost=$(capacity_lost_wh)
    if [[ $lost != null ]]; then
        printf '    wear lost     %s Wh of design%s\n' "$lost" \
            "$( [[ -n $CAPACITY_COST ]] && printf ', about %s to replace' "$CAPACITY_COST")"
    fi
    local rate; rate=$(charge_rate_pct_hour)
    [[ $rate != null ]] && printf '    charge rate   %s%%/h\n' "$rate"
    (( ${MINUTES_TO_FULL:-0} > 0 )) && printf '    time to full  %s\n' "$(time_left_human "$MINUTES_TO_FULL")"
    $CHARGE_STALLED && printf '    charging      on mains but the charge state is not moving\n'
    [[ -n $adapter ]] && printf '    adapter       rated %s W, drawing %s W\n' \
        "$adapter" "$( [[ -n ${PS_POWER_MW:-} ]] && jdec "$PS_POWER_MW" 1000 0 || printf 'unknown')"
    local reason; reason=$(wp_ctx_get vcgencmd_throttle_reason_now)
    [[ -n $reason ]] && printf '    throttle      %s\n' "$reason"
    # Clocks, because a sag figure measured while the driver was holding the clock
    # down is not the sag figure the rail would give with the machine at full speed.
    local clock; clock=$(throttle_reason)
    if [[ $clock != none ]]; then
        local ceiling=""
        [[ -n $(wp_ctx_get cpufreq_cpu_max_freq_khz) ]] && \
            ceiling="   ceiling $(( $(wp_ctx_get cpufreq_cpu_max_freq_khz) / 1000 ))MHz"
        [[ -n $(wp_ctx_get cpufreq_cpu_package_w) ]] && \
            ceiling+="   package $(( $(wp_ctx_get cpufreq_cpu_package_w) / 1000 ))W"
        printf '    clocks        %s%s\n' "$clock" "$ceiling"
    fi
    local onbat; onbat=$(wp_ctx_get nut_ups_status)
    [[ -n $onbat ]] && printf '    ups           %s\n' "$onbat"

    printf '\n  %s\n' "${C_BOLD}What that means${C_RESET}"
    case "$cause" in
        adapter_undersized)
            printf '    The adapter cannot supply what the machine is asking for. The battery\n'
            printf '    is making up the difference, which is why it drains while plugged in.\n'
            printf '\n  %s\n' "${C_BOLD}Do this, in order${C_RESET}"
            printf '    1. Read the wattage on the charger label and compare it with what this\n'
            printf '       machine draws under load, shown above.\n'
            [[ -n $adapter ]] && printf '    2. The driver reports the adapter as %sW. If the label says less,\n' "$adapter"
            printf '    3. Try the charger that shipped with the machine, then a higher rated one.\n'
            printf '    4. A third party charger of the right wattage is fine. A dock or a splitter\n'
            printf '       in the chain is the usual culprit when the brick itself is correct.\n'
            ;;
        charge_stalled)
            printf '    On mains and reporting charging, but the charge state has not moved\n'
            printf '    under load. The pack is not accepting the charge it is being given.\n'
            printf '\n  %s\n' "${C_BOLD}Do this, in order${C_RESET}"
            printf '    1. Check the charger first: a failing brick often charges slowly\n'
            printf '       before it stops charging at all.\n'
            printf '    2. Then check the pack, and its contacts. A worn pack takes charge\n'
            printf '       badly even from a good supply.\n'
            printf '    3. Compare the charge rate with and without the dock before blaming\n'
            printf '       either: wattpulse --history --tag dock, then again with undock.\n'
            ;;
        pd_flapping)
            printf '    The USB-C supply keeps renegotiating while the rail otherwise holds\n'
            printf '    steady. That is a contact problem at the dock, the cable or the\n'
            printf '    charger, not a supply with too little headroom.\n'
            printf '\n  %s\n' "${C_BOLD}Do this, in order${C_RESET}"
            printf '    1. Reseat the cable at both ends, then try a different cable.\n'
            printf '    2. Test the charger alone, with no dock in the path.\n'
            printf '    3. Compare sag with the labels: --history --tag dock, then undock.\n'
            ;;
        capacity)
            printf '    The cells have worn. They sag under load exactly the way a bad adapter\n'
            printf '    does, which is why this is called out separately.\n'
            printf '\n  %s\n' "${C_BOLD}Do this, in order${C_RESET}"
            printf '    1. A new adapter will not help. Budget for a battery or cell pack.\n'
            printf '    2. Below about 60%% of design, expect the machine to be cut off under load.\n'
            printf '    3. Compare with --history over a few weeks to see the rate of decline.\n'
            ;;
        floor)
            printf '    The rail went below the limit the hardware or firmware itself considers\n'
            printf '    critical. This is a hard fault, not a percentage that looks bad.\n'
            printf '\n  %s\n' "${C_BOLD}Do this, in order${C_RESET}"
            printf '    1. On a Pi, this is the same event as the under-voltage warning: use a\n'
            printf '       3A supply and a shorter or thicker cable.\n'
            printf '    2. On a laptop, clean the port and check the cable where it meets it.\n'
            printf '    3. If it persists on mains with a known good adapter, the DC port or the\n'
            printf '       board is next.\n'
            ;;
        ripple)
            printf '    The rail is noisy while its average voltage still looks correct. That is\n'
            printf '    what a supply with drying capacitors does, usually years before it browns\n'
            printf '    out. Nothing else measures this.\n'
            printf '\n  %s\n' "${C_BOLD}Do this, in order${C_RESET}"
            printf '    1. Nothing urgent. This is a reason to buy the replacement, not to panic.\n'
            printf '    2. Keep an eye on the history: a rising trend is the failure progressing.\n'
            printf '    3. If it reaches the sag threshold under load, treat it as a fault.\n'
            ;;
        sag)
            printf '    The rail holds at rest and collapses under load. That is the signature of\n'
            printf '    a supply with too little headroom, or of high resistance in the cable.\n'
            $LOAD_SUSTAINED || printf '    Note the load was not sustained, so this figure is optimistic.\n'
            printf '\n  %s\n' "${C_BOLD}Do this, in order${C_RESET}"
            printf '    1. A cable is the cheapest thing to change and the most common fault.\n'
            printf '    2. Compare the minimum voltage with the floor above: the margin is small\n'
            printf '       when the two are close.\n'
            printf '    3. On a Pi, peripherals on the same rail make an adequate supply inadequate.\n'
            ;;
        undervoltage_flag)
            printf '    The firmware is reporting under-voltage now. On a Pi this is the flag the\n'
            printf '    kernel warns about, and it is often set with no rail reading published.\n'
            printf '\n  %s\n' "${C_BOLD}Do this, in order${C_RESET}"
            printf '    1. 5V 3A supply, and a cable that is not a thin charge cable.\n'
            printf '    2. vcgencmd get_throttled shows the sticky flags; the "has happened" bits\n'
            printf '       stay set until reboot, so read the "now" ones.\n'
            ;;
        mains_unstable)
            printf '    The UPS is carrying the load, so the mains input is not holding. On a\n'
            printf '    home lab this is the same fault as a bad adapter, one level up.\n'
            printf '\n  %s\n' "${C_BOLD}Do this, in order${C_RESET}"
            printf '    1. Check input.transfer.reason on the UPS for what it considered wrong.\n'
            printf '    2. A cable or a PSU that cannot hold its output is the usual cause.\n'
            printf '    3. If the runtime is short, the battery pack may also need replacing.\n'
            ;;
        connection)
            printf '    The supply voltage held, but the machine saw power state changes. That is\n'
            printf '    a connection fault, not an electrical capacity problem.\n'
            printf '\n  %s\n' "${C_BOLD}Do this, in order${C_RESET}"
            printf '    1. The toothpick trick: clean the corners of a magnetic port.\n'
            printf '    2. Check that the centre pin springs back, and look for blackening.\n'
            printf '    3. Wiggle the cable at the port while watching the dashboard: a change\n'
            printf '       here confirms it.\n'
            ;;
        none)
            printf '    Nothing wrong found. Voltage held within %s%%, capacity is %s, and no\n' \
                "$(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")" "$health"
            printf '    power state changes were logged.\n'
            printf '\n  %s\n' "${C_BOLD}Keep watching${C_RESET}"
            printf '    1. Run it under load, once a month: idle readings hide sag.\n'
            printf '    2. Add --history so drift is visible before it becomes a brownout.\n'
            ;;
        *)
            printf '    No readings were captured, so there is nothing to conclude.\n'
            printf '\n  %s\n' "${C_BOLD}Do this, in order${C_RESET}"
            printf '    1. Run --doctor and read what it found.\n'
            printf '    2. On a machine with no battery, a mains rail or a hwmon rail is the\n'
            printf '       fallback; check that one of those is publishing a voltage.\n'
            ;;
    esac
    printf '\n'
    return 0
}

# ---------------------------------------------------------------------------
# Labelled groups, the safe answer to "is the dock the problem".
#
# The tempting test is to unplug the dock and measure, which means switching a
# plug. This does the same comparison from measurements already taken: label the
# sessions with --tag and compare the groups. Nothing is switched, nothing is
# cycled, and the comparison uses days of data rather than one lucky minute.
# ---------------------------------------------------------------------------
report_compare() {
    local file=$1 spec=$2 days=${3:-90}
    if [[ ! -r $file ]]; then
        printf 'No history yet at %s\n\n' "$file"
        return 0
    fi

    local host; host=$(hostname_s)
    local cutoff; cutoff=$(date -d "-$days days" +%F 2>/dev/null || date +%F)

    local -a wanted=()
    read -r -a wanted <<< "${spec//,/ }"

    printf '%s\n' "${C_BOLD}Labelled comparison on $host${C_RESET}"
    printf '  %-18s %5s %10s %10s %10s %10s\n' "tag" "rows" "med V" "med sag" "med cap" "span"
    local tag i rows=0
    for tag in "${wanted[@]}"; do
        [[ -n $tag ]] || continue
        local -a gv=() gs=() gh=() gd=()
        while IFS=, read -r d h sup v sag hp cy pw ad vd cause ch fb gtag; do
            [[ $d == date || -z ${d:-} ]] && continue
            [[ $h == "$host" ]] || continue
            [[ $gtag == "$tag" ]] || continue
            [[ -n $cutoff && $d < $cutoff ]] && continue
            gd+=("$d"); gv+=("$v"); gs+=("$sag"); gh+=("$hp")
        done < "$file"
        if (( ${#gv[@]} == 0 )); then
            printf '  %-18s %5s %s\n' "$tag" "0" "no rows with this tag in the window"
            continue
        fi
        local -a real_h=()
        for hp in "${gh[@]}"; do [[ $hp == null ]] || real_h+=("$hp"); done
        printf '  %-18s %5d %10s %9s%% %9s%% %10s\n' \
            "$tag" "${#gv[@]}" "$(median_of "${gv[@]}")" "$(median_of "${gs[@]}")" \
            "$( (( ${#real_h[@]} > 0 )) && median_of "${real_h[@]}" || printf 'n/a')" \
            "${gd[0]} to ${gd[${#gd[@]}-1]}"
        rows=$(( rows + ${#gv[@]} ))
    done

    if (( rows == 0 )); then
        printf '\n  No rows matched. Label a session with --tag NAME and rerun.\n'
        return 0
    fi

    printf '\n  Compare the med sag column first: that is the number a dock moves.\n'
    printf '  A gap of a couple of percent between two tags on the same machine is a\n'
    printf '  real difference in what is feeding it, not measurement noise.\n'
    return 0
}

# report_tags: what labels exist, so --compare can be spelled without guessing.
report_tags() {
    local file=$1
    [[ -r $file ]] || return 1
    local header
    header=$(head -1 "$file")
    [[ $header == *,tag ]] || { printf 'no tag column in %s\n' "$file"; return 1; }
    local host; host=$(hostname_s)
    tail -n +2 "$file" | awk -F, -v host="$host" '$2 == host { print $14 }' \
        | sort | uniq -c | sort -rn
}
