#!/bin/bash

# NAME: WattPulse
# VERSION: 4.0.0
# DESCRIPTION: Universal power diagnostic with load-isolated voltage sag analysis,
#              fault verdict engine, and plugin sinks for external dashboards.

set -uo pipefail

readonly WATTPULSE_VERSION="4.0.0"
readonly WATTPULSE_PROGNAME="WattPulse"

# Snapshot of the environment exactly as the caller provided it, taken before a
# single default is applied. Without it there is no way to tell a variable the
# caller exported from one this script defaulted, so load_config could not let
# the environment win over a config file.
declare -A WATTPULSE_ENV=()
_wp_name=""
for _wp_name in ${!WATTPULSE_@}; do
    case $_wp_name in
        WATTPULSE_ENV|WATTPULSE_VERSION|WATTPULSE_PROGNAME) continue ;;
    esac
    WATTPULSE_ENV[$_wp_name]=${!_wp_name-}
done
unset _wp_name

# ---------------------------------------------------------------------------
# Defaults. Every one of these can be overridden by the environment or by a
# config file; see wattpulse.conf.example and docs/CONFIGURATION.md.
# ---------------------------------------------------------------------------
WATTPULSE_INTERVAL="${WATTPULSE_INTERVAL:-2}"
WATTPULSE_SYSFS_ROOT="${WATTPULSE_SYSFS_ROOT:-/sys/class/power_supply}"
WATTPULSE_SAG_WARN_PCT="${WATTPULSE_SAG_WARN_PCT:-15.0}"
WATTPULSE_SAG_INFO_PCT="${WATTPULSE_SAG_INFO_PCT:-5.0}"
WATTPULSE_FLOOR_RATIO="${WATTPULSE_FLOOR_RATIO:-0.90}"
WATTPULSE_NOMINAL_V="${WATTPULSE_NOMINAL_V:-}"
WATTPULSE_HEALTH_WARN_PCT="${WATTPULSE_HEALTH_WARN_PCT:-80}"
WATTPULSE_PLUGINS="${WATTPULSE_PLUGINS:-}"
WATTPULSE_PLUGIN_DIR="${WATTPULSE_PLUGIN_DIR:-}"
WATTPULSE_PLUGIN_TIMEOUT="${WATTPULSE_PLUGIN_TIMEOUT:-5}"
WATTPULSE_JOURNAL_FILTER="${WATTPULSE_JOURNAL_FILTER:-battery|acpi|power|under-voltage|voltage|backlight|thermal|throttl|over-current|overheat}"
WATTPULSE_EVENT_LOG="${WATTPULSE_EVENT_LOG:-/tmp/wattpulse_events.log}"
WATTPULSE_PLUGIN_LOG="${WATTPULSE_PLUGIN_LOG:-/tmp/wattpulse_plugins.log}"
WATTPULSE_TAIL_LINES="${WATTPULSE_TAIL_LINES:-8}"

# Exit codes, documented in README.md.
readonly EXIT_OK=0
readonly EXIT_FAULT=1
readonly EXIT_INTERMITTENT=2
readonly EXIT_USAGE=3

# ---------------------------------------------------------------------------
# Runtime state set from the command line.
# ---------------------------------------------------------------------------
RUN_STRESS=false
STRESS_SECS=30
SAVE_LOG=false
LOG_FILE=""
REPORT_FILE=""
JSONL_TARGET=""
PLUGIN_LIST=""
PLUGINS_DISABLED=false
SUSPEND_IDLE_DIM=true
WATCH_JOURNAL=true
SHOW_DASHBOARD=true
USE_COLOR=true
RUN_ONCE=false
DOCTOR=false
SELFTEST=false
LIST_PLUGINS=false
RUN_DURATION=0
START_TIME=0
CONFIG_FILE=""
CONFIG_LOADED=""

SELF_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

FINISHED=false
INFO_MODE=false
TERMINATE_CODE=0
STRESS_PID=""
STRESS_DEADLINE=0
STRESS_FINISHED=false
PLUGIN_ERRORS=0
PLUGIN_SKIPPED=0
FAULT_EMITTED=false
PREV_ROWS=0
WATCH_PID=""
FIFO_PATH=""
FIFO_FD=""

ORIG_MATE_DIM=""
MATE_DIM_SUSPENDED=false
XSET_SUSPENDED=false
ORIG_XSET_TIMEOUT=""
ORIG_XSET_CYCLE=""

BAT_SUPPLY=""
SUPPLY_SUMMARY=""
NOMINAL_SOURCE=""

HAVE_PCT=false
SUPPLY_KIND="battery"
MIN_V_UV=0
MAX_V_UV=0
IDLE_MAX_V_UV=0
IDLE_MIN_V_UV=0
LOAD_MAX_V_UV=0
LOAD_MIN_V_UV=0
MIN_PERC=0
MAX_PERC=0
LAST_VOLT_UV=0
LAST_PERC=0
LAST_CURRENT_UA=0
PS_VOLT_UV=0
PS_PERC=""
PS_STATE=""
PS_CURRENT_UA=""
PS_POWER_MW=""
PS_HEALTH_PCT=""
PS_CYCLES=""
PS_ONLINE=""
NOMINAL_V_UV=0
VOLT_FLOOR_UV=0
FLOOR_BREACH=false
FLOOR_BREACH_SINCE=""
UPOWER_BAT=""
AC_PRESENT=0
FLOOR_LABEL=""
EVENT_TOTAL=0
SAMPLE_COUNT=0
SAMPLE_COUNT_IDLE=0
SAMPLE_COUNT_LOAD=0

PS_VAL=""

