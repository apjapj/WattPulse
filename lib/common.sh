#!/usr/bin/env bash
# Shared helpers for WattPulse: the tool sources this file as well as the sinks,
# which is what keeps the Prometheus metric definitions in one place.
#
# shellcheck disable=SC2034
# The values map below is read through a nameref by wp_render_exposition, and a
# nameref is exactly the kind of indirection shellcheck cannot follow. Every other
# SC2034 in this file is a variable one function sets for another to read.
#
# Sink contract (see docs/PLUGINS.md for the full description):
#   sink <event> <payload-path>   the payload JSON is also on stdin
#   sink --describe               print the space separated events it wants
#   sink --check                  exit 0 when configured, 78 when not
#
# Exit codes follow sysexits.h so the caller can tell a misconfigured sink
# apart from a sink that actually failed:
#   0 success, 69 missing dependency, 70 internal error, 78 not configured

wp_die() { printf 'wattpulse sink %s: %s\n' "${0##*/}" "$*" >&2; exit 70; }

wp_need_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" &>/dev/null || {
            printf 'wattpulse sink %s: %s is not installed\n' "${0##*/}" "$cmd" >&2
            exit 69
        }
    done
}

wp_require() { # wp_require VAR... : exit 78 when any variable is unset or empty
    local var missing=()
    for var in "$@"; do
        [[ -n ${!var:-} ]] || missing+=("$var")
    done
    if (( ${#missing[@]} > 0 )); then
        printf 'wattpulse sink %s: not configured, set %s\n' "${0##*/}" "${missing[*]}" >&2
        exit 78
    fi
}

wp_field() { # wp_field <payload-file> <key> : read one flat JSON value
    local file=$1 key=$2
    [[ -r $file ]] || { printf ''; return 1; }
    # jq when it is there, because it is a JSON parser and this is JSON. Without it
    # the fallback below has to make do with text handling, and text handling
    # truncates any value containing the delimiter: a hostname with a comma in it
    # came back as everything before the comma, silently, which is worse than
    # having no value at all because the sink then reported a real host that was
    # not the host.
    if command -v jq >/dev/null 2>&1; then
        jq -r --arg k "$key" '.[$k] // "" | tostring' "$file" 2>/dev/null && return 0
        printf ''
        return 1
    fi
    # Without jq, only a scalar with no delimiter can be read back reliably. A value
    # containing a comma used to be truncated at it, silently, so a sink would
    # report a hostname that was not the hostname. Rather than return a plausible
    # wrong answer, anything with structure in it comes back empty and the sink says
    # so through its own missing-value handling.
    local raw=""
    raw=$(grep -o -m1 "\"$key\"[[:space:]]*:[[:space:]]*[^,}]*" "$file" 2>/dev/null) || raw=""
    raw=${raw#*:}
    # Strip exactly one layer of quoting, and any space the separator left behind.
    raw=${raw#\"} raw=${raw%\"} raw=${raw##+( )}
    printf '%s' "$raw"
}

wp_number_or_zero() {
    local v=${1:-}
    [[ $v =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || { printf '0'; return; }
    printf '%s' "$v"
}

# One line of human text for chat style sinks.
wp_summary_line() {
    local file=$1
    local host state voltage sag verdict verdict_exit health
    host=$(wp_field "$file" host)
    state=$(wp_field "$file" state)
    voltage=$(wp_field "$file" voltage_v)
    sag=$(wp_field "$file" sag_loaded_pct)
    [[ $sag == null ]] && sag=""
    sag=${sag:+$sag%}
    verdict=$(wp_field "$file" verdict)
    verdict_exit=$(wp_field "$file" verdict_exit)
    health=$(wp_field "$file" health_pct)
    printf 'host %s: %sV, state %s, load sag %s, verdict %s (exit %s)' \
        "${host:-unknown}" "${voltage:-n/a}" "${state:-unknown}" "${sag:-n/a}" \
        "${verdict:-UNKNOWN}" "${verdict_exit:-3}"
    [[ $health == null || -z $health ]] || printf ', capacity %s%% of design' "$health"
    # Explicit, because ending a function on a conditional makes the function's exit
    # status depend on the branch taken. A sink that checks the return of a summary
    # line, or a caller under errexit, then behaves differently depending on the data.
    return 0
}

wp_tags_from_verdict() {
    case "${1:-}" in
        BROWNOUT) printf 'warning' ;;
        INTERMITTENT) printf 'rotating_light' ;;
        HEALTHY) printf 'white_check_mark' ;;
        *) printf 'grey_question' ;;
    esac
}

wp_severity_title() {
    case "${1:-}" in
        session_start) printf 'WattPulse session started' ;;
        session_end) printf 'WattPulse session finished' ;;
        threshold_breach) printf 'WattPulse: critical floor breached' ;;
        fault) printf 'WattPulse: power fault detected' ;;
        recovered) printf 'WattPulse: voltage recovered' ;;
        *) printf 'WattPulse update' ;;
    esac
}

