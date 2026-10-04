#!/usr/bin/env bash
# WattPulse: Fixed-point maths, JSON helpers, the sensor layer and sample accounting.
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

bp_str() { printf -- '%d.%02d' "$(($1 / 100))" "$(($1 % 100))"; }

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
# ---------------------------------------------------------------------------
# Sensor layer. sysfs is authoritative and cheap (one read() per attribute);
# upower is the fallback for drivers that do not expose sysfs, notably the
# Apple SMC backend used on T2 Macs running Linux.
# ---------------------------------------------------------------------------
ps_cache_uevents() {
    local dir name line key val
    for dir in "$WATTPULSE_SYSFS_ROOT"/*; do
        [[ -d $dir ]] || continue
        name=${dir##*/}
        [[ -r $dir/uevent ]] || continue
        while IFS= read -r line; do
            [[ $line == *=* ]] || continue
            key=${line%%=*}
            val=${line#*=}
            [[ -n ${PS_UEVENT["$name|$key"]+set} ]] || PS_UEVENT["$name|$key"]=$val
        done < "$dir/uevent"
    done
}

ps_get() { # supply attribute -> PS_VAL (raw driver units)
    local file="$WATTPULSE_SYSFS_ROOT/$1/$2"
    PS_VAL=""
    if [[ -r $file ]]; then
        read -r PS_VAL < "$file" || PS_VAL=""
        [[ -n $PS_VAL ]] && return 0
    fi
    PS_VAL=${PS_UEVENT["$1|POWER_SUPPLY_${2^^}"]-}
    [[ -n $PS_VAL ]]
}

ps_has() {
    local file="$WATTPULSE_SYSFS_ROOT/$1/$2"
    [[ -r $file ]] || [[ -n ${PS_UEVENT["$1|POWER_SUPPLY_$2"]+set} ]]
}

list_supplies() {
    local dir
    for dir in "$WATTPULSE_SYSFS_ROOT"/*; do
        [[ -d $dir ]] && printf '%s\n' "${dir##*/}"
    done
}

select_supply() {
    local name type ac_present=0
    local fallback=""
    SUPPLY_SUMMARY=""
    while IFS= read -r name; do
        [[ -n $name ]] || continue
        if ps_get "$name" type; then
            type=$PS_VAL
        else
            type="unknown"
        fi
        case "$type" in
            Battery)
                if [[ -z $BAT_SUPPLY ]]; then BAT_SUPPLY=$name; fi
                SUPPLY_SUMMARY+="  $name: $type"$'\n'
                ;;
            USB|Mono|Wall|USB_C|USB_PD|Unknown)
                [[ -r "$WATTPULSE_SYSFS_ROOT/$name/online" ]] && ac_present=1
                ;;
        esac
        SUPPLY_SUMMARY+="  $name: $type"$'\n'
        # Mains-only machines (a Pi on USB-C, a desktop, a laptop with the battery
        # removed) still publish a measurable rail, so keep one as a fallback
        # instead of reporting no power supply at all.
        if [[ $type != Battery && -z $fallback ]] && ps_has "$name" voltage_now; then
            fallback=$name
        fi
    done < <(list_supplies)
    AC_PRESENT=$ac_present
    if [[ -z $BAT_SUPPLY ]]; then
        BAT_SUPPLY=$fallback
        [[ -n $fallback ]] && SUPPLY_KIND="mains"
    fi
    [[ -n $BAT_SUPPLY ]] || return 1
    if [[ $SUPPLY_KIND == mains ]]; then
        ps_get "$BAT_SUPPLY" type && SUPPLY_KIND=${PS_VAL,,}
    fi
    return 0
}

