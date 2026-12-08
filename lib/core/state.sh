#!/usr/bin/env bash
# WattPulse: configuration defaults and runtime state. Every global the modules share.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned here is read by
# another file, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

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
# Where the tool keeps what it remembers between runs. A system service has no
# HOME unless its unit sets User=, so that case uses the directory systemd made
# for it, or the one the shipped units ask for.
if [[ -n ${HOME:-} ]]; then
    WP_STATE_DIR=$HOME/.local/state/wattpulse
else
    WP_STATE_DIR=${STATE_DIRECTORY:-/var/lib/wattpulse}
    WP_STATE_DIR=${WP_STATE_DIR%%:*}
fi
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
WATTPULSE_FLOOR_HYSTERESIS="${WATTPULSE_FLOOR_HYSTERESIS:-2}"
WATTPULSE_HISTORY="${WATTPULSE_HISTORY:-$WP_STATE_DIR/history.csv}"
WATTPULSE_ALERT_COOLDOWN="${WATTPULSE_ALERT_COOLDOWN:-900}"
# How many workers the load test uses. 0 means leave a core free where the machine
# has more than one, because a test that occupies every core competes with whatever
# the machine was already doing and the sag figure stops being about the supply.
WATTPULSE_LOAD_CPUS="${WATTPULSE_LOAD_CPUS:-0}"
# Rail noise, as a percentage of the mean voltage. A supply whose capacitors are
# drying out shows this long before it browns out.
WATTPULSE_RIPPLE_WARN_PCT="${WATTPULSE_RIPPLE_WARN_PCT:-3.0}"
WATTPULSE_RIPPLE_MIN_SAMPLES="${WATTPULSE_RIPPLE_MIN_SAMPLES:-4}"
# One small file remembering the last charge reading, so a rate can be measured
# across separate runs. Empty means off. Written only when --track-charge asks for
# it, or when history is being written, because persisting anything unasked into a
# user's home directory is not a diagnostic's job.
WATTPULSE_CHARGE_STATE="${WATTPULSE_CHARGE_STATE:-$WP_STATE_DIR/charge.state}"
# How old that remembered reading may be. A rate measured across an unplug, or
# across a night, is not a charge rate, so an old reading is ignored rather than
# averaged into one.
WATTPULSE_CHARGE_RATE_MAX_AGE="${WATTPULSE_CHARGE_RATE_MAX_AGE:-14400}"
# What a worn pack cost, in currency per watt hour. The default is a mid range
# replacement cell price, and it exists to turn a percentage into a number.
WATTPULSE_CAPACITY_COST_MILLI_PER_WH="${WATTPULSE_CAPACITY_COST_MILLI_PER_WH:-350}"
# Consecutive loaded samples with a charging pack and no movement in its charge
# state, before the stall is called a fault.
WATTPULSE_CHARGE_STALL_SAMPLES="${WATTPULSE_CHARGE_STALL_SAMPLES:-3}"
# USB-C renegotiations in one session before the dock or cable is called flaky.
WATTPULSE_PD_FLAP_MAX="${WATTPULSE_PD_FLAP_MAX:-4}"
# Electricity price, in thousandths of your currency per kWh, so 300 means
# 0.300 per kWh. Empty by default because a wrong tariff is worse than none.
WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH="${WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH:-}"
# Optional label appended to cost figures, such as EUR or PLN. The number is
# never converted or formatted for a locale, so the label is all the context.
WATTPULSE_CURRENCY="${WATTPULSE_CURRENCY:-}"

# Exit codes, documented in README.md.
readonly EXIT_OK=0
readonly EXIT_FAULT=1
readonly EXIT_INTERMITTENT=2
readonly EXIT_USAGE=3

# ---------------------------------------------------------------------------
# Runtime state, mostly set from the command line. Declared here rather than at
# the point of use because the modules share one set of globals, and `set -u`
# turns a variable read before it is assigned into an abort rather than an
# empty string. The price of that safety is this list, which is the honest
# description of what the tool is holding between samples.
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Runtime state set from the command line.
# ---------------------------------------------------------------------------
RUN_STRESS=false
STRESS_SECS=30
SAVE_LOG=false
LOG_FILE=""
REPORT_FILE=""
JSONL_TARGET=""
METRICS_FILE=""
HISTORY_FILE=""
HISTORY_REQUESTED=false
DOCTOR_JSON=false
EXPLAIN_ONLY=false
COST_MODE=false
COST_JSON=false
COST_WATTS=""
COST_HOURS=24
COST_YEAR_DAYS=365
COST_PRICE=""
COST_EFFICIENCY=""
TEST_SINK=""
REPORT_HISTORY=false
HISTORY_TAG=""
COMPARE_TAGS=""
LIST_TAGS=false
HISTORY_DAYS=90
EXPLAIN_EXIT=0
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
ON_BATTERY=""
WATTPULSE_HWMON_ROOT="${WATTPULSE_HWMON_ROOT:-/sys/class/hwmon}"
FLOOR_LABEL=""
# The verdict cause currently alerting, so recovery fires once and not per sample.
ALERTED_CAUSE=""
EVENT_TOTAL=0
SAMPLE_COUNT=0
SAMPLE_COUNT_IDLE=0
SAMPLE_COUNT_LOAD=0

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
        C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
        C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_CYAN=$'\033[36m'
    else
        C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_CYAN=""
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
# Modules. The tool is split by concern; all of them share the globals above.
# ---------------------------------------------------------------------------
