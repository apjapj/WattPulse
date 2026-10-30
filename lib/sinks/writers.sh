#!/usr/bin/env bash
# WattPulse: Where a payload goes on its own: the node_exporter textfile, and JSONL.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# exposition_text: Prometheus exposition for --metrics.
#
# The values come from the globals and the definitions come from
# wp_render_exposition in lib/common.sh, which is the same renderer the
# pushgateway sink uses. One list of metrics, two value sources.
# ---------------------------------------------------------------------------
exposition_text() {
    local event=${1:-sample} host verdict
    host=$(wp_escape_label "$(hostname_s)")
    verdict=$(wp_escape_label "$VERDICT")
    local -A WPV=()
    WPV[_host]=$host
    WPV[_verdict]=$verdict
    local put
    put() { # put <metric> <value> : skips an empty value, never a fake zero
        [[ -n ${2:-} ]] && WPV[$1]=$2
    }

    WPV[wattpulse_info]='1'
    WPV[wattpulse_up]=1
    WPV[wattpulse_verdict]=1
    WPV[wattpulse_write_age_seconds]=0

    if (( SAMPLE_COUNT > 0 )); then
        put wattpulse_voltage_v "$(jdec "$LAST_VOLT_UV" 1000000 3)"
        put wattpulse_voltage_min_v "$(jdec "$MIN_V_UV" 1000000 3)"
        put wattpulse_voltage_max_v "$(jdec "$MAX_V_UV" 1000000 3)"
        put wattpulse_voltage_nominal_v "$(jdec "${NOMINAL_V_UV:-0}" 1000000 3)"
        put wattpulse_voltage_floor_v "$(jdec "$(floor_volt)" 1000000 3)"
        $FLOOR_BREACH && put wattpulse_floor_margin_v 0
        put wattpulse_sag_pct "$(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")"
        put wattpulse_sag_loaded_pct "$(sag_loaded_pct)"
        put wattpulse_sag_idle_pct "$(sag_idle_pct)"
        $HAVE_PCT && put wattpulse_charge_pct "$LAST_PERC"
        [[ -n ${PS_POWER_MW:-} ]] && put wattpulse_power_w "$(jdec "$PS_POWER_MW" 1000 3)"
        [[ -n ${ADAPTER_RATED_W:-} ]] && put wattpulse_adapter_w "$ADAPTER_RATED_W"
        [[ -n ${PS_HEALTH_PCT:-} ]] && put wattpulse_health_pct "$(bp_str "$PS_HEALTH_PCT")"
        [[ -n ${PS_CYCLES:-} ]] && put wattpulse_cycles "$PS_CYCLES"
        (( RIPPLE_COUNT >= 2 )) && put wattpulse_ripple_mv "$(ripple_stddev_mv)"
        put wattpulse_events_total "$EVENT_TOTAL"
        put wattpulse_samples_loaded "$SAMPLE_COUNT_LOAD"
        put wattpulse_load_avg "$(tenths_str "$LOAD_AVG_TENTHS")"
        # What the test asked for, next to what the machine was doing. A load
        # average on its own cannot be read without them: the same number means
        # different things depending on how much of it was ours.
        put wattpulse_load_cpus "$LOAD_CPUS_APPLIED"
        put wattpulse_load_cpus_total "$LOAD_CPUS_TOTAL"
        put wattpulse_load_running_max "$LOAD_RUNNING_MAX"
        if $LOAD_CONTAMINATED; then
            put wattpulse_load_contaminated 1
        else
            put wattpulse_load_contaminated 0
        fi
        # What the pack is doing, not just how full it is. A rate of zero against
        # a good adapter is a worn pack, and the rate is the only place that shows.
        # Written as if blocks rather than && chains: under errexit a false test
        # as the last command in a branch takes the whole sample down with it.
        if $CHARGE_RATE_SET; then
            put wattpulse_charge_rate_pct_hour "$(bp_str "$CHARGE_RATE_BP")"
        fi
        if (( MINUTES_TO_FULL > 0 )); then
            put wattpulse_minutes_to_full "$MINUTES_TO_FULL"
        fi
        if (( CAPACITY_LOST_MWH > 0 )); then
            put wattpulse_capacity_lost_wh "$(jdec "$CAPACITY_LOST_MWH" 1000 1)"
        fi
        if $CHARGE_STALLED; then
            put wattpulse_charge_stalled 1
        fi
        # Clocks and throttling, where the kernel exposes them. A capped clock
        # behind a sag reading says the throttling is the cause of it.
        if [[ -n $(wp_ctx_get cpufreq_cpu_max_freq_khz) ]]; then
            put wattpulse_clock_max_mhz "$(( $(wp_ctx_get cpufreq_cpu_max_freq_khz) / 1000 ))"
        fi
        # Published as well as the driver ceiling, because "the clock is below where
        # the hardware says it could be" is the question, and one number cannot
        # answer it without the other.
        if [[ -n $(wp_ctx_get cpufreq_cpu_ceiling_khz) ]]; then
            put wattpulse_clock_hardware_mhz "$(( $(wp_ctx_get cpufreq_cpu_ceiling_khz) / 1000 ))"
        fi
        if [[ -n $(wp_ctx_get cpufreq_cpu_turbo_disabled) ]]; then
            put wattpulse_turbo_disabled "$(wp_ctx_get cpufreq_cpu_turbo_disabled)"
        fi
        if [[ -n $(wp_ctx_get cpufreq_cpu_package_w) ]]; then
            put wattpulse_package_power_w "$(wp_ctx_get cpufreq_cpu_package_w)"
        fi
        if [[ -n $(wp_ctx_get cpufreq_cpu_package_throttle_count) ]]; then
            put wattpulse_throttle_count "$(wp_ctx_get cpufreq_cpu_package_throttle_count)"
        fi
        if [[ -n $(wp_ctx_get cpufreq_cpu_package_throttled_now) ]]; then
            put wattpulse_throttled_now "$(wp_ctx_get cpufreq_cpu_package_throttled_now)"
        fi
    fi

    wp_render_exposition WPV "wattpulse" "$event"
}

# Prometheus exposition text, for the node_exporter textfile collector.
#
# This is deliberately not an HTTP listener. A bash socket loop serving /metrics
# would mean a port, an auth surface and a second daemon to keep alive, all to
# publish a file. node_exporter already exposes the file over HTTP with staleness
# handled by mtime, which is the idiomatic way to get bash exported metrics into
# Prometheus, and it scrapes live gauges that the Pushgateway handles awkwardly.
write_metrics() {
    local file=$1 event=${2:-sample}
    [[ $file == "-" ]] && return 0
    local tmp text
    tmp=$(mktemp "${file}.XXXXXX" 2>/dev/null) || { warn "cannot write $file"; return 1; }
    # Written to a temporary file and renamed, so a scrape never sees a half
    # written document and node_exporter never reports a parse error.
    text=$(exposition_text "$event")
    if printf '%s\n' "$text" > "$tmp"; then
        # mktemp creates 0600, and node_exporter runs as its own user: a file it
        # cannot read is skipped in silence, so the metrics simply vanish with no
        # error anywhere. 0644 is what the textfile directory expects.
        chmod 0644 "$tmp" 2>/dev/null || true
        mv -f "$tmp" "$file"
    else
        rm -f "$tmp"
        warn "cannot write metrics to $file"
        return 1
    fi
    return 0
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