# Determine the nominal (full) voltage and the critical floor in microvolts.
resolve_nominal() {
    local v
    NOMINAL_SOURCE=""
    if [[ -n $WATTPULSE_NOMINAL_V ]]; then
        NOMINAL_V_UV=$(uv_from_volts "$WATTPULSE_NOMINAL_V") || return 1
        NOMINAL_SOURCE="config"
        return 0
    fi
    if [[ -n $BAT_SUPPLY ]]; then
        for v in voltage_max_design voltage_max voltage_min_design; do
            if ps_get "$BAT_SUPPLY" "$v" && [[ $PS_VAL =~ ^[0-9]+$ ]] && (( PS_VAL > 0 )); then
                NOMINAL_V_UV=$PS_VAL
                NOMINAL_SOURCE="sysfs:$v"
                return 0
            fi
        done
    fi
    # Non-battery supplies (USB-C PD on a Pi, laptop bricks) publish a 5V
    # ceiling that is the real nominal rail.
    local name
    while IFS= read -r name; do
        [[ -n $name && $name != "$BAT_SUPPLY" ]] || continue
        for v in voltage_max voltage_now; do
            if ps_get "$name" "$v" && [[ $PS_VAL =~ ^[0-9]+$ ]] && (( PS_VAL > 1000000 )); then
                NOMINAL_V_UV=$PS_VAL
                NOMINAL_SOURCE="sysfs:$name/$v"
                return 0
            fi
        done
    done < <(list_supplies)
    return 1
}

uv_from_volts() {
    local v=${1%%[!0-9.]*}
    [[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
    split_decimal "$v"
    printf '%d' $(( D_WHOLE * 1000000 + D_FRAC ))
}

# ---------------------------------------------------------------------------
# Per-sample power read. Sets PS_STATE, PS_VOLT_UV, PS_PERC, PS_CURRENT_UA,
# PS_POWER_MW, PS_HEALTH_PCT, PS_CYCLES, PS_ONLINE.
# ---------------------------------------------------------------------------
read_power_sysfs() {
    local full design
    PS_STATE=""; PS_VOLT_UV=""; PS_PERC=""; PS_CURRENT_UA=""
    PS_POWER_MW=""; PS_HEALTH_PCT=""; PS_CYCLES=""; PS_ONLINE=""
    VOLT_FLOOR_UV=0

    ps_get "$BAT_SUPPLY" voltage_now && [[ $PS_VAL =~ ^[0-9]+$ ]] && PS_VOLT_UV=$PS_VAL
    ps_get "$BAT_SUPPLY" capacity && [[ $PS_VAL =~ ^[0-9]+$ ]] && PS_PERC=$PS_VAL
    ps_get "$BAT_SUPPLY" status && PS_STATE=${PS_VAL//_/ }
    ps_get "$BAT_SUPPLY" current_now && [[ $PS_VAL =~ ^[0-9]+$ ]] && PS_CURRENT_UA=$PS_VAL
    ps_get "$BAT_SUPPLY" cycle_count && [[ $PS_VAL =~ ^[0-9]+$ ]] && PS_CYCLES=$PS_VAL
    ps_get "$BAT_SUPPLY" voltage_min && [[ $PS_VAL =~ ^[0-9]+$ ]] && VOLT_FLOOR_UV=$PS_VAL
    # Power can be published directly instead of as voltage times current.
    if [[ -z $PS_CURRENT_UA ]]; then
        ps_get "$BAT_SUPPLY" power_now && [[ $PS_VAL =~ ^[0-9]+$ ]] && PS_POWER_MW=$PS_VAL
    fi

    # State of health: measured full charge against the factory design value.
    # This is the single most useful number for a suspect power supply.
    full=""; design=""
    ps_get "$BAT_SUPPLY" energy_full && full=$PS_VAL
    ps_get "$BAT_SUPPLY" energy_full_design && design=$PS_VAL
    if [[ ! $full =~ ^[0-9]+$ || ! $design =~ ^[0-9]+$ || "$design" -le 0 ]]; then
        full=""; design=""
        ps_get "$BAT_SUPPLY" charge_full && full=$PS_VAL
        ps_get "$BAT_SUPPLY" charge_full_design && design=$PS_VAL
    fi
    if [[ $full =~ ^[0-9]+$ && $design =~ ^[0-9]+$ ]] && (( design > 0 )); then
        PS_HEALTH_PCT=$(( full * 10000 / design ))
    fi

    # Instantaneous power, when the driver exposes both rails.
    if [[ $PS_VOLT_UV =~ ^[0-9]+$ && $PS_CURRENT_UA =~ ^[0-9]+$ ]]; then
        # microvolt * microamp is 1e-12 W, so milliwatts divide by 1e9.
        PS_POWER_MW=$(( PS_VOLT_UV * PS_CURRENT_UA / 1000000000 ))
    fi

    # Mains presence: any non-battery supply that reports online=1.
    local name
    while IFS= read -r name; do
        [[ -n $name && $name != "$BAT_SUPPLY" ]] || continue
        if ps_get "$name" online; then
            PS_ONLINE=$PS_VAL
        elif [[ -r "$WATTPULSE_SYSFS_ROOT/$name/online" ]]; then
            continue
        elif [[ -n ${PS_UEVENT["$name|POWER_SUPPLY_ONLINE"]+set} ]]; then
            PS_ONLINE=${PS_UEVENT["$name|POWER_SUPPLY_ONLINE"]}
        fi
        [[ -n $PS_ONLINE ]] && break
    done < <(list_supplies)
    return 0
}

# upower fallback: one call per sample, parsed with anchored sed so that
# state-history, voltage_now and warning-level cannot be mistaken for the
# fields we want (the previous version matched bare substrings and did).
UPOWER_BAT=""
read_power_upower() {
    PS_STATE=""; PS_VOLT_UV=""; PS_PERC=""; PS_CURRENT_UA=""
    PS_POWER_MW=""; PS_HEALTH_PCT=""; PS_CYCLES=""; PS_ONLINE=""
    VOLT_FLOOR_UV=0
    local data line
    data=$(upower -i "$UPOWER_BAT" 2>/dev/null) || return 1
    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*state:[[:space:]]*//p' | head -n 1)
    PS_STATE=${line,,}
    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*voltage:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -n 1)
    if [[ -n $line ]]; then
        PS_VOLT_UV=$(uv_from_volts "$line")
    fi
    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*percentage:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -n 1)
    if [[ -n $line ]]; then
        PS_PERC=${line%%.*}
    fi
    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*energy-rate:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -n 1)
    if [[ -n $line ]]; then
        PS_POWER_MW=$(jnum_mw "$line")
    fi
    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*voltage-design:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -n 1)
    [[ -n $line ]] && NOMINAL_V_UV=$(uv_from_volts "$line")
    return 0
}

