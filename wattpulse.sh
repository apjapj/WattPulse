#!/bin/bash

# NAME: WattPulse
# VERSION: 4.3.0
# DESCRIPTION: Universal power diagnostic with load-isolated voltage sag analysis,
#              fault verdict engine, and plugin sinks for external dashboards.

set -uo pipefail

readonly WATTPULSE_VERSION="4.3.0"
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
WATTPULSE_FLOOR_HYSTERESIS="${WATTPULSE_FLOOR_HYSTERESIS:-2}"
WATTPULSE_HISTORY="${WATTPULSE_HISTORY:-$HOME/.local/state/wattpulse/history.csv}"
WATTPULSE_ALERT_COOLDOWN="${WATTPULSE_ALERT_COOLDOWN:-900}"
# Rail noise, as a percentage of the mean voltage. A supply whose capacitors are
# drying out shows this long before it browns out.
WATTPULSE_RIPPLE_WARN_PCT="${WATTPULSE_RIPPLE_WARN_PCT:-3.0}"
WATTPULSE_RIPPLE_MIN_SAMPLES="${WATTPULSE_RIPPLE_MIN_SAMPLES:-4}"
# What a worn pack cost, in currency per watt hour. The default is a mid range
# replacement cell price, and it exists to turn a percentage into a number.
WATTPULSE_CAPACITY_COST_MILLI_PER_WH="${WATTPULSE_CAPACITY_COST_MILLI_PER_WH:-350}"
# Consecutive loaded samples with a charging pack and no movement in its charge
# state, before the stall is called a fault.
WATTPULSE_CHARGE_STALL_SAMPLES="${WATTPULSE_CHARGE_STALL_SAMPLES:-3}"
# USB-C renegotiations in one session before the dock or cable is called flaky.
WATTPULSE_PD_FLAP_MAX="${WATTPULSE_PD_FLAP_MAX:-4}"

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
METRICS_FILE=""
HISTORY_FILE=""
DOCTOR_JSON=false
EXPLAIN_ONLY=false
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

# Where the tool and its libraries live. A checkout keeps lib/ beside the script;
# an install puts the script in bin and the libraries under share, so both layouts
# are tried rather than assuming the checkout case.
SELF_PATH=$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
SELF_DIR=$(cd -- "$(dirname -- "$SELF_PATH")" && pwd -P)
LIB_ROOT=""
for _wp_candidate in "$SELF_DIR" "$SELF_DIR/.." "$SELF_DIR/../share/wattpulse" \
                     "$SELF_DIR/../share" "$SELF_DIR/../lib/wattpulse" \
                     /usr/local/share/wattpulse /usr/share/wattpulse; do
    if [[ -r "$_wp_candidate/lib/measure.sh" ]]; then
        LIB_ROOT=$(cd -- "$_wp_candidate" && pwd -P)
        break
    fi
done
unset _wp_candidate
if [[ -z $LIB_ROOT ]]; then
    printf 'wattpulse: cannot find the wattpulse libraries.\n' >&2
    printf 'Looked for lib/measure.sh next to %s and under share/wattpulse.\n' "$SELF_DIR" >&2
    printf 'Run the tool from a checkout, or reinstall with "make install".\n' >&2
    exit 3
fi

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
WATTPULSE_READER_DIR=""
WATTPULSE_HWMON_ROOT="${WATTPULSE_HWMON_ROOT:-/sys/class/hwmon}"
FLOOR_LABEL=""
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
WATTPULSE_READER_DIR="${WATTPULSE_READER_DIR:-$LIB_ROOT/lib/readers}"
# The sink library is shared on purpose: the Prometheus renderer and the label
# escaper live there, so the tool and the pushgateway sink cannot drift apart.
# shellcheck source=lib/common.sh
. "$LIB_ROOT/lib/common.sh"
# shellcheck source=lib/measure.sh
. "$LIB_ROOT/lib/measure.sh"
# shellcheck source=lib/events.sh
. "$LIB_ROOT/lib/events.sh"
# shellcheck source=lib/render.sh
. "$LIB_ROOT/lib/render.sh"
# shellcheck source=lib/history.sh
. "$LIB_ROOT/lib/history.sh"
# shellcheck source=lib/cli.sh
. "$LIB_ROOT/lib/cli.sh"
# The contract first, then every reader in the directory, in name order.
# shellcheck source=lib/readers/_contract.sh
. "$LIB_ROOT/lib/readers/_contract.sh"
reader_load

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
        if [[ -n $METRICS_FILE ]]; then
            write_metrics "$METRICS_FILE"
        fi
        if [[ -n $HISTORY_FILE ]]; then
            history_append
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

    reader_detect
    init_event_kinds

    if $LIST_PLUGINS; then
        INFO_MODE=true
        list_plugins
        exit 0
    fi
    # [[ -n ]] rather than $TEST_SINK: expanding an empty variable as a command
    # runs the null command, which succeeds, so "if $TEST_SINK" is always true.
    if [[ -n $TEST_SINK ]]; then
        INFO_MODE=true
        test_sink "$TEST_SINK"
        exit $?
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
    if $LIST_TAGS; then
        INFO_MODE=true
        printf 'Labels in %s, most used first:\n\n' "$WATTPULSE_HISTORY"
        report_tags "$WATTPULSE_HISTORY"
        exit 0
    fi
    if $REPORT_HISTORY; then
        INFO_MODE=true
        if [[ -n $COMPARE_TAGS ]]; then
            report_compare "${WATTPULSE_HISTORY}" "$COMPARE_TAGS" "$HISTORY_DAYS"
        else
            report "${WATTPULSE_HISTORY}" "$HISTORY_DAYS"
        fi
        exit 0
    fi
    if $EXPLAIN_ONLY; then
        INFO_MODE=true
        suspend_idle_settings
        read_power >/dev/null 2>&1 && record_sample
        compute_verdict
        explain
        exit "$EXPLAIN_EXIT"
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

    # Detected is not the same as able to measure. A reader that only adds context
    # cannot make an unmeasurable machine measurable, and saying otherwise would
    # leave a desktop with no battery in it looking healthy.
    local standalone=0 reader
    for reader in "${ACTIVE_READERS[@]}"; do
        if reader_can_stand_alone "$reader"; then
            standalone=1
            break
        fi
    done
    if (( standalone == 0 )); then
        warn "no reader found usable hardware, nothing can be measured"
        (( ${#ACTIVE_READERS[@]} > 0 )) && \
            warn "readers found, but none of them measure a rail: ${ACTIVE_READERS[*]}"
        warn "run --doctor to see what this kernel exposes"
    elif [[ -z $BAT_SUPPLY && -n $UPOWER_BAT ]]; then
        msg "no battery present, reading $UPOWER_BAT through upower"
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