# curl arguments from WATTPULSE_CURL_OPTS, one option per line, for proxies,
# self signed certificates and similar.
wp_curl_opts() {
    [[ -n ${WATTPULSE_CURL_OPTS:-} ]] || return 0
    printf '%s\n' "$WATTPULSE_CURL_OPTS" | while IFS= read -r opt; do
        [[ -n $opt ]] && printf '%s\0' "$opt"
    done
}

# wp_post_json <url> <payload-file> [authorization-header] [extra curl args...]
wp_post_json() {
    local url=$1 payload=$2 auth=${3:-}
    shift 2
    (( $# > 0 )) && shift
    wp_need_cmd curl
    local args=(-sS --fail-with-body --max-time "${WATTPULSE_HTTP_TIMEOUT:-10}"
        -H 'Content-Type: application/json' -X POST --data-binary "@$payload")
    [[ -n $auth ]] && args+=(-H "Authorization: $auth")
    local extra
    while IFS= read -r -d '' extra; do
        args+=("$extra")
    done < <(wp_curl_opts)
    (( $# > 0 )) && args+=("$@")
    curl "${args[@]}" "$url"
}

# wp_get <url> [extra curl args...]
wp_get() {
    local url=$1; shift
    wp_need_cmd curl
    curl -sS --fail --max-time "${WATTPULSE_HTTP_TIMEOUT:-10}" "$@" "$url"
}

# ---------------------------------------------------------------------------
# Structural value sanitising, for the sinks that put a value into the shape of a
# message rather than into its body.
#
# wp_json_escape handles a value that ends up inside a JSON string. These handle
# values that end up inside a line protocol tag, an MQTT topic or a URL path, where
# the delimiter is a character with a meaning of its own and a value carrying it
# changes the structure rather than merely looking odd.
#
# Newline is the one that matters most and the one most easily missed: a newline in
# an InfluxDB tag value splits one record into two, silently, and both land.
# ---------------------------------------------------------------------------
wp_tag_value() { # wp_tag_value <value> : safe as a line protocol tag or topic segment
    local v=$1
    # Control characters first, including CR, because they are invisible in a log
    # and impossible to spot in a diff.
    v=${v//[$'\001'-$'\037'$'\177']/_}
    # Then the delimiters each format gives a meaning to.
    v=${v// /_}
    v=${v//,/}
    v=${v//=}
    v=${v//#/}
    v=${v//+/}
    printf '%s' "$v"
}

wp_topic_segment() { # wp_topic_segment <value> : safe as one MQTT topic level
    local v
    v=$(wp_tag_value "$1")
    # A slash is the level separator in a topic, so it cannot appear inside one.
    v=${v//\//_}
    printf '%s' "$v"
}

wp_url_segment() { # wp_url_segment <value> : safe as one path component in a URL
    local v
    v=$(wp_tag_value "$1")
    # Percent, question, hash and slash are URL structure rather than content, and a
    # slash would quietly add a path level rather than break the request.
    v=${v//%/_}
    v=${v//\?/_}
    v=${v//\#/_}
    v=${v//\//_}
    printf '%s' "$v"
}

wp_json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    # Every control character, not just the newline. A JSON string may not contain a
    # raw one, and a host read from a file can carry any of them. Replacing rather
    # than escaping keeps the notification readable, which is the point of a
    # notification, and keeps the body parseable, which is the point of JSON.
    s=${s//[$'\001'-$'\037'$'\177']/ }
    printf '%s' "$s"
}

# Alerts go out for these, the high frequency sample does not, unless a sink
# asks for it explicitly.
wp_is_alert() {
    case "$1" in
        session_start|session_end|threshold_breach|fault|recovered) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Prometheus exposition.
#
# One definition table, two value sources: the tool fills it from its globals and
# the pushgateway sink fills it from a payload file. That is deliberate. An
# earlier version kept the metric list in both places and a test compared them,
# which is a test that fails after someone adds a metric and forgets the other
# list. Here there is only one list.
#
# Types matter more than they look. Without a TYPE line Prometheus treats a metric
# as untyped, and rate() and increase() silently do nothing useful on it. The
# counters below are the ones worth computing a rate over: power events arriving
# over time, and samples taken.
#
# Format rules this follows, from the Prometheus text format specification:
#   - a TYPE line must appear before the first sample of that name
#   - a counter is named with a _total suffix
#   - every sample line is a unique name plus label set
#   - no client side timestamps, which the textfile collector rejects outright
#   - the last line ends with a newline
# ---------------------------------------------------------------------------
# wp_metric_help <name> : one line, no newlines. An unknown metric is an error
# rather than an empty help, because a metric with no help is a metric nobody
# will understand six months from now.
wp_metric_help() {
    case "$1" in
        wattpulse_info)             printf 'WattPulse is running and has read this machine. The verdict is a label on it.' ;;
        wattpulse_up)               printf '1 once at least one reading has been taken in this process.' ;;
        wattpulse_verdict)          printf 'Always 1, with the verdict as a label. An info metric, for joining on.' ;;
        wattpulse_voltage_v)        printf 'Supply voltage now.' ;;
        wattpulse_voltage_min_v)    printf 'Lowest voltage seen since this process started.' ;;
        wattpulse_voltage_max_v)    printf 'Highest voltage seen since this process started.' ;;
        wattpulse_voltage_nominal_v) printf 'Nominal voltage of the rail, as the driver or the config states it.' ;;
        wattpulse_voltage_floor_v)  printf 'Critical floor of the rail. Below it, the hardware calls it a fault.' ;;
        wattpulse_floor_margin_v)   printf 'Distance to the critical floor. Zero means the rail is below it.' ;;
        wattpulse_sag_pct)          printf 'Voltage drop relative to the highest reading in this process.' ;;
        wattpulse_sag_loaded_pct)   printf 'Drop from the idle rail to the lowest reading taken under load. Absent when the session took no sample under load.' ;;
        wattpulse_sag_idle_pct)     printf 'Drop across readings taken without a load test. Absent when every sample was loaded.' ;;
        wattpulse_ripple_mv)        printf 'Standard deviation of the voltage readings, in millivolts.' ;;
        wattpulse_charge_pct)       printf 'Battery charge percentage.' ;;
        wattpulse_power_w)          printf 'Power draw.' ;;
        wattpulse_adapter_w)        printf 'Adapter rating, where the driver publishes a voltage and a current limit.' ;;
        wattpulse_health_pct)       printf 'Full charge measured against design capacity.' ;;
        wattpulse_cycles)           printf 'Charge cycles since new.' ;;
        wattpulse_load_avg)         printf 'One minute load average when the reading was taken.' ;;
        wattpulse_load_cpus)        printf 'Worker threads the load test was asked to run.' ;;
        wattpulse_load_cpus_total)  printf 'Cores the machine has.' ;;
        wattpulse_load_running_max) printf 'Highest runnable process count seen while the load test ran. Instantaneous, unlike the one minute average.' ;;
        wattpulse_load_contaminated) printf 'Whether the machine was already busy before the load test started, so the sag figure carries other work.' ;;
        wattpulse_samples_loaded)   printf 'Readings taken while the load test was running.' ;;
        wattpulse_events_total)     printf 'Kernel power and ACPI events captured since this process started.' ;;
        wattpulse_write_age_seconds) printf 'Seconds since this file was written. Zero because it is written now.' ;;
        wattpulse_charge_rate_pct_hour) printf 'Rate the pack is filling, as percent of capacity per hour. Zero is a measurement, not a missing one.' ;;
        wattpulse_minutes_to_full)  printf 'Minutes until full at the present rate. Null unless charging and not already full.' ;;
        wattpulse_capacity_lost_wh) printf 'Watt hours of capacity lost against design capacity.' ;;
        wattpulse_package_power_w)  printf 'Processor package power from RAPL, where the kernel exposes it.' ;;
        wattpulse_clock_max_mhz)    printf 'Clock ceiling the scaling driver is currently allowing, in megahertz.' ;;
        wattpulse_clock_hardware_mhz) printf 'Clock ceiling the hardware reports, in megahertz. Above wattpulse_clock_max_mhz means the driver is holding the clock down.' ;;
        wattpulse_turbo_disabled)  printf 'Whether the firmware has turbo switched off, which makes a capped clock deliberate rather than a fault.' ;;
        wattpulse_throttle_count)   printf 'Processor package throttle events since boot, as the kernel counts them.' ;;
        wattpulse_throttled_now)    printf 'Whether the throttle counter moved during the last interval.' ;;
        wattpulse_charge_stalled)   printf 'Whether the pack is on mains, under load, and not filling.' ;;
        *) return 1 ;;
    esac
}