declare -A PS_UEVENT=()
declare -A EVENT_KINDS=()
declare -a EVENT_TAIL=()
declare -a ACTIVE_PLUGINS=()
declare -a PLUGIN_SCRIPTS=()
declare -a PLUGIN_EVENTS=()
declare -a PLUGIN_STATUS=()

# ---------------------------------------------------------------------------
# Output helpers. Colour is opt-out (--no-color, NO_COLOR) and never used when
# stdout is not a terminal, so logs and CI output stay clean.
# ---------------------------------------------------------------------------
init_colors() {
    if [[ -t 1 && $USE_COLOR == true && -z ${NO_COLOR:-} ]]; then
        C_RESET=$'\033[0m'; C_DIM=$'\033[2m'
        C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_CYAN=$'\033[36m'
    else
        C_RESET=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_CYAN=""
    fi
}

C_RESET=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_CYAN=""
init_colors

ABORTED=false

# ---------------------------------------------------------------------------
# Banner. Printed by --help and --doctor, and as a compact header on the
# dashboard. Plain ASCII so it survives any terminal, log or CI console.
# ---------------------------------------------------------------------------
banner() {
    printf '%s%s%s\n' "$C_CYAN" '__        __    _   _   ____        _          ' "$C_RESET"
    printf '%s%s%s\n' "$C_CYAN" '\ \      / /_ _| |_| |_|  _ \ _   _| |___  ___ ' "$C_RESET"
    printf '%s%s%s\n' "$C_CYAN" ' \ \ /\ / / _` | __| __| |_) | | | | / __|/ _ \' "$C_RESET"
    printf '%s%s%s\n' "$C_CYAN" '  \ V  V / (_| | |_| |_|  __/| |_| | \__ \  __/' "$C_RESET"
    printf '%s%s%s\n' "$C_CYAN" '   \_/\_/ \__,_|\__|\__|_|    \__,_|_|___/\___|' "$C_RESET"
    printf '%s%s%s\n' "$C_YELLOW" '_____/\______/\/\_____/\_______/\/\/\___________/\_____' "$C_RESET"
    printf '%s  trust your budget power supply   v%s%s\n' "$C_DIM" "$WATTPULSE_VERSION" "$C_RESET"
}

banner_compact() {
    printf '%s%s%s %s%s%s' "$C_YELLOW" '_/\/\_/\_' "$C_RESET" "$C_CYAN" "WattPulse v$WATTPULSE_VERSION" "$C_RESET"
}

msg()  { printf '%s\n' "${C_CYAN}==>${C_RESET} $*"; }
warn() { printf '%s\n' "${C_YELLOW}[warn]${C_RESET} $*" >&2; }
err()  { printf '%s\n' "${C_RED}[error]${C_RESET} $*" >&2; }
die()  { ABORTED=true; err "$*"; exit "$EXIT_USAGE"; }

usage_error() {
    ABORTED=true
    err "$*"
    printf 'Try %s --help.\n' "${0##*/}" >&2
    exit "$EXIT_USAGE"
}

have() { command -v "$1" &>/dev/null; }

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
# ---------------------------------------------------------------------------
# Payload assembly. Keys are flat scalars so sinks can read them with sed.
# ---------------------------------------------------------------------------
declare -a KV=()
kv() { KV+=("\"$1\":$2"); }
kvs() { KV+=("\"$1\":\"$(json_escape "$2")\""); }
kvb() { KV+=("\"$1\":$2"); }



bp_or_null() {
    [[ ${1:-} =~ ^-?[0-9]+$ ]] || { printf 'null'; return; }
    bp_str "$1"
}

PAYLOAD_FILE=""
build_payload() {
    local event=$1 started=${2:-$START_TIME} now elapsed
    compute_verdict
    KV=()
    now=$(date +%s)
    elapsed=$(( now - started ))

    kv schema "\"wattpulse/4\""
    kvs event "$event"
    kvs ts "$(now_iso)"
    kv epoch "$now"
    kvs host "$(hostname_s)"
    kvs version "$WATTPULSE_VERSION"
    kvs verdict "$VERDICT"
    kv verdict_exit "$VERDICT_EXIT"
    kvs verdict_reason "$VERDICT_REASON"
    kvs verdict_cause "$VERDICT_CAUSE"
    kv duration_s "$elapsed"

    kvs supply "${BAT_SUPPLY:-${UPOWER_BAT:-}}"
    kvs source "$( [[ -n $BAT_SUPPLY ]] && printf 'sysfs' || printf 'upower' )"
    kvs state "$PS_STATE"
    kvb on_ac "$( [[ ${PS_ONLINE:-0} == 1 ]] && printf 'true' || printf 'false' )"

    kv voltage_v      "$(jdec "$LAST_VOLT_UV" 1000000 3)"
    kv voltage_min_v  "$(jdec "$MIN_V_UV" 1000000 3)"
    kv voltage_max_v  "$(jdec "$MAX_V_UV" 1000000 3)"
    kv voltage_nominal_v "$(jdec "${NOMINAL_V_UV:-0}" 1000000 3)"
    kv voltage_floor_v "$(jdec "$(floor_volt)" 1000000 3)"
    kvb floor_breach "$FLOOR_BREACH"
    kvs floor_breach_since "$FLOOR_BREACH_SINCE"
    kvs last_event "${FLOOR_LABEL:-}"

    if $HAVE_PCT; then
        kv charge_pct "$LAST_PERC"
        kv charge_min_pct "$MIN_PERC"
        kv charge_max_pct "$MAX_PERC"
    else
        kv charge_pct null
        kv charge_min_pct null
        kv charge_max_pct null
    fi
    kv current_a "$(jdec "$LAST_CURRENT_UA" 1000000 3)"
    kv power_w "$(jdec "${PS_POWER_MW:-}" 1000 3)"
    kv health_pct "$(bp_or_null "${PS_HEALTH_PCT:-}")"
    kv cycles "$(jint "${PS_CYCLES:-}")"

    kv sag_pct "$(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")"
    kv sag_loaded_pct "$(sag_loaded_pct)"
    kv sag_idle_pct "$(sag_idle_pct)"
    kv samples "$SAMPLE_COUNT"
    kv samples_idle "$SAMPLE_COUNT_IDLE"
    kv samples_load "$SAMPLE_COUNT_LOAD"
    kvb stressed "$( [[ -n $STRESS_PID ]] && printf 'true' || printf 'false' )"

    kv events_total "$EVENT_TOTAL"
    kv ev_undervoltage "${EVENT_KINDS[undervoltage]:-0}"
    kv ev_connection "${EVENT_KINDS[connection]:-0}"
    kv ev_acpi "${EVENT_KINDS[acpi]:-0}"
    kv ev_throttling "${EVENT_KINDS[throttling]:-0}"
    kv ev_thermal "${EVENT_KINDS[thermal]:-0}"
    kv ev_power "${EVENT_KINDS[power]:-0}"
    kv ev_battery "${EVENT_KINDS[battery]:-0}"
    kv ev_other "${EVENT_KINDS[other]:-0}"

    local IFS=,
    printf '{%s}' "${KV[*]}"
}

