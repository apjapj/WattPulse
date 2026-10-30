#!/usr/bin/env bash
# WattPulse: Fixed-point maths, JSON helpers, the sensor layer and sample accounting.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The whole module split runs on one set of globals: a variable assigned here is
# read by a different file, which shellcheck cannot see without -x. Every SC2034
# in this file is therefore a false positive, so the check is disabled for the
# file rather than with a growing list of line level exceptions.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.

# ---------------------------------------------------------------------------
# Fixed-point maths on integer micro-units. Percentages are carried as integer
# basis points (1 bp = 0.01%) so the sampling loop never forks bc or awk.
# ---------------------------------------------------------------------------
D_WHOLE=0
D_FRAC=0
split_decimal() { # "12.60" -> D_WHOLE=12 D_FRAC=600000, sign kept on D_WHOLE
    local v=$1 sign="" whole frac
    if [[ $v == -* ]]; then sign="-"; v=${v#-}; fi
    whole=${v%%.*}
    frac=""
    [[ $v == *.* ]] && frac=${v#*.}
    [[ $whole =~ ^[0-9]+$ ]] || whole=0
    [[ $frac =~ ^[0-9]*$ ]] || frac=0
    while (( ${#frac} < 6 )); do frac+="0"; done
    D_WHOLE=$sign$(( 10#$whole ))
    D_FRAC=$(( 10#${frac:0:6} ))
}

to_bp() { # decimal string -> string with two decimals, no leading zeros in the integer part
    split_decimal "$1"
    printf -- '%d.%02d' "$D_WHOLE" "$(( D_FRAC / 10000 ))"
}

bp_str() { # basis points -> decimal string, negatives included
    local v=$1 sign=""
    # Bash truncates a negative division toward zero and leaves the remainder
    # negative, so -240 bp would print as "-2.-40" without the sign split.
    if (( v < 0 )); then
        sign='-'
        v=$(( -v ))
    fi
    printf -- '%s%d.%02d' "$sign" "$(( v / 100 ))" "$(( v % 100 ))"
}

# tenths_str <tenths> -> one decimal place, for the load average fields.
#
# bp_str takes basis points, and the load figures are tenths, which is why they
# read ten times too small everywhere they were published or printed.
tenths_str() {
    local v=$1 sign=""
    if (( v < 0 )); then
        sign='-'
        v=$(( -v ))
    fi
    printf -- '%s%d.%d' "$sign" "$(( v / 10 ))" "$(( v % 10 ))"
}

# ---------------------------------------------------------------------------
# Running cost. Pure integer maths, like the rest of the tool, so a calculator
# works on a machine with no hardware and in `--selftest` without fixtures.
#
# Units: milliwatts, hundredths of an hour, days, and milli-currency per kWh.
# The last one is the same convention as WATTPULSE_CAPACITY_COST_MILLI_PER_WH,
# where 300 means 0.300 per kWh.
# ---------------------------------------------------------------------------
cost_mwh_year() { # <milliwatts> <hours in hundredths> <days> -> milliwatt hours
    printf '%d' $(( $1 * $2 * $3 / 100 ))
}

cost_wall_mw() { # <milliwatts> <efficiency in basis points> -> milliwatts at the wall
    local eff=${2:-0}
    (( eff > 0 )) || { printf '%d' "$1"; return 0; }
    printf '%d' $(( $1 * 10000 / eff ))
}

cost_kwh_year() { # <milliwatts> <hours in hundredths> <days>
    jdec "$(cost_mwh_year "$1" "$2" "$3")" 1000000 2
}

cost_money_milli_year() { # <milliwatts> <hours in hundredths> <days> <price milli/kWh>
    printf '%d' $(( $(cost_mwh_year "$1" "$2" "$3") * $4 / 1000000 ))
}

cost_money_year() { # <milliwatts> <hours in hundredths> <days> <price milli/kWh>
    jdec "$(cost_money_milli_year "$1" "$2" "$3" "$4")" 1000 2
}

# drop_bp <numerator> <denominator> -> the ratio as basis points, clamped at zero
drop_bp() {
    local num=$1 den=$2
    (( den > 0 )) || { printf '0'; return; }
    (( num < 0 )) && num=0
    printf '%d' $((num * 10000 / den))
}

sag_bp() {
    local max=$1 min=$2
    (( max > 0 )) || { printf '0'; return; }
    drop_bp $((max - min)) "$max"
}

# Threshold comparisons work on the "12.34" strings used in the config, so they
# share one parse path: split_decimal then compare in hundredths.
bp_cmp() { # bp_cmp <a> <b> -> prints -1, 0 or 1
    split_decimal "$1"
    local a=$(( D_WHOLE * 100 + D_FRAC / 10000 ))
    split_decimal "$2"
    local b=$(( D_WHOLE * 100 + D_FRAC / 10000 ))
    if (( a > b )); then
        printf '1'
    elif (( a < b )); then
        printf -- '-1'
    else
        printf '0'
    fi
}

bp_gt() { [[ $(bp_cmp "$1" "$2") == 1 ]]; }
bp_ge() { [[ $(bp_cmp "$1" "$2") != -1 ]]; }
bp_lt() { [[ $(bp_cmp "$1" "$2") == -1 ]]; }

# ---------------------------------------------------------------------------
# JSON emission. Payloads are deliberately flat (scalars only) so sinks can read
# them with sed and never need jq.
# ---------------------------------------------------------------------------
json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}


jdec() { # integer -> decimal string. Args: value, divisor, decimal places.
    local raw=${1:-} div=${2:-1} places=${3:-3} i scale=1
    [[ $raw =~ ^-?[0-9]+$ ]] || { printf 'null'; return; }
    local sign="" v=$raw
    if (( v < 0 )); then sign='-'; v=$(( -v )); fi
    for (( i = 0; i < places; i++ )); do scale=$(( scale * 10 )); done
    printf '%s%d.%0*d' "$sign" $(( v / div )) "$places" $(( (v % div) * scale / div ))
}

jint() { # integer, or JSON null when the driver does not publish it
    local v=${1:-}
    [[ $v =~ ^-?[0-9]+$ ]] || { printf 'null'; return; }
    printf '%d' "$v"
}

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
hostname_s() { hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || printf 'unknown'; }
uv_from_volts() {
    local v=${1%%[!0-9.]*}
    [[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
    split_decimal "$v"
    printf '%d' $(( D_WHOLE * 1000000 + D_FRAC ))
}

jnum_mw() { # watts with decimals -> milliwatts
    local v=${1%%[!0-9.]*}
    split_decimal "$v"
    printf '%d' $(( D_WHOLE * 1000 + D_FRAC / 1000 ))
}

# ---------------------------------------------------------------------------
# read_power: run every active reader and reconcile what they found.
#
# Readers speak in PS_* variables; the rest of the tool has always used
# VOLT_FLOOR_UV and NOMINAL_V_UV for the reference rail, so they are synced here
# rather than renaming every call site.
# ---------------------------------------------------------------------------
read_power() {
    reader_read_all || return 1
    VOLT_FLOOR_UV=$PS_VOLT_FLOOR_UV
    NOMINAL_V_UV=$PS_NOMINAL_V_UV
    # on_battery is the UPS signal only. A Raspberry Pi under-voltage flag is a
    # different fact and is already published as vcgencmd_under_voltage_now; it
    # must not make a machine with no UPS report that it is running from one.
    ON_BATTERY=$(wp_ctx_get nut_ups_on_battery)
    return 0
}

HAVE_PCT=false

# ---------------------------------------------------------------------------
# Ripple and load validity.
#
# Two things that make a sag number mean something, and both were missing.
#
# Ripple is the standard deviation of the readings rather than their spread. A
# supply whose capacitors are drying out shows elevated noise while its average
# voltage still looks right, which is exactly the failure that stays invisible
# until it browns out. This is the noise in what the kernel reports, not a
# multimeter reading: it catches a flapping rail, and it will not catch a quiet
# one. Millivolts are the unit, so the sums of squares stay well inside 64 bits.
#
# Load validity answers a question the sag number cannot answer by itself. A
# stress test that gets thermally throttled part way through is applying less
# load at the end, so a rail that sagged early and recovered looks healthy by the
# finish. Recording the load each reading was taken at means the figure can be
# qualified: "8% at a load of 1.2" is a different claim from "8% at a load of 8".
# ---------------------------------------------------------------------------
RIPPLE_COUNT=0
RIPPLE_SUM=0
RIPPLE_SQ=0
RIPPLE_STDDEV_MV=0
RIPPLE_CV_BP=0
RIPPLE_WORST_MV=0
LOAD_AVG_TENTHS=0
LOAD_LOADED_TENTHS=0
LOAD_PEAK_TENTHS=0
LOAD_AVG_BEFORE_TENTHS=0
LOAD_RUNNING_MAX=0
LOAD_CPUS_TOTAL=0
LOAD_CPUS_APPLIED=0
LOAD_CPUS_RESERVED=0
LOAD_CONTAMINATED=false
LOAD_SAMPLES=0
LOAD_SUSTAINED=true

# integer_sqrt <non-negative integer> : Newton's method, because bash has no
# floating point and bc is no longer a dependency.
integer_sqrt() {
    local n=$1
    (( n <= 0 )) && { printf '0'; return; }
    local x=$n y
    # x*x must stay inside 64 bits, so the seed is capped at the square root of
    # the largest integer. Anything above that is not a voltage.
    (( x > 3000000000 )) && x=3000000000
    while :; do
        y=$(( (x + n / x) / 2 ))
        (( y >= x )) && break
        x=$y
    done
    printf '%d' "$x"
}

load_avg_tenths() { # one minute load average, in tenths, 0 when unavailable
    local raw=""
    [[ -r /proc/loadavg ]] && read -r raw _ </proc/loadavg
    [[ $raw =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 0
    local whole=${raw%%.*} frac=${raw#*.}
    [[ $frac == "$raw" ]] && frac=0
    while (( ${#frac} < 3 )); do frac+="0"; done
    printf '%d' $(( 10#$whole * 10 + 10#${frac:0:1} ))
}

ripple_update() { # ripple_update <microvolts>
    local uv=$1 mv
    (( uv > 0 )) || return 0
    mv=$(( uv / 1000 ))
    RIPPLE_COUNT=$(( RIPPLE_COUNT + 1 ))
    RIPPLE_SUM=$(( RIPPLE_SUM + mv ))
    RIPPLE_SQ=$(( RIPPLE_SQ + mv * mv ))
    (( RIPPLE_COUNT < 2 )) && return 0
    local n=$RIPPLE_COUNT mean var sd
    mean=$(( RIPPLE_SUM / n ))
    var=$(( RIPPLE_SQ / n - mean * mean ))
    (( var < 0 )) && var=0
    sd=$(integer_sqrt "$var")
    RIPPLE_STDDEV_MV=$sd
    (( sd > RIPPLE_WORST_MV )) && RIPPLE_WORST_MV=$sd
    # As a fraction of the mean, which is scale free: 100 mV of wobble on 12.6 V
    # and on 5 V are very different problems, but the same number on a 12 V rail
    # and a 19 V rail is the same problem.
    (( mean > 0 )) && RIPPLE_CV_BP=$(( sd * 10000 / mean ))
    return 0
}

# Already whole millivolts: the integer square root cannot do better, and
# pretending to a tenth of a millivolt would be invented precision.
ripple_stddev_mv() {
    printf '%d' "$RIPPLE_STDDEV_MV"
}

# ---------------------------------------------------------------------------
# Charge state: rate, time to full, and a stall.
#
# A charge rate is worth having because it is the other half of the adapter
# question. If the machine draws more than the charger can supply, the pack
# discharges while plugged in; if the charger is adequate but the pack never fills,
# the pack is at the end of its life. Both look like "the battery is unhappy" from
# the outside, and they have opposite fixes.
# ---------------------------------------------------------------------------
CHARGE_SEEN_UWH=""
CHARGE_SEEN_AT=0
CHARGE_RATE_BP=0        # percent of capacity per hour, basis points
CHARGE_RATE_SET=false   # false until two readings exist to compare
MINUTES_TO_FULL=0
CAPACITY_LOST_MWH=0
CAPACITY_COST=""
CAPACITY_COST_MI=0
CHARGE_STALL_SAMPLES=0
CHARGE_STALLED=false
CHARGE_SEED_CROSS=false
TRACK_CHARGE=false

# ---------------------------------------------------------------------------
# Remembering the last charge reading.
#
# A charge rate is a delta between two readings, and --once is one reading, so the
# headline number was permanently null in the mode people use for a quick check. A
# small file holding the previous reading and its timestamp lets a later run measure
# the rate across invocations, which is how somebody watching a pack fill over an
# afternoon actually uses this.
#
# It is opt in, for the same reason history is: a diagnostic does not write into a
# user's home directory unasked. --history implies it, since that consent is already
# given and the file belongs beside the history file.
# ---------------------------------------------------------------------------
charge_state_read() {
    CHARGE_SEEN_UWH=""
    CHARGE_SEEN_AT=0
    CHARGE_SEED_CROSS=false
    local file=${WATTPULSE_CHARGE_STATE:-}
    [[ -n $file && -r $file ]] || return 1
    local line
    read -r line < "$file" 2>/dev/null || return 1
    local -a f=()
    local IFS=$'\t'
    read -r -a f <<< "$line"
    (( ${#f[@]} >= 4 )) || return 1
    [[ ${f[0]} =~ ^[0-9]+$ && ${f[1]} =~ ^[0-9]+$ ]] || return 1
    # Only the same supply. A rate between two different packs is meaningless.
    [[ ${f[3]} == "${PS_SUPPLY_NAME:-}" ]] || return 1
    local age=$(( $(date +%s) - f[0] ))
    (( age < 0 )) && return 1
    (( age > WATTPULSE_CHARGE_RATE_MAX_AGE )) && return 1
    CHARGE_SEEN_UWH=${f[1]}
    CHARGE_SEEN_AT=${f[0]}
    CHARGE_SEED_CROSS=true
    return 0
}

charge_state_write() {
    $TRACK_CHARGE || return 0
    local file=${WATTPULSE_CHARGE_STATE:-}
    [[ -n $file && $file != /dev/null ]] || return 0
    [[ $PS_ENERGY_NOW_UWH =~ ^[0-9]+$ ]] || return 0
    local dir=${file%/*}
    if [[ -n $dir && $dir != "$file" && ! -d $dir ]]; then
        mkdir -p "$dir" 2>/dev/null || return 0
    fi
    # Written through a temporary file and moved into place, because a reader on the
    # next run that catches a half written line would see no previous reading at all.
    printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$PS_ENERGY_NOW_UWH" \
        "${PS_ENERGY_FULL_UWH:-0}" "${PS_SUPPLY_NAME:-}" > "$file.tmp" 2>/dev/null \
        || return 0
    mv -f "$file.tmp" "$file" 2>/dev/null || rm -f "$file.tmp" 2>/dev/null
    return 0
}

charge_update() {
    local now energy_now energy_full design_uwh
    energy_now=$PS_ENERGY_NOW_UWH
    energy_full=$PS_ENERGY_FULL_UWH
    design_uwh=$PS_ENERGY_DESIGN_UWH
    now=$(date +%s)
    [[ -z $energy_now || ! $energy_now =~ ^[0-9]+$ ]] && return 0
    [[ ! $energy_full =~ ^[0-9]+$ || "$energy_full" -le 0 ]] && return 0

    # One reading in this process and nothing remembered means no rate is possible.
    # A remembered reading from a previous run means it is, which is the whole point
    # of the file.
    if [[ -z $CHARGE_SEEN_UWH ]] && $TRACK_CHARGE; then
        charge_state_read || true
    fi

    # Time to full only means something while charging, and only when the pack is
    # not already full, where it would be zero and divide badly.
    if [[ ${PS_STATE,,} == charging || ${PS_STATE,,} == full ]] && (( energy_now < energy_full )); then
        if [[ -n ${PS_POWER_MW:-} ]] && (( PS_POWER_MW > 0 )); then
            # microWh over milliwatts is thousandths of an hour, so minutes are
            # (energy in uWh) * 60 / (power in mW * 1000), which reduces to
            # * 3 / (* 50). Dividing by the power alone was 16.67x too large.
            MINUTES_TO_FULL=$(( (energy_full - energy_now) * 3 / (PS_POWER_MW * 50) ))
        fi
    fi

    if [[ -n $CHARGE_SEEN_UWH ]] && (( now > CHARGE_SEEN_AT )); then
        local d_energy=$(( energy_now - CHARGE_SEEN_UWH ))
        local d_time=$(( now - CHARGE_SEEN_AT ))
        # One second is the shortest interval worth dividing by, and the default
        # interval is exactly that, so a guard stricter than this would mean the
        # rate is never published at the settings people actually run.
        if (( d_time >= 1 )); then
            # Percent per hour, from the pack's own absolute state rather than
            # from the reported percentage, which many drivers only update in
            # whole percent and is too coarse to time anything with.
            CHARGE_RATE_BP=$(( d_energy * 3600 * 100 / d_time / energy_full ))
            # A rate of exactly zero is a measurement, not a missing one, and it is
            # the number the stall is about. Reporting it as null would hide the
            # very thing this was written to show.
            CHARGE_RATE_SET=true

            # A stall: charging, on mains, and the charge state is not moving.
            # Only judged under load, because an idle machine trickles. Never
            # judged across two runs: the gap between them includes whatever the
            # machine was doing in between, so "not moving" there means nothing.
            if $CHARGE_SEED_CROSS; then
                CHARGE_STALL_SAMPLES=0
                CHARGE_STALLED=false
            else
                local loaded=false
                [[ -n $STRESS_PID ]] && loaded=true
                if $loaded && (( d_energy <= 0 )); then
                    CHARGE_STALL_SAMPLES=$(( CHARGE_STALL_SAMPLES + 1 ))
                    if (( CHARGE_STALL_SAMPLES >= WATTPULSE_CHARGE_STALL_SAMPLES )); then
                        CHARGE_STALLED=true
                    fi
                else
                    CHARGE_STALL_SAMPLES=0
                    CHARGE_STALLED=false
                fi
            fi
        fi
    fi
    CHARGE_SEEN_UWH=$energy_now
    CHARGE_SEEN_AT=$now

    # What the wear has cost, in watt hours. A percentage is abstract; losing
    # 14 Wh of an 87 Wh pack is not, and that is the number someone budgets with.
    if [[ $design_uwh =~ ^[0-9]+$ ]] && (( design_uwh > 0 )); then
        local full_uwh=$energy_full
        if (( full_uwh < design_uwh )); then
            # microWh to milliWh, which is the unit a replacement pack is sold in.
            CAPACITY_LOST_MWH=$(( (design_uwh - full_uwh) / 1000 ))
            # Cost is carried in thousandths of a currency unit: lost watt hours
            # times the price per watt hour. Doing it in integers keeps the answer
            # exact, and the default of 350 means 0.35 per watt hour.
            local lost_wh=$(( CAPACITY_LOST_MWH / 1000 ))
            CAPACITY_COST_MI=$(( lost_wh * WATTPULSE_CAPACITY_COST_MILLI_PER_WH ))
            CAPACITY_COST=$(jdec "$CAPACITY_COST_MI" 1000 2)
        fi
    fi
    charge_state_write
    return 0
}

charge_rate_pct_hour() {
    $CHARGE_RATE_SET || { printf 'null'; return; }
    bp_str "$CHARGE_RATE_BP"
}

capacity_lost_wh() {
    (( CAPACITY_LOST_MWH > 0 )) || { printf 'null'; return; }
    jdec "$CAPACITY_LOST_MWH" 1000 1
}

# ---------------------------------------------------------------------------
# What the load test actually applied.
#
# The one minute load average is the wrong instrument for a test that runs for
# thirty seconds: it takes about a minute to respond, so a short test barely moves
# it and the reading looks like a light load when the machine was saturated. So the
# instantaneous runnable count from /proc/stat is read as well, which has no lag,
# and the load average is kept for the thing it is good at, which is showing what
# the machine was already doing before the test started.
# ---------------------------------------------------------------------------
load_running_now() { # runnable processes right now, 0 when unavailable
    local running=""
    [[ -r /proc/stat ]] || return 0
    running=$(awk '/^procs_running/ { print $2; exit }' /proc/stat 2>/dev/null)
    [[ $running =~ ^[0-9]+$ ]] || return 0
    printf '%s' "$running"
}

# load_cpus_decide: how many workers to run, and how many were left alone.
load_cpus_decide() {
    local total=1
    if command -v nproc >/dev/null 2>&1; then
        total=$(nproc 2>/dev/null)
    elif [[ -r /proc/cpuinfo ]]; then
        total=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
    fi
    [[ $total =~ ^[0-9]+$ ]] && (( total > 0 )) || total=1
    LOAD_CPUS_TOTAL=$total

    local want=${WATTPULSE_LOAD_CPUS:-0}
    [[ $want =~ ^[0-9]+$ ]] || want=0
    if (( want == 0 )); then
        # Leave a core free on anything with more than one. The machine is being
        # diagnosed, not retired: it is very likely running the thing the owner is
        # worried about, and a test that occupies every core makes the sag figure
        # a measurement of the test as much as of the supply.
        want=$(( total > 1 ? total - 1 : 1 ))
    fi
    (( want > total )) && want=$total
    (( want < 1 )) && want=1
    LOAD_CPUS_APPLIED=$want
    LOAD_CPUS_RESERVED=$(( total - want ))
    return 0
}

# Contamination: work that was already running when the test started. It is not a
# fault and it does not invalidate the session, but it does mean the sag figure
# carries somebody else's demand on the supply as well, and saying so is the
# difference between a measurement and a guess.
load_contamination_check() {
    LOAD_CONTAMINATED=false
    local before=$LOAD_AVG_BEFORE_TENTHS
    (( before > 0 )) || return 0
    # Judged against what the machine could absorb before the test: a third of the
    # cores is where another workload starts to contend for the same power budget.
    local room=$(( LOAD_CPUS_TOTAL / 3 ))
    (( room < 1 )) && room=1
    if (( before / 10 > room )); then
        LOAD_CONTAMINATED=true
    fi
    return 0
}

record_load() {
    local tenths loaded=false
    tenths=$(load_avg_tenths)
    LOAD_AVG_TENTHS=$tenths
    (( tenths > LOAD_PEAK_TENTHS )) && LOAD_PEAK_TENTHS=$tenths
    [[ -n $STRESS_PID ]] && loaded=true
    $loaded || return 0
    LOAD_SAMPLES=$(( LOAD_SAMPLES + 1 ))
    LOAD_LOADED_TENTHS=$(( LOAD_LOADED_TENTHS + tenths ))
    local running
    running=$(load_running_now)
    if [[ $running =~ ^[0-9]+$ ]] && (( running > LOAD_RUNNING_MAX )); then
        LOAD_RUNNING_MAX=$running
    fi
    # A load test on a hot machine drops back. If the average load under the test
    # fell below half of the peak, the tail of the run was not really under load
    # and the sag figure is optimistic.
    if (( LOAD_PEAK_TENTHS > 0 && LOAD_LOADED_TENTHS / LOAD_SAMPLES * 2 < LOAD_PEAK_TENTHS )); then
        LOAD_SUSTAINED=false
    fi
    return 0
}

load_loaded_avg() { # tenths
    (( LOAD_SAMPLES > 0 )) || { printf '0'; return; }
    printf '%d' "$(( LOAD_LOADED_TENTHS / LOAD_SAMPLES ))"
}

# ---------------------------------------------------------------------------
# Sample accounting. Idle and load samples are kept apart on purpose: a supply
# that only sags while the CPU is busy is a different fault from one that sags
# at rest, and a single min/max pair cannot tell them apart.
# ---------------------------------------------------------------------------
record_sample() {
    local loaded=false
    [[ -n $STRESS_PID ]] && kill -0 "$STRESS_PID" 2>/dev/null && loaded=true
    SAMPLE_COUNT=$(( SAMPLE_COUNT + 1 ))

    if [[ $PS_VOLT_UV =~ ^[0-9]+$ ]] && (( PS_VOLT_UV > 0 )); then
        LAST_VOLT_UV=$PS_VOLT_UV
        if (( MIN_V_UV == 0 || PS_VOLT_UV < MIN_V_UV )); then MIN_V_UV=$PS_VOLT_UV; fi
        if (( PS_VOLT_UV > MAX_V_UV )); then MAX_V_UV=$PS_VOLT_UV; fi
        if $loaded; then
            SAMPLE_COUNT_LOAD=$(( SAMPLE_COUNT_LOAD + 1 ))
            if (( LOAD_MIN_V_UV == 0 || PS_VOLT_UV < LOAD_MIN_V_UV )); then LOAD_MIN_V_UV=$PS_VOLT_UV; fi
            if (( PS_VOLT_UV > LOAD_MAX_V_UV )); then LOAD_MAX_V_UV=$PS_VOLT_UV; fi
        else
            SAMPLE_COUNT_IDLE=$(( SAMPLE_COUNT_IDLE + 1 ))
            if (( IDLE_MIN_V_UV == 0 || PS_VOLT_UV < IDLE_MIN_V_UV )); then IDLE_MIN_V_UV=$PS_VOLT_UV; fi
            if (( PS_VOLT_UV > IDLE_MAX_V_UV )); then IDLE_MAX_V_UV=$PS_VOLT_UV; fi
        fi
        check_floor
    fi

    if [[ $PS_PERC =~ ^[0-9]+$ ]]; then
        HAVE_PCT=true
        LAST_PERC=$PS_PERC
        if (( MIN_PERC == 0 || PS_PERC < MIN_PERC )); then MIN_PERC=$PS_PERC; fi
        if (( PS_PERC > MAX_PERC )); then MAX_PERC=$PS_PERC; fi
    fi
    [[ $PS_CURRENT_UA =~ ^[0-9]+$ ]] && LAST_CURRENT_UA=$PS_CURRENT_UA
    ripple_update "$PS_VOLT_UV"
    record_load
    charge_update
    # The verdict is derived state, refreshed here so that anything reading it
    # afterwards (the history row, the sinks, the dashboard) sees this sample's
    # answer rather than the previous one's.
    compute_verdict
    return 0
}

ratio_pct() { # "0.90" -> 90, so a fractional ratio stays integer-safe in $(( ))
    split_decimal "$1"
    printf '%d' $(( D_WHOLE * 100 + D_FRAC / 10000 ))
}

# A percentage setting such as WATTPULSE_HEALTH_WARN_PCT is not a fraction, so
# it needs its own conversion into the basis points the values are held in.
pct_bp() { # "80" -> 8000, "79.5" -> 7950
    split_decimal "$1"
    printf '%d' $(( D_WHOLE * 100 + D_FRAC / 10000 ))
}

floor_volt() { # effective critical floor in microvolts
    local floor=${VOLT_FLOOR_UV:-0}
    if (( floor <= 0 && NOMINAL_V_UV > 0 )); then
        floor=$(( NOMINAL_V_UV * $(ratio_pct "$WATTPULSE_FLOOR_RATIO") / 100 ))
    fi
    printf '%d' "$floor"
}

# ---------------------------------------------------------------------------
# Floor state with hysteresis.
#
# A rail that dips below its limit for one sample and comes straight back is a
# measurement artefact far more often than a fault. Requiring N consecutive
# samples on the far side of the threshold before the state changes means a
# flapping cable cannot raise and clear an alert every few seconds, at the cost
# of N samples of delay on a real fault.
# ---------------------------------------------------------------------------
FLOOR_LOW_RUN=0
FLOOR_HIGH_RUN=0

check_floor() {
    local floor need=$WATTPULSE_FLOOR_HYSTERESIS
    floor=$(floor_volt)
    (( floor > 0 )) || return 0
    (( need < 1 )) && need=1

    if (( PS_VOLT_UV < floor )); then
        FLOOR_HIGH_RUN=0
        FLOOR_LOW_RUN=$(( FLOOR_LOW_RUN + 1 ))
        # The first sample of a session always counts. Hysteresis exists to
        # suppress flapping between states, not to hide the opening reading from
        # a one shot check, which would otherwise call a machine below its limit
        # healthy on every single run.
        if (( SAMPLE_COUNT <= 1 )); then need=1; fi
        if ! $FLOOR_BREACH && (( FLOOR_LOW_RUN >= need )); then
            FLOOR_BREACH=true
            FLOOR_BREACH_SINCE=$(now_iso)
            emit_threshold "under-voltage"
        fi
    elif $FLOOR_BREACH; then
        FLOOR_LOW_RUN=0
        FLOOR_HIGH_RUN=$(( FLOOR_HIGH_RUN + 1 ))
        if (( FLOOR_HIGH_RUN >= need )); then
            FLOOR_BREACH=false
            emit_recovered
        fi
    else
        FLOOR_LOW_RUN=0
        FLOOR_HIGH_RUN=0
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Adapter adequacy, the most useful laptop finding there is.
#
# A machine that is on mains, under load, and still discharging its battery is
# telling you the adapter cannot supply what the machine is asking for. The
# battery bridges the gap, which shows up as sag and as heat, and it is why a
# 45W charger on a 65W machine is never obvious until you measure it.
# ---------------------------------------------------------------------------
adapter_state() { # sets ADAPTER_ADEQUATE to ok, undersized or unknown
    local rated draw
    ADAPTER_ADEQUATE="unknown"
    rated=$(wp_ctx_get sysfs_adapter_w)
    [[ -n $rated ]] || return 0
    ADAPTER_RATED_W=$rated
    draw=${PS_POWER_MW:-0}
    (( draw <= 0 )) && return 0
    # draw is milliwatts and the rating is watts, so the rating is raised to
    # milliwatts before the comparison. Comparing the two raw numbers declared
    # every adapter undersized once the machine drew more than about a watt.
    local rated_mw=$(( rated * 1000 ))
    # Ten percent of headroom before the adapter counts as undersized: a brick
    # rated exactly at peak draw is correctly sized and reports nothing.
    if (( draw * 100 > rated_mw * 110 )); then
        ADAPTER_ADEQUATE="undersized"
    else
        ADAPTER_ADEQUATE="ok"
    fi
    return 0
}

ADAPTER_ADEQUATE="unknown"
ADAPTER_RATED_W=""

# A battery discharging while mains is present. Only meaningful under load: at
# idle every laptop tops its battery up slowly, which is normal.
discharging_on_ac() {
    local state=${PS_STATE,,}
    [[ $PS_ONLINE == 1 ]] || return 1
    [[ $state == discharging ]] || return 1
    [[ -n $STRESS_PID ]] && return 0
    return 1
}

sag_total_pct() {
    if (( MAX_V_UV <= 0 )); then printf '0.00'; return; fi
    bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")"
}

# Loaded sag is a measurement or nothing. Without a sample taken under load
# there is no idle-to-loaded drop to report, and the overall drop is a different
# quantity: on a discharging pack it grows as the charge falls, and calling that
# a loaded sag both mislabels it and fires an under-load threshold on it. The
# callers print n/a or null; the verdict does not judge sag at all.
sag_loaded_pct() {
    (( SAMPLE_COUNT_LOAD > 0 && IDLE_MAX_V_UV > 0 && LOAD_MIN_V_UV > 0 )) || return 0
    bp_str "$(sag_bp "$IDLE_MAX_V_UV" "$LOAD_MIN_V_UV")"
}

sag_idle_pct() {
    (( IDLE_MAX_V_UV > 0 && IDLE_MIN_V_UV > 0 )) || return 0
    bp_str "$(sag_bp "$IDLE_MAX_V_UV" "$IDLE_MIN_V_UV")"
}

vformat() { # microvolts -> 12.34V
    local uv=${1:-0}
    (( uv > 0 )) || { printf 'n/a'; return; }
    printf '%d.%02dV' $((uv / 1000000)) $(( (uv % 1000000) / 10000 ))
}

pformat() { printf '%s%%' "${1:-n/a}"; }
charge_pct_str() { $HAVE_PCT && pformat "$LAST_PERC" || printf 'n/a'; }

VERDICT="UNKNOWN"
VERDICT_EXIT=$EXIT_OK
VERDICT_REASON=""
VERDICT_CAUSE=""

compute_verdict() {
    local sag_loaded sag_total health
    if (( SAMPLE_COUNT == 0 )); then
        VERDICT="UNKNOWN"
        VERDICT_EXIT=$EXIT_USAGE
        VERDICT_REASON=""
        VERDICT_CAUSE=""
        return 0
    fi
    sag_loaded=$(sag_loaded_pct)
    sag_total=$(sag_total_pct)
    health=${PS_HEALTH_PCT:-}
    adapter_state
    # The most severe first, so the reason a session is called a fault is the most
    # urgent thing that is actually wrong.
    if [[ $(wp_ctx_get nut_ups_on_battery) == 1 ]]; then
        VERDICT="BROWNOUT"
        VERDICT_CAUSE="mains_unstable"
        VERDICT_EXIT=$EXIT_FAULT
        VERDICT_REASON="the UPS is on battery: the mains input is not holding"
    elif [[ $(wp_ctx_get vcgencmd_under_voltage_now) == 1 ]]; then
        # No rail to compare against, so the firmware flag is the only evidence
        # there is, and it is the same signal the Pi's own warning uses.
        VERDICT="BROWNOUT"
        VERDICT_CAUSE="undervoltage_flag"
        VERDICT_EXIT=$EXIT_FAULT
        VERDICT_REASON="the firmware reports under-voltage right now"
    elif $FLOOR_BREACH; then
        VERDICT="BROWNOUT"
        VERDICT_CAUSE="floor"
        VERDICT_EXIT=$EXIT_FAULT
        VERDICT_REASON="voltage fell below the critical floor of $(vformat "$(floor_volt)")"
    elif [[ -n $health ]] && (( health < $(pct_bp "$WATTPULSE_HEALTH_WARN_PCT") )); then
        VERDICT="BROWNOUT"
        VERDICT_CAUSE="capacity"
        VERDICT_EXIT=$EXIT_FAULT
        VERDICT_REASON="battery capacity degraded to $(bp_str "$health")% of design"
    elif [[ $ADAPTER_ADEQUATE == undersized ]]; then
        VERDICT="BROWNOUT"
        VERDICT_CAUSE="adapter_undersized"
        VERDICT_EXIT=$EXIT_FAULT
        VERDICT_REASON="drawing $(jdec "${PS_POWER_MW:-0}" 1000 0)W from an adapter rated ${ADAPTER_RATED_W}W"
    elif discharging_on_ac; then
        VERDICT="BROWNOUT"
        VERDICT_CAUSE="adapter_undersized"
        VERDICT_EXIT=$EXIT_FAULT
        VERDICT_REASON="on mains and under load, yet still discharging: the adapter is undersized"
    elif $CHARGE_STALLED; then
        VERDICT="BROWNOUT"
        VERDICT_CAUSE="charge_stalled"
        VERDICT_EXIT=$EXIT_FAULT
        VERDICT_REASON="on mains and charging, but the charge state has not moved under load"
    elif (( PD_CHANGES >= WATTPULSE_PD_FLAP_MAX )) && (( SAMPLE_COUNT >= 4 )); then
        # Repeated renegotiation with the rail otherwise holding: the dock, the
        # cable or the charger end is not making contact properly.
        VERDICT="INTERMITTENT"
        VERDICT_CAUSE="pd_flapping"
        VERDICT_EXIT=$EXIT_INTERMITTENT
        VERDICT_REASON="the USB-C supply renegotiated $PD_CHANGES times with the rail otherwise steady"
    elif (( RIPPLE_CV_BP > $(pct_bp "$WATTPULSE_RIPPLE_WARN_PCT") && SAMPLE_COUNT >= WATTPULSE_RIPPLE_MIN_SAMPLES )); then
        VERDICT="BROWNOUT"
        VERDICT_CAUSE="ripple"
        VERDICT_EXIT=$EXIT_FAULT
        VERDICT_REASON="rail noise is $(bp_str "$RIPPLE_CV_BP") basis points of the mean voltage"
    elif [[ -n $sag_loaded ]] && bp_ge "$sag_loaded" "$WATTPULSE_SAG_WARN_PCT"; then
        VERDICT="BROWNOUT"
        VERDICT_CAUSE="sag"
        VERDICT_EXIT=$EXIT_FAULT
        VERDICT_REASON="load sag of ${sag_loaded}% reaches the ${WATTPULSE_SAG_WARN_PCT}% brownout threshold"
    elif (( ${EVENT_KINDS[connection]:-0} + ${EVENT_KINDS[undervoltage]:-0} > 0 )); then
        VERDICT="INTERMITTENT"
        VERDICT_CAUSE="connection"
        VERDICT_EXIT=$EXIT_INTERMITTENT
        VERDICT_REASON="power state changed without a voltage drop: connector, cable or handshake fault"
    elif (( SAMPLE_COUNT > 0 )); then
        VERDICT="HEALTHY"
        VERDICT_CAUSE=""
        VERDICT_EXIT=$EXIT_OK
        VERDICT_REASON="voltage held within ${sag_total}% across $SAMPLE_COUNT samples"
    fi
    watch_verdict_cause
    return 0
}

# ---------------------------------------------------------------------------
# Alerting on a verdict cause.
#
# A verdict that changes and then sends nothing is a verdict nobody acts on. The
# floor and under-voltage rules have always emitted their own threshold_breach,
# but every other cause only ever moved the verdict and the exit code: a rail
# sagging under load, a charger that cannot keep up, a worn pack that will not
# take a charge, a dock that keeps renegotiating. Those were visible in a
# dashboard and silent everywhere else.
#
# So the causes are watched here, once, and each one alerts on the way up and
# recovers on the way down. Two are deliberately absent. Capacity is chronic
# rather than urgent: a pack at 70% of design is a purchase decision, not a page,
# and alerting on it every session trains people to ignore the alerts. The floor
# and under-voltage causes are excluded because check_floor already emits those
# with the hysteresis it needs, and a second path would double them.
# ---------------------------------------------------------------------------
ALERTED_CAUSE=""

cause_alerts() { # cause_alerts <cause> : does this cause page somebody
    case "$1" in
        sag|adapter_undersized|ripple|charge_stalled|pd_flapping|mains_unstable) return 0 ;;
        *) return 1 ;;
    esac
}

watch_verdict_cause() {
    local cause=$VERDICT_CAUSE
    cause_alerts "$cause" || { [[ -n $ALERTED_CAUSE ]] && { emit_recovered "$ALERTED_CAUSE"; ALERTED_CAUSE=""; }; return 0; }
    # Already alerting for this one. Returning here rather than re-emitting is what
    # the cooldown is for; this check just avoids rebuilding the payload for it.
    [[ $ALERTED_CAUSE == "$cause" ]] && return 0
    [[ -n $ALERTED_CAUSE ]] && emit_recovered "$ALERTED_CAUSE"
    ALERTED_CAUSE=$cause
    emit_threshold "$cause"
    return 0
}