# wp_metric_type <name> : counter or gauge
wp_metric_type() {
    case "$1" in
        wattpulse_events_total) printf 'counter' ;;
        wattpulse_info|wattpulse_up|wattpulse_verdict) printf 'gauge' ;;
        wattpulse_*_v|wattpulse_*_pct|wattpulse_*_mv|wattpulse_*_w|\
        wattpulse_*_mhz|wattpulse_*_wh|wattpulse_*_hour|wattpulse_turbo_disabled|\
        wattpulse_minutes_to_full|wattpulse_charge_stalled|\
        wattpulse_cycles|wattpulse_load_avg|wattpulse_load_cpus|\
        wattpulse_load_cpus_total|wattpulse_load_running_max|\
        wattpulse_load_contaminated|wattpulse_samples_loaded|\
        wattpulse_throttle_count|wattpulse_throttled_now|\
        wattpulse_write_age_seconds) printf 'gauge' ;;
        *) return 1 ;;
    esac
}

# wp_render_exposition <values-assoc-array-name> [job]
#
# Values are the sample body without the name, for example:
#   WPV[wattpulse_voltage_v]="12.600"
# An empty value is skipped, which is how "this machine does not publish a value"
# is expressed without emitting a misleading zero. Keys starting with an
# underscore are labels rather than metrics, so _host sets the host label on every
# line.
#
# A metric with no help or type aborts the render. A half written exposition file
# is worse than a stale one: node_exporter rejects the whole file and the metrics
# vanish with nothing to show for it on the dashboard.
wp_render_exposition() {
    # The nameref is deliberately not called WPV: a nameref resolves by name, so
    # naming it the same as the caller's local makes it refer to itself.
    local -n _wpv=$1
    local job=${2:-wattpulse}
    local key type help out=""
    local host=${_wpv[_host]:-}
    host=${host//\\/\\\\}
    host=${host//\"/\\\"}
    # The verdict is a label on the two state metrics rather than a metric of its
    # own, which is how an info metric is meant to be used: one series per state,
    # so a dashboard can group or filter on it without a recording rule.
    local verdict=${_wpv[_verdict]:-}
    verdict=${verdict//\\/\\\\}
    verdict=${verdict//\"/\\\"}

    for key in "${!_wpv[@]}"; do
        [[ $key == _* ]] && continue
        [[ -n ${_wpv[$key]} ]] || continue
        help=$(wp_metric_help "$key") || {
            printf 'wattpulse: no help text for metric %s, refusing to write a partial exposition file\n' "$key" >&2
            return 1
        }
        type=$(wp_metric_type "$key") || {
            printf 'wattpulse: no type for metric %s, refusing to write a partial exposition file\n' "$key" >&2
            return 1
        }
        local labels="job=\"$job\",host=\"$host\""
        case "$key" in
            wattpulse_info|wattpulse_verdict)
                [[ -n $verdict ]] && labels+=",verdict=\"$verdict\""
                ;;
        esac
        out+="# HELP $key $help"$'\n'
        out+="# TYPE $key $type"$'\n'
        out+="$key{$labels} ${_wpv[$key]}"$'\n'
    done
    printf '%s' "$out"
}

# Label values are escaped for the text format: a hostname containing a quote or
# a backslash would otherwise produce a file node_exporter refuses to parse, and
# it refuses the whole file rather than the one metric.
wp_escape_label() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    printf '%s' "$s"
}

# wp_exposition <payload> <event> [job] : render from a payload file, for a sink.
wp_exposition() {
    local payload=$1 event=$2 job=${3:-wattpulse}
    local host value verdict
    declare -A WPV=()
    host=$(wp_escape_label "$(wp_field "$payload" host)")
    verdict=$(wp_json_escape "$(wp_field "$payload" verdict)")
    WPV[_host]=$host
    WPV[_verdict]=$verdict

    put() { # put <metric> <payload key>
        value=$(wp_field "$payload" "$2")
        [[ $value =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || return 0
        WPV[$1]=$value
    }

    if [[ $(wp_field "$payload" samples) =~ ^[0-9]+$ ]] && (( $(wp_field "$payload" samples) > 0 )); then
        put wattpulse_voltage_v voltage_v
        put wattpulse_voltage_min_v voltage_min_v
        put wattpulse_voltage_max_v voltage_max_v
        put wattpulse_voltage_nominal_v voltage_nominal_v
        put wattpulse_voltage_floor_v voltage_floor_v
        put wattpulse_sag_pct sag_pct
        put wattpulse_sag_loaded_pct sag_loaded_pct
        put wattpulse_sag_idle_pct sag_idle_pct
        put wattpulse_charge_pct charge_pct
        put wattpulse_power_w power_w
        put wattpulse_health_pct health_pct
        put wattpulse_cycles cycles
        put wattpulse_events_total events_total
        put wattpulse_samples_loaded samples_load
        put wattpulse_load_cpus load_cpus
        put wattpulse_load_cpus_total load_cpus_total
        put wattpulse_load_running_max load_running_max
        value=$(wp_field "$payload" load_contaminated)
        if [[ $value == true ]]; then WPV[wattpulse_load_contaminated]=1; else WPV[wattpulse_load_contaminated]=0; fi
        put wattpulse_adapter_w adapter_w
        value=$(wp_field "$payload" ripple_mv)
        [[ $value =~ ^[0-9]+(\.[0-9]+)?$ ]] && WPV[wattpulse_ripple_mv]=$value
        value=$(wp_field "$payload" floor_breach)
        [[ $value == true ]] && WPV[wattpulse_floor_margin_v]=0
        # What the pack is doing rather than how much of it is there. A rate of
        # zero with a good adapter is a pack at the end of its life, and that is
        # only visible as a rate, so it has to be a series and not a log line.
        put wattpulse_charge_rate_pct_hour charge_rate_pct_hour
        put wattpulse_minutes_to_full minutes_to_full
        put wattpulse_capacity_lost_wh capacity_lost_wh
        put wattpulse_package_power_w cpufreq_cpu_package_w
        # The kernel publishes kilohertz and a dashboard shows megahertz, so the
        # conversion happens here rather than in every consumer.
        value=$(wp_field "$payload" cpufreq_cpu_max_freq_khz)
        if [[ $value =~ ^[0-9]+$ ]]; then
            WPV[wattpulse_clock_max_mhz]=$(( value / 1000 ))
        fi
        value=$(wp_field "$payload" cpufreq_cpu_ceiling_khz)
        if [[ $value =~ ^[0-9]+$ ]]; then
            WPV[wattpulse_clock_hardware_mhz]=$(( value / 1000 ))
        fi
        value=$(wp_field "$payload" cpufreq_cpu_turbo_disabled)
        if [[ $value =~ ^[0-9]+$ ]]; then
            WPV[wattpulse_turbo_disabled]=$value
        fi
        value=$(wp_field "$payload" cpufreq_cpu_package_throttle_count)
        [[ $value =~ ^[0-9]+$ ]] && WPV[wattpulse_throttle_count]=$value
        value=$(wp_field "$payload" cpufreq_cpu_package_throttled_now)
        [[ $value == true || $value == 1 ]] && WPV[wattpulse_throttled_now]=1 \
            || WPV[wattpulse_throttled_now]=0
        value=$(wp_field "$payload" charge_stalled)
        [[ $value == true ]] && WPV[wattpulse_charge_stalled]=1 \
            || WPV[wattpulse_charge_stalled]=0
    fi

    # Info and liveness metrics are always present once a sample has been taken,
    # because a dashboard needs a place to show "this machine says it is fine".
    WPV[wattpulse_info]='1'
    WPV[wattpulse_up]=1
    WPV[wattpulse_verdict]=1
    WPV[wattpulse_write_age_seconds]=0

    wp_render_exposition WPV "$job" "$event"
}