# ---------------------------------------------------------------------------
# Plugin sinks. A sink is an executable named after its event list, called as
#   sink <event> <payload-path>      with the payload also on stdin
#   sink --describe                  prints the events it wants
# Search order: --plugin-dir, then ./plugins, then ~/.config/wattpulse/plugins.
# ---------------------------------------------------------------------------
plugin_dirs() {
    [[ -n $WATTPULSE_PLUGIN_DIR ]] && printf '%s\n' "$WATTPULSE_PLUGIN_DIR"
    printf '%s\n' "$SELF_DIR/plugins" "$HOME/.config/wattpulse/plugins"
}

resolve_plugin() {
    local name=$1 dir
    while IFS= read -r dir; do
        [[ -d $dir ]] || continue
        if [[ -x "$dir/$name" ]]; then printf '%s\n' "$dir/$name"; return 0; fi
        if [[ -x "$dir/$name.sh" ]]; then printf '%s\n' "$dir/$name.sh"; return 0; fi
    done < <(plugin_dirs)
    return 1
}

available_plugins() {
    local dir f base
    while IFS= read -r dir; do
        [[ -d $dir ]] || continue
        for f in "$dir"/*; do
            [[ -f $f && -x $f ]] || continue
            base=${f##*/}
            base=${base%.sh}
            printf '%s\t%s\n' "$base" "$f"
        done
    done < <(plugin_dirs)
}

plugin_subscribes() {
    local name=$1 events=$2 want=$3
    [[ $events == '*' ]] && return 0
    case " $events " in *" $want "*) return 0 ;; esac
    return 1
}

plugins_load() {
    local name script events i
    ACTIVE_PLUGINS=(); PLUGIN_SCRIPTS=(); PLUGIN_EVENTS=(); PLUGIN_STATUS=()
    [[ -n $PLUGIN_LIST ]] || return 0
    local -a wanted=()
    read -r -a wanted <<< "${PLUGIN_LIST//,/ }"
    for name in "${wanted[@]}"; do
        [[ -n $name ]] || continue
        if script=$(resolve_plugin "$name"); then
            events=$(timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --describe 2>>"$WATTPULSE_PLUGIN_LOG" | head -n 1)
            [[ -n $events ]] || events="session_start session_end"
            ACTIVE_PLUGINS+=("$name")
            PLUGIN_SCRIPTS+=("$script")
            PLUGIN_EVENTS+=("$events")
            PLUGIN_STATUS+=("active")
            msg "plugin loaded: $name ($script) [$events]"
        else
            ACTIVE_PLUGINS+=("$name")
            PLUGIN_SCRIPTS+=("")
            PLUGIN_EVENTS+=("")
            PLUGIN_STATUS+=("missing")
            warn "plugin not found: $name (searched $(plugin_dirs | tr '\n' ' '))"
        fi
    done
}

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

emit_threshold() {
    local label=${1:-threshold}
    FLOOR_LABEL=$label
    emit_payload threshold_breach
}

FLOOR_LABEL=""
emit_recovered() {
    emit_payload recovered
}

