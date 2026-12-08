#!/usr/bin/env bash
# WattPulse: Explain mode: the verdict in plain English, with the steps to take.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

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
    if [[ -n $sag_loaded ]]; then
        printf '    loaded sag    %s%% over %s sample(s) under load\n' "$sag_loaded" "$SAMPLE_COUNT_LOAD"
    else
        printf '    loaded sag    not measured: no sample was taken under load\n'
    fi
    if (( SAMPLE_COUNT_LOAD > 0 )); then
        printf '    load          %s average, peak %s, %s\n' \
            "$(tenths_str "$(load_loaded_avg)")" "$(tenths_str "$LOAD_PEAK_TENTHS")" \
            "$( $LOAD_SUSTAINED && printf 'sustained' || printf 'NOT SUSTAINED, so the sag figure is optimistic' )"
        # What the test asked for. The load average above is the machine's, not
        # ours, so on its own it cannot be told apart from somebody else's work.
        printf '    load applied  %s of %s cores, %s left free, %s runnable at peak\n' \
            "$LOAD_CPUS_APPLIED" "$LOAD_CPUS_TOTAL" "$LOAD_CPUS_RESERVED" "$LOAD_RUNNING_MAX"
        printf '    before test   %s, which is what the machine was already doing\n' \
            "$(tenths_str "$LOAD_AVG_BEFORE_TENTHS")"
        if $LOAD_CONTAMINATED; then
            printf '    WARNING: the machine was already busy before the test began, so the\n'
            printf '    sag figure carries that demand on the supply as well. Repeat it on an\n'
            printf '    idle machine before treating it as the supply behaviour.\n'
        fi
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
            printf '    2. Compare the wattage on the charger label with what this\n'
            printf '       machine draws under load, shown above.\n'
            [[ -n $adapter ]] && printf '       The driver reports its adapter as %sW; if the label says less,\n       the label is the one to trust.\n' "$adapter"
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
            printf '       0x50005 is happening now; 0x50000 happened earlier.\n'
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
