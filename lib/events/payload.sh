#!/usr/bin/env bash
# WattPulse: Payload assembly. Keys are flat scalars so a sink can read them with sed.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# Payload assembly. Keys are flat scalars so sinks can read them with sed.
# ---------------------------------------------------------------------------
declare -a KV=()
kv() { KV+=("\"$1\":$2"); }
kvs() { KV+=("\"$1\":\"$(json_escape "$2")\""); }
kvb() { KV+=("\"$1\":$2"); }

# Context comes from the readers as strings, since a reader may report "unknown"
# for the same key. Anything numeric is emitted unquoted so a database or a
# dashboard does not have to guess the type.
kvc() {
    local value=$2
    if [[ $value =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then
        KV+=("\"$1\":$value")
    else
        KV+=("\"$1\":\"$(json_escape "$value")\"")
    fi
}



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

    kvs supply "${PS_SUPPLY_NAME:-}"
    kvs source "${PS_PRIMARY_READER:-}"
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
    kv charge_rate_pct_hour "$(charge_rate_pct_hour)"
    kv minutes_to_full "$( [[ ${MINUTES_TO_FULL:-0} -gt 0 ]] && printf '%s' "$MINUTES_TO_FULL" || printf 'null' )"
    kv charge_stalled "$CHARGE_STALLED"
    kv capacity_lost_wh "$(capacity_lost_wh)"
    kv capacity_cost "$( [[ -n $CAPACITY_COST ]] && printf '%s' "$CAPACITY_COST" || printf 'null' )"
    kvs throttle_reason "$(throttle_reason)"

    kv sag_pct "$(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")"
    # null, not the overall drop: a session that took no load sample has no
    # loaded sag, and a consumer averaging this column must not read a fallback
    # as a measurement. samples_load says which rows carry one.
    kv sag_loaded_pct "$(s=$(sag_loaded_pct); [[ -n $s ]] && printf '%s' "$s" || printf 'null')"
    kv sag_idle_pct "$(s=$(sag_idle_pct); [[ -n $s ]] && printf '%s' "$s" || printf 'null')"
    kv ripple_mv "$(ripple_stddev_mv)"
    kv ripple_pct "$( [[ $RIPPLE_CV_BP -gt 0 ]] && bp_str "$RIPPLE_CV_BP" || printf 'null' )"
    kv load_avg "$( [[ $LOAD_AVG_TENTHS -gt 0 ]] && tenths_str "$LOAD_AVG_TENTHS" || printf 'null' )"
    kv load_under_test "$( [[ $LOAD_SAMPLES -gt 0 ]] && tenths_str "$(load_loaded_avg)" || printf 'null' )"
    # What the test applied, as opposed to what the machine happened to be doing.
    # Without these a sag figure cannot be judged: a load average of 12 on a
    # sixteen core box means something entirely different when the test only asked
    # for fifteen workers than when something else was already saturating it.
    kv load_cpus "$LOAD_CPUS_APPLIED"
    kv load_cpus_total "$LOAD_CPUS_TOTAL"
    kv load_cpus_reserved "$LOAD_CPUS_RESERVED"
    kv load_avg_before "$(tenths_str "$LOAD_AVG_BEFORE_TENTHS")"
    kv load_running_max "$LOAD_RUNNING_MAX"
    kvb load_contaminated "$LOAD_CONTAMINATED"
    # Whether the rate came from a remembered reading rather than from two samples
    # in this run. A consumer that averages rates should know which it is looking
    # at: across invocations the gap includes whatever the machine was doing.
    kvb charge_rate_cross_run "$CHARGE_SEED_CROSS"
    kvb load_sustained "$LOAD_SUSTAINED"
    kv samples "$SAMPLE_COUNT"
    kv samples_idle "$SAMPLE_COUNT_IDLE"
    kv samples_load "$SAMPLE_COUNT_LOAD"
    kvb stressed "$( [[ -n $STRESS_PID ]] && printf 'true' || printf 'false' )"

    # Everything the readers contributed beyond the primary rail. Keys are sorted
    # so the payload is stable between samples, which matters for anyone diffing
    # two readings by eye.
    local key
    if (( ${#PS_CTX_OUT[@]} > 0 )); then
        while IFS= read -r key; do
            [[ -n $key ]] && kvc "$key" "${PS_CTX_OUT[$key]}"
        done < <(printf '%s\n' "${!PS_CTX_OUT[@]}" | sort)
    fi
    kv adapter_w "$(jint "$(wp_ctx_get sysfs_adapter_w)")"
    case "$ON_BATTERY" in
        0|1) kvb on_battery "$ON_BATTERY" ;;
        *)   kv on_battery null ;;
    esac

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