# One JSON object per sample, for collectors that tail a file (Vector,
# Telegraf, a filebeat input) or for `--jsonl -` into another process.
write_jsonl() {
    local line
    line=$(build_payload sample "$START_TIME")
    if [[ $JSONL_TARGET == "-" ]]; then
        printf '%s\n' "$line"
    else
        printf '%s\n' "$line" >> "$JSONL_TARGET" 2>/dev/null \
            || warn "cannot append to $JSONL_TARGET"
    fi
}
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
    local title="_/\/\_/\_ WattPulse v$WATTPULSE_VERSION  DIAGNOSTIC DASHBOARD"
    row "$(printf '%*s%s' $(( (74 - ${#title}) / 2 )) '' "$(banner_compact)  DIAGNOSTIC DASHBOARD")"
    row "$(dim "  STATUS:  [$STATUS_LINE$stress_note]  elapsed $(hms "$elapsed")  samples $SAMPLE_COUNT  every ${WATTPULSE_INTERVAL}s")"
    row "$(rule '=')"

    if [[ -z $BAT_SUPPLY && -z $UPOWER_BAT ]]; then
        row "  ${C_YELLOW}NO BATTERY OR POWER SUPPLY DETECTED${C_RESET}"
        row "  Use --doctor to see what this kernel exposes."
    else
        local supply_label source
        supply_label=${BAT_SUPPLY:-${UPOWER_BAT:-none}}
        if [[ -n $BAT_SUPPLY ]]; then source=sysfs; else source=upower; fi
        row "$(kv_line "SUPPLY:" "$supply_label ($source)")"
        row "$(kv_line "POWER STATE:" "${PS_STATE:-unknown}$( [[ ${PS_ONLINE:-0} == 1 ]] && printf '  (on AC)' )")"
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
        row "$(kv_line "SAMPLES:" "idle $SAMPLE_COUNT_IDLE   under load $SAMPLE_COUNT_LOAD")"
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
# ---------------------------------------------------------------------------
# Help.
# ---------------------------------------------------------------------------
show_help() {
    banner
    printf '\n'
    cat << EOF
Universal Linux power diagnostics with sag analysis and dashboard sinks.

USAGE: ${0##*/} [OPTION]

BASIC:
  -h, --help             Show this help menu and hardware diagnostic tips.
  -v, --version          Show version.
  -c, --config FILE      Load settings from FILE (see docs/CONFIGURATION.md).
  -i, --interval SEC     Sampling interval in seconds (default ${WATTPULSE_INTERVAL}).

RUN CONTROL:
  -t, --timer SEC        Run for SEC seconds then print the summary and exit.
                         0 means run until interrupted.
  -s, --stress           Run a CPU load test during the session.
      --stress-secs SEC  Load test duration (default ${STRESS_SECS}).
      --once             Take a single reading, print JSON, then exit.
      --no-journal       Do not follow the system journal.
      --no-dim           Do not suspend OS idle dimming or blanking.

OUTPUT:
  -l, --log-file         Save a timestamped text log of the session.
  -o, --report FILE      Write a JSON report at the end ("-" for stdout).
      --jsonl FILE       Stream one JSON object per sample ("-" for stdout).
      --no-color         Disable ANSI colour.
      --quiet            Log lines only, no dashboard (for systemd or cron).

EXTERNAL MONITORING:
      --plugins "A B"    Enable sinks by name, for example: "influxdb ntfy".
      --plugin-dir DIR   Extra directory searched for sinks.
      --no-plugins       Disable all sinks, ignoring the config file.
      --list-plugins     List available sinks with their subscription lists.

DIAGNOSTICS:
      --doctor           Report hardware, tools, config and sink status.
      --selftest         Run internal arithmetic and parsing checks.

VOLTAGE "FLOOR" REFERENCE:
  Model                Typical Full | Critical Floor | Recommended
  ------------------------------------------------------------------------
  MBP 15" (2015)       ~12.0V - 12.6V |    ~10.8V     | 85W MagSafe 2
  MBP 13" (2015)       ~11.5V - 12.1V |    ~10.5V     | 60W MagSafe 2
  MBA 13" (2015)       ~8.0V  - 8.6V  |    ~7.2V      | 45W MagSafe 2
  Raspberry Pi 4 / 5   ~5.0V          |    ~4.63V     | 3.0A USB-C PD

  The floor is read from the driver when it publishes one (voltage_min on
  USB-C PD sources) and otherwise derived as WATTPULSE_FLOOR_RATIO of nominal.

DIAGNOSTIC LOGIC:
  1. VOLTAGE SAG: drop under load relative to the idle rail. Sag above
     WATTPULSE_SAG_WARN_PCT indicates a supply or battery that cannot hold its
     voltage under load (brownout).
  2. HANDSHAKE/CONNECTION: when sag stays below WATTPULSE_SAG_INFO_PCT but the
     kernel logs power state changes, the fault is physical: dirty or bent
     connector pins, a cracked cable, or a failing DC port.
  3. CAPACITY: full charge measured against the design capacity. Below
     WATTPULSE_HEALTH_WARN_PCT the cells, not the adapter, are the problem.

EXIT CODES:
  0 healthy   1 fault (brownout or capacity)   2 intermittent connection
  3 usage, configuration or no data
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing.
# ---------------------------------------------------------------------------
need_value() {
    [[ -n ${2:-} ]] || usage_error "$1 requires a value"
}

is_uint() { [[ $1 =~ ^[0-9]+$ ]]; }

parse_args() {
    while (( $# > 0 )); do
        case $1 in
            -h|--help) INFO_MODE=true; show_help; exit 0 ;;
            -v|--version) INFO_MODE=true; printf 'v%s\n' "$WATTPULSE_VERSION"; exit 0 ;;
            -c|--config) need_value "$1" "${2:-}"; CONFIG_FILE=$2; shift ;;
            -i|--interval) need_value "$1" "${2:-}"
                is_uint "$2" || usage_error "--interval needs a whole number of seconds"
                (( $2 >= 1 && $2 <= 3600 )) || usage_error "--interval must be between 1 and 3600"
                WATTPULSE_INTERVAL=$2; shift ;;
            -t|--timer) need_value "$1" "${2:-}"
                is_uint "$2" || usage_error "--timer needs a whole number of seconds (0 runs forever)"
                RUN_DURATION=$2; shift ;;
            -s|--stress) RUN_STRESS=true ;;
            --stress-secs) need_value "$1" "${2:-}"
                is_uint "$2" || usage_error "--stress-secs needs a whole number of seconds"
                (( $2 >= 1 )) || usage_error "--stress-secs must be at least 1"
                STRESS_SECS=$2; RUN_STRESS=true; shift ;;
            --once) RUN_ONCE=true ;;
            --no-journal) WATCH_JOURNAL=false ;;
            --no-dim) SUSPEND_IDLE_DIM=false ;;
            -l|--log-file) SAVE_LOG=true ;;
            -o|--report) need_value "$1" "${2:-}"; REPORT_FILE=$2; shift ;;
            --jsonl) need_value "$1" "${2:-}"; JSONL_TARGET=$2; shift ;;
            --no-color) USE_COLOR=false; NO_COLOR=1 ;;
            --quiet) SHOW_DASHBOARD=false ;;
            --plugins) need_value "$1" "${2:-}"
                # Accept both --plugins "a b" and --plugins a b.
                PLUGIN_LIST=$2; shift
                while (( $# > 1 )) && [[ ${2} != -* ]]; do
                    PLUGIN_LIST+=" $2"
                    shift
                done ;;
            --plugin-dir) need_value "$1" "${2:-}"; WATTPULSE_PLUGIN_DIR=$2; shift ;;
            --no-plugins) PLUGINS_DISABLED=true ;;
            --list-plugins) LIST_PLUGINS=true ;;
            --doctor) DOCTOR=true ;;
            --selftest) SELFTEST=true ;;
            --) shift; break ;;
            -*) usage_error "unknown option: $1" ;;
            *) usage_error "unexpected argument: $1" ;;
        esac
        shift
    done
}