jnum_mw() { # watts with decimals -> milliwatts
    local v=${1%%[!0-9.]*}
    split_decimal "$v"
    printf '%d' $(( D_WHOLE * 1000 + D_FRAC / 1000 ))
}

read_power() {
    if [[ -n $BAT_SUPPLY ]]; then
        read_power_sysfs
    elif [[ -n $UPOWER_BAT ]]; then
        read_power_upower || return 1
    else
        return 1
    fi
    return 0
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

check_floor() {
    local floor
    floor=$(floor_volt)
    (( floor > 0 )) || return 0
    if (( PS_VOLT_UV < floor )); then
        if ! $FLOOR_BREACH; then
            FLOOR_BREACH=true
            FLOOR_BREACH_SINCE=$(now_iso)
            emit_threshold "under-voltage"
        fi
    elif $FLOOR_BREACH; then
        FLOOR_BREACH=false
        emit_recovered
    fi
    return 0
}

sag_total_pct() {
    if (( MAX_V_UV <= 0 )); then printf '0.00'; return; fi
    bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")"
}

sag_loaded_pct() {
    # Falls back to the overall drop until a load sample exists.
    if (( LOAD_MIN_V_UV <= 0 || IDLE_MAX_V_UV <= 0 )); then
        sag_total_pct
        return
    fi
    bp_str "$(sag_bp "$IDLE_MAX_V_UV" "$LOAD_MIN_V_UV")"
}

sag_idle_pct() {
    if (( IDLE_MAX_V_UV <= 0 || IDLE_MIN_V_UV <= 0 )); then printf '0.00'; return; fi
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

    if $FLOOR_BREACH; then
        VERDICT="BROWNOUT"
        VERDICT_CAUSE="floor"
        VERDICT_EXIT=$EXIT_FAULT
        VERDICT_REASON="voltage fell below the critical floor of $(vformat "$(floor_volt)")"
    elif [[ -n $health ]] && (( health < $(pct_bp "$WATTPULSE_HEALTH_WARN_PCT") )); then
        VERDICT="BROWNOUT"
        VERDICT_CAUSE="capacity"
        VERDICT_EXIT=$EXIT_FAULT
        VERDICT_REASON="battery capacity degraded to $(bp_str "$health")% of design"
    elif bp_ge "$sag_loaded" "$WATTPULSE_SAG_WARN_PCT"; then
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
    return 0
}
