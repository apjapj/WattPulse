#!/usr/bin/env bash
# WattPulse: Argument parsing, and the configuration file it points at.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# Argument parsing.
# ---------------------------------------------------------------------------
need_value() {
    if [[ -z ${2:-} ]]; then
        usage_error "$1 requires a value"
    fi
    return 0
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
            --metrics) need_value "$1" "${2:-}"; METRICS_FILE=$2; shift ;;
            --history) HISTORY_REQUESTED=true; TRACK_CHARGE=true ;;
            --track-charge) TRACK_CHARGE=true ;;
            --no-history) HISTORY_REQUESTED=false; HISTORY_FILE=/dev/null ;;
            --explain) EXPLAIN_ONLY=true ;;
            --cost) COST_MODE=true ;;
            --watts) need_value "$1" "${2:-}"
                [[ $2 =~ ^[0-9]+(\.[0-9]+)?$ ]] || usage_error "--watts needs a number of watts"
                COST_WATTS=$2; shift ;;
            --hours) need_value "$1" "${2:-}"
                [[ $2 =~ ^[0-9]+(\.[0-9]+)?$ ]] || usage_error "--hours needs a number of hours per day"
                (( $(pct_bp "$2") <= 2400 )) || usage_error "--hours must be between 0 and 24"
                COST_HOURS=$2; shift ;;
            --year-days) need_value "$1" "${2:-}"
                is_uint "$2" || usage_error "--year-days needs a whole number of days"
                (( $2 >= 1 && $2 <= 366 )) || usage_error "--year-days must be between 1 and 366"
                COST_YEAR_DAYS=$2; shift ;;
            --price) need_value "$1" "${2:-}"
                [[ $2 =~ ^[0-9]+(\.[0-9]+)?$ ]] || usage_error "--price needs a price per kWh"
                COST_PRICE=$2; shift ;;
            --efficiency) need_value "$1" "${2:-}"
                [[ $2 =~ ^[0-9]+(\.[0-9]+)?$ ]] || usage_error "--efficiency needs a percentage"
                (( $(pct_bp "$2") > 0 && $(pct_bp "$2") <= 10000 )) \
                    || usage_error "--efficiency must be greater than 0 and at most 100"
                COST_EFFICIENCY=$2; shift ;;
            --report-history) REPORT_HISTORY=true ;;
            --tag) need_value "$1" "${2:-}"; HISTORY_TAG=$2; shift ;;
            --compare) need_value "$1" "${2:-}"; COMPARE_TAGS=$2; shift ;;
            --list-tags) LIST_TAGS=true ;;
            --days) need_value "$1" "${2:-}"
                is_uint "$2" || usage_error "--days needs a whole number"
                HISTORY_DAYS=$2; shift ;;
            --json|-j) DOCTOR_JSON=true; COST_JSON=true ;;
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
            --probe) DOCTOR=true; DOCTOR_JSON=true ;;
            --test-sink) need_value "$1" "${2:-}"; TEST_SINK=$2; shift ;;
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
        for candidate in "${WATTPULSE_CONFIG:-}" "./wattpulse.conf" "$SELF_DIR/wattpulse.conf" "${HOME:+$HOME/.config/wattpulse/config}"; do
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
    if [[ -n ${WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH:-} ]]; then
        is_uint "$WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH" \
            || die "WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH must be a whole number of thousandths"
    fi
    if [[ -n $PLUGIN_LIST ]] && [[ $PLUGIN_LIST == *,* ]]; then
        PLUGIN_LIST=${PLUGIN_LIST//,/ }
    fi
    if [[ -n $JSONL_TARGET && $JSONL_TARGET != "-" && ! -e $JSONL_TARGET ]]; then
        :
    fi
    return 0
}