# ---------------------------------------------------------------------------
# Configuration file. The file is shell, sourced in the current shell, so the
# documented keys are the same names as the environment variables.
#
# Precedence, lowest first: built in defaults, this file, the environment, the
# command line. Settings that already existed in the environment when the file
# was read are restored afterwards, so a file cannot silently lower the priority
# of an export in a systemd unit.
# ---------------------------------------------------------------------------
load_config() {
    local candidate
    if [[ -n $CONFIG_FILE ]]; then
        [[ -r $CONFIG_FILE ]] || die "config file not readable: $CONFIG_FILE"
        candidate=$CONFIG_FILE
    else
        for candidate in "${WATTPULSE_CONFIG:-}" "./wattpulse.conf" "$SELF_DIR/wattpulse.conf" "$HOME/.config/wattpulse/config"; do
            [[ -n $candidate ]] || continue
            if [[ -r $candidate ]]; then break; fi
            candidate=""
        done
    fi
    [[ -n $candidate ]] || return 0

    # shellcheck disable=SC1090
    . "$candidate" || die "config file failed to load: $candidate"

    # Anything the caller exported outranks the file.
    local name
    for name in "${!WATTPULSE_ENV[@]}"; do
        printf -v "$name" '%s' "${WATTPULSE_ENV[$name]}"
    done
    CONFIG_LOADED=$candidate
    return 0
}

validate_config() {
    is_uint "$WATTPULSE_INTERVAL" || die "WATTPULSE_INTERVAL must be a whole number"
    [[ $WATTPULSE_SAG_WARN_PCT =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "WATTPULSE_SAG_WARN_PCT must be a number"
    [[ $WATTPULSE_SAG_INFO_PCT =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "WATTPULSE_SAG_INFO_PCT must be a number"
    [[ $WATTPULSE_FLOOR_RATIO =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "WATTPULSE_FLOOR_RATIO must be a number"
    (( $(ratio_pct "$WATTPULSE_FLOOR_RATIO") > 0 && $(ratio_pct "$WATTPULSE_FLOOR_RATIO") <= 100 )) \
        || die "WATTPULSE_FLOOR_RATIO must be greater than 0 and at most 1"
    [[ $WATTPULSE_HEALTH_WARN_PCT =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "WATTPULSE_HEALTH_WARN_PCT must be a number"
    if [[ -n $WATTPULSE_NOMINAL_V ]] && ! [[ $WATTPULSE_NOMINAL_V =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        die "WATTPULSE_NOMINAL_V must be a number"
    fi
    if [[ -n $PLUGIN_LIST ]] && [[ $PLUGIN_LIST == *,* ]]; then
        PLUGIN_LIST=${PLUGIN_LIST//,/ }
    fi
    if [[ -n $JSONL_TARGET && $JSONL_TARGET != "-" && ! -e $JSONL_TARGET ]]; then
        :
    fi
    return 0
}

# ---------------------------------------------------------------------------
# --doctor
# ---------------------------------------------------------------------------
doctor() {
    local tool name script events status
    banner
    printf '\n%s\n' "$WATTPULSE_PROGNAME doctor, v${WATTPULSE_VERSION}"
    printf '  %-16s %s\n' "script:" "$SELF_DIR/wattpulse.sh"
    printf '  %-16s %s\n' "config:" "${CONFIG_LOADED:-none loaded}"
    printf '  %-16s %s\n' "shell:" "$BASH_VERSION"
    printf '  %-16s %s\n' "kernel:" "$(uname -sr)"
    printf '  %-16s %s\n' "os:" "$( . /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-unknown}")"
    printf '  %-16s %s\n' "terminal:" "$( [[ -t 1 ]] && echo interactive || echo "not a tty, log output" )"
    printf '  %-16s %s\n' "interval:" "${WATTPULSE_INTERVAL}s"

    printf '\n  power supplies in %s:\n' "$WATTPULSE_SYSFS_ROOT"
    if [[ -d $WATTPULSE_SYSFS_ROOT ]]; then
        local any=false
        while IFS= read -r name; do
            [[ -n $name ]] || continue
            any=true
            printf '    %-28s type=%-8s' "$name" "$( ps_get "$name" type && printf '%s' "$PS_VAL" || printf unknown )"
            local attrs=() attr
            for attr in voltage_now current_now capacity power_now online voltage_min voltage_max energy_full_design charge_full_design status; do
                ps_has "$name" "$attr" && attrs+=("$attr")
            done
            printf ' attrs=%s\n' "${attrs[*]:-none}"
        done < <(list_supplies)
        $any || printf '    (none)\n'
    else
        printf '    directory missing (set WATTPULSE_SYSFS_ROOT to override)\n'
    fi

    printf '\n  readers:\n'
    printf '    %-28s %s\n' "sysfs selected:" "${BAT_SUPPLY:-no}"
    printf '    %-28s %s\n' "upower selected:" "${UPOWER_BAT:-no}"
    printf '    %-28s %s\n' "mains detected:" "$( (( AC_PRESENT )) && echo yes || echo "no online flag" )"
    if (( ${NOMINAL_V_UV:-0} > 0 )); then
        printf '    %-28s %s (source %s)\n' "nominal voltage:" "$(vformat "$NOMINAL_V_UV")" "${NOMINAL_SOURCE:-derived}"
        printf '    %-28s %s (ratio %s)\n' "critical floor:" "$(vformat "$(floor_volt)")" "$WATTPULSE_FLOOR_RATIO"
    else
        printf '    %-28s unknown\n' "nominal voltage:"
    fi

    printf '\n  tools:\n'
    for tool in journalctl stress-ng curl jq mosquitto_pub timeout pkill tput gsettings xset python3; do
        if have "$tool"; then
            printf '    %-28s %s\n' "$tool" "$(command -v "$tool")"
        else
            printf '    %-28s %s\n' "$tool" "not installed"
        fi
    done
    printf '    %-28s %s\n' "bc" "not required by v${WATTPULSE_VERSION} (integer maths is used instead)"

    printf '\n  journal watch:\n'
    printf '    %-28s %s\n' "enabled:" "$WATCH_JOURNAL"
    printf '    %-28s %s\n' "filter:" "$WATTPULSE_JOURNAL_FILTER"
    printf '    %-28s %s\n' "event log:" "$WATTPULSE_EVENT_LOG"
    printf '    %-28s %s\n' "sink log:" "$WATTPULSE_PLUGIN_LOG"

    printf '\n  thresholds:\n'
    printf '    %-28s sag warn %s%%   info %s%%\n' "sag:" "$WATTPULSE_SAG_WARN_PCT" "$WATTPULSE_SAG_INFO_PCT"
    printf '    %-28s floor ratio %s   health warn %s%%\n' "capacity:" "$WATTPULSE_FLOOR_RATIO" "$WATTPULSE_HEALTH_WARN_PCT"

    printf '\n  sinks found in %s:\n' "$(plugin_dirs | tr '\n' ' ')"
    local found=false
    while IFS=$'\t' read -r name script; do
        [[ -n $name ]] || continue
        found=true
        events=$(timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --describe 2>/dev/null | head -n 1)
        status="configured"
        if ! timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --check >/dev/null 2>&1; then
            status="not configured (set its environment variables)"
        fi
        printf '    %-16s %s\n' "$name" "$script"
        printf '    %-16s events: %s\n' "" "${events:-unknown}"
        printf '    %-16s %s\n' "" "$status"
    done < <(available_plugins)
    $found || printf '    (none)\n'

    printf '\n  active for this run: %s\n' "${PLUGIN_LIST:-none}"
    return 0
}

list_plugins() {
    local name script events status
    printf '%s\n' "Available WattPulse sinks (activate with --plugins \"name ...\"):"
    local found=false
    while IFS=$'\t' read -r name script; do
        [[ -n $name ]] || continue
        found=true
        events=$(timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --describe 2>/dev/null | head -n 1)
        status="ready"
        timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --check >/dev/null 2>&1 || status="needs configuration"
        printf '  %-16s %-58s %s\n' "$name" "${events:-unknown}" "$status"
    done < <(available_plugins)
    $found || printf '  (no sinks found in %s)\n' "$(plugin_dirs | tr '\n' ' ')"
    return 0
}

# ---------------------------------------------------------------------------
# --selftest. Pure internal checks, no hardware needed, used by CI.
# ---------------------------------------------------------------------------
SELFTEST_FAILURES=0
assert_eq() {
    local desc=$1 got=$2 want=$3
    if [[ $got == "$want" ]]; then
        printf '  ok    %s\n' "$desc"
    else
        printf '  FAIL  %s: got [%s] want [%s]\n' "$desc" "$got" "$want"
        SELFTEST_FAILURES=$(( SELFTEST_FAILURES + 1 ))
    fi
}

selftest() {
    printf '%s\n' "$WATTPULSE_PROGNAME selftest, v${WATTPULSE_VERSION}"
    init_event_kinds

    assert_eq "uv_from_volts 12.60" "$(uv_from_volts 12.60)" "12600000"
    assert_eq "uv_from_volts 5" "$(uv_from_volts 5)" "5000000"
    assert_eq "uv_from_volts rejects junk" "$(uv_from_volts abc; echo rc=$?)" "rc=1"
    assert_eq "vformat 12600000" "$(vformat 12600000)" "12.60V"
    assert_eq "vformat 0 is n/a" "$(vformat 0)" "n/a"
    assert_eq "to_bp 12.34" "$(to_bp 12.34)" "12.34"
    assert_eq "to_bp 7" "$(to_bp 7)" "7.00"
    assert_eq "pct_bp 80" "$(pct_bp 80)" "8000"
    assert_eq "pct_bp 79.5" "$(pct_bp 79.5)" "7950"
    assert_eq "ratio_pct 0.90" "$(ratio_pct 0.90)" "90"
    assert_eq "ratio_pct 0.955" "$(ratio_pct 0.955)" "95"
    assert_eq "bp_str 1234" "$(bp_str 1234)" "12.34"
    assert_eq "bp_str 8" "$(bp_str 8)" "0.08"
    assert_eq "sag_bp 12.6 to 11.5" "$(bp_str "$(sag_bp 12600000 11500000)")" "8.73"
    assert_eq "sag_bp guards zero" "$(bp_str "$(sag_bp 0 0)")" "0.00"
    assert_eq "drop_bp clamps negatives" "$(bp_str "$(drop_bp -5 100)")" "0.00"
    assert_eq "bp_gt 8.73 > 5" "$(bp_gt 8.73 5.0 && echo yes)" "yes"
    assert_eq "bp_gt 8.73 > 15" "$(bp_gt 8.73 15.0 && echo yes || echo no)" "no"
    assert_eq "bp_lt equal is not less" "$(bp_lt 5.0 5.0 && echo yes || echo no)" "no"
    assert_eq "json_escape quotes" "$(json_escape 'a"b\c')" 'a\"b\\c'
    assert_eq "classify under-voltage" "$(classify_event 'kernel: under-voltage detected')" "undervoltage"
    assert_eq "classify disconnect" "$(classify_event 'ACPI: ac_adapter 0-0: disconnected')" "connection"
    assert_eq "classify throttle" "$(classify_event 'cpu: throttling for 30ms')" "throttling"

    NOMINAL_V_UV=12600000
    VOLT_FLOOR_UV=0
    assert_eq "floor from ratio 0.90" "$(floor_volt)" "11340000"
    WATTPULSE_FLOOR_RATIO=0.85
    assert_eq "floor from ratio 0.85" "$(floor_volt)" "10710000"
    WATTPULSE_FLOOR_RATIO=0.90
    VOLT_FLOOR_UV=4630000
    assert_eq "driver floor wins" "$(floor_volt)" "4630000"
    VOLT_FLOOR_UV=0

    local saved_idle=$IDLE_MAX_V_UV saved_load=$LOAD_MIN_V_UV saved_min=$MIN_V_UV saved_max=$MAX_V_UV
    local saved_samples=$SAMPLE_COUNT saved_conn=${EVENT_KINDS[connection]} saved_health=$PS_HEALTH_PCT

    IDLE_MAX_V_UV=12600000; LOAD_MIN_V_UV=10710000; MIN_V_UV=10710000; MAX_V_UV=12600000
    SAMPLE_COUNT=5; EVENT_KINDS[connection]=0; PS_HEALTH_PCT=""
    assert_eq "loaded sag 15%" "$(sag_loaded_pct)" "15.00"
    compute_verdict
    assert_eq "verdict brownout on 15 pct sag" "$VERDICT" "BROWNOUT"
    assert_eq "verdict exit code" "$VERDICT_EXIT" "$EXIT_FAULT"

    LOAD_MIN_V_UV=12500000
    compute_verdict
    assert_eq "verdict healthy on flat rail" "$VERDICT" "HEALTHY"
    assert_eq "verdict exit code healthy" "$VERDICT_EXIT" "$EXIT_OK"

    EVENT_KINDS[connection]=3
    compute_verdict
    assert_eq "verdict intermittent on connect events" "$VERDICT" "INTERMITTENT"
    assert_eq "verdict exit code intermittent" "$VERDICT_EXIT" "$EXIT_INTERMITTENT"
    EVENT_KINDS[connection]=0

    PS_HEALTH_PCT=6500
    compute_verdict
    assert_eq "verdict brownout on 65 pct capacity" "$VERDICT" "BROWNOUT"

    PS_HEALTH_PCT=8000
    compute_verdict
    assert_eq "capacity exactly at the threshold is healthy" "$VERDICT" "HEALTHY"

    saved_warn=$WATTPULSE_HEALTH_WARN_PCT
    WATTPULSE_HEALTH_WARN_PCT=50
    compute_verdict
    assert_eq "a lowered capacity threshold accepts 80 pct" "$VERDICT" "HEALTHY"
    WATTPULSE_HEALTH_WARN_PCT=$saved_warn
    PS_HEALTH_PCT=""

    FLOOR_BREACH=true
    compute_verdict
    assert_eq "verdict brownout on floor breach" "$VERDICT" "BROWNOUT"
    FLOOR_BREACH=false

    IDLE_MAX_V_UV=$saved_idle; LOAD_MIN_V_UV=$saved_load; MIN_V_UV=$saved_min; MAX_V_UV=$saved_max
    SAMPLE_COUNT=$saved_samples; EVENT_KINDS[connection]=$saved_conn; PS_HEALTH_PCT=$saved_health

    local json
    json=$(build_payload selftest 0)
    if have jq; then
        assert_eq "payload is valid JSON" "$(printf '%s' "$json" | jq -e . >/dev/null 2>&1 && echo yes || echo no)" "yes"
        assert_eq "payload carries verdict" "$(printf '%s' "$json" | jq -r .event)" "selftest"
        assert_eq "payload version" "$(printf '%s' "$json" | jq -r .version)" "$WATTPULSE_VERSION"
        assert_eq "payload schema" "$(printf '%s' "$json" | jq -r .schema)" "wattpulse/4"
    elif have python3; then
        assert_eq "payload is valid JSON" "$(printf '%s' "$json" | python3 -c 'import json,sys; json.load(sys.stdin); print("yes")' 2>/dev/null || echo no)" "yes"
    else
        printf '  skip  JSON validation (install jq or python3)\n'
    fi

    if (( SELFTEST_FAILURES > 0 )); then
        printf '\n  %s failure(s)\n' "$SELFTEST_FAILURES"
        return 1
    fi
    printf '\n  all checks passed\n'
    return 0
}
# ---------------------------------------------------------------------------
# Entry point.
# ---------------------------------------------------------------------------
plugins_want() {
    local want=$1 i
    for (( i = 0; i < ${#ACTIVE_PLUGINS[@]}; i++ )); do
        [[ -n ${PLUGIN_SCRIPTS[i]} ]] || continue
        plugin_subscribes "${ACTIVE_PLUGINS[i]}" "${PLUGIN_EVENTS[i]}" "$want" && return 0
    done
    return 1
}

acquire_journal_privileges() {
    $WATCH_JOURNAL || return 0
    $RUN_ONCE && return 0
    if ! have journalctl; then
        warn "journalctl is not installed, event capture disabled"
        WATCH_JOURNAL=false
        return 0
    fi
    journal_resolve_sudo || WATCH_JOURNAL=false
    return 0
}

main_loop() {
    local now warned=false
    while :; do
        if read_power; then
            record_sample
        elif ! $warned; then
            warn "no power supply reading available, samples will be empty"
            warned=true
        fi
        journal_drain

        if [[ -n $JSONL_TARGET ]]; then
            write_jsonl
        fi
        if plugins_want sample; then
            emit_payload sample
        fi

        if $RUN_ONCE; then
            # One reading, machine readable: print the payload unless the caller
            # already asked for --jsonl or --report.
            if [[ -z $JSONL_TARGET && -z $REPORT_FILE ]]; then
                build_payload sample "$START_TIME"
                printf '\n'
            fi
            break
        fi

        render_dashboard
        if [[ -n $LOG_FILE ]]; then
            { sample_line; printf '\n'; } >> "$LOG_FILE"
        fi

        if (( RUN_DURATION > 0 )); then
            now=$(date +%s)
            (( now - START_TIME >= RUN_DURATION )) && break
        fi
        if [[ -n $STRESS_PID ]]; then
            now=$(date +%s)
            if (( now >= STRESS_DEADLINE )); then
                stop_stress
                msg "load test finished, continuing to monitor at idle"
            fi
        fi
        sleep "$WATTPULSE_INTERVAL"
    done
    return 0
}

main() {
    parse_args "$@"
    load_config
    $PLUGINS_DISABLED && PLUGIN_LIST=""
    if [[ -z $PLUGIN_LIST && -n $WATTPULSE_PLUGINS ]]; then
        PLUGIN_LIST=$WATTPULSE_PLUGINS
    fi
    init_colors
    validate_config

    : > "$WATTPULSE_PLUGIN_LOG" 2>/dev/null || true

    ps_cache_uevents
    select_supply
    if [[ -z $BAT_SUPPLY ]] && have upower; then
        UPOWER_BAT=$(upower -e 2>/dev/null | grep -m1 -i battery || true)
    fi
    resolve_nominal || true
    init_event_kinds

    if $LIST_PLUGINS; then
        INFO_MODE=true
        list_plugins
        exit 0
    fi
    if $DOCTOR; then
        INFO_MODE=true
        doctor
        exit 0
    fi
    if $SELFTEST; then
        INFO_MODE=true
        selftest
        exit $?
    fi

    START_TIME=$(date +%s)
    if $SAVE_LOG; then
        LOG_FILE=${LOG_FILE:-"wattpulse_$(date +%Y%m%d_%H%M%S).log"}
        if ! : > "$LOG_FILE" 2>/dev/null; then
            warn "cannot write log file $LOG_FILE, continuing without it"
            LOG_FILE=""
        fi
    fi
    if ! : > "$WATTPULSE_EVENT_LOG" 2>/dev/null; then
        warn "cannot write event log $WATTPULSE_EVENT_LOG"
        WATTPULSE_EVENT_LOG=/dev/null
    fi

    if [[ -z $BAT_SUPPLY && -z $UPOWER_BAT ]]; then
        if [[ -n $SUPPLY_SUMMARY ]]; then
            warn "no supply in $WATTPULSE_SYSFS_ROOT publishes a voltage, nothing can be measured"
        else
            warn "no power supply found in $WATTPULSE_SYSFS_ROOT, nothing can be measured"
        fi
        warn "run --doctor to see what this kernel exposes, and check upower -e"
    elif [[ -z $BAT_SUPPLY ]]; then
        msg "no battery present, measuring the mains supply $UPOWER_BAT instead"
    fi
    if $RUN_STRESS && $RUN_ONCE; then
        warn "--once ignores --stress: a single reading cannot show load sag"
    fi

    plugins_load
    acquire_journal_privileges

    if [[ -t 1 ]] && $SHOW_DASHBOARD && ! $RUN_ONCE; then
        tput smcup 2>/dev/null
        tput civis 2>/dev/null
    fi

    if ! $RUN_ONCE; then
        suspend_idle_settings
        if $WATCH_JOURNAL; then
            journal_watch_start || warn "journal watch could not start, continuing with voltage analysis only"
        fi
        if $RUN_STRESS; then
            local stress_secs=$STRESS_SECS
            (( RUN_DURATION > 0 && STRESS_SECS > RUN_DURATION )) && stress_secs=$RUN_DURATION
            start_stress "$stress_secs" || true
        fi
    fi

    emit_payload session_start
    main_loop
    finish 0
}

main "$@"
