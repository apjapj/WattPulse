#!/usr/bin/env bash
# WattPulse sink: Prometheus Pushgateway, for Grafana and friends.
#
# Environment:
#   WATTPULSE_PUSHGATEWAY_URL required, for example http://pushgateway:9091
#   WATTPULSE_PUSHGATEWAY_JOB  default wattpulse
#   WATTPULSE_PUSHGATEWAY_SAMPLES set to 1 to push every sample
#
# Every numeric field of the payload becomes wattpulse_<key> in the exposition
# format, so a Grafana dashboard can graph sag_pct, voltage_v and health_pct
# without any recording rules.
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/../lib/common.sh"

case "${1:-}" in
    --describe)
        if [[ -n ${WATTPULSE_PUSHGATEWAY_SAMPLES:-} ]]; then
            printf 'session_start sample threshold_breach fault recovered session_end\n'
        else
            printf 'session_start threshold_breach fault recovered session_end\n'
        fi
        exit 0
        ;;
    --check) wp_require WATTPULSE_PUSHGATEWAY_URL ;;
esac

wp_require WATTPULSE_PUSHGATEWAY_URL
wp_need_cmd curl

payload=${2:?payload path missing}
event=${1:-unknown}
job=${WATTPULSE_PUSHGATEWAY_JOB:-wattpulse}
instance=$(wp_field "$payload" host)
samples=$(wp_field "$payload" samples)
base=${WATTPULSE_PUSHGATEWAY_URL%/}

body="wattpulse_info{job=\"$job\",host=\"$instance\",verdict=\"$(wp_field "$payload" verdict)\"} 1"
# session_start arrives before the first reading, so pushing zeros here would
# draw a flat line at zero on every dashboard.
if [[ $samples =~ ^[0-9]+$ ]] && (( samples > 0 )); then
    for key in voltage_v voltage_min_v voltage_max_v sag_pct sag_loaded_pct sag_idle_pct \
               charge_pct current_a power_w health_pct events_total samples; do
        value=$(wp_field "$payload" "$key")
        [[ $value =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || continue
        body+=$'\n'"wattpulse_$key{job=\"$job\",host=\"$instance\"} $value"
    done
fi
body+=$'\n'"wattpulse_event_info{job=\"$job\",host=\"$instance\",event=\"$event\"} 1"

args=(-sS --fail-with-body --max-time "${WATTPULSE_HTTP_TIMEOUT:-10}"
    -H 'Content-Type: text/plain; version=0.0.4'
    --data-binary "$body")
[[ -n ${WATTPULSE_PUSHGATEWAY_AUTH:-} ]] && args+=(-H "Authorization: ${WATTPULSE_PUSHGATEWAY_AUTH}")
extra=""
while IFS= read -r -d '' extra; do
    args+=("$extra")
done < <(wp_curl_opts)
curl "${args[@]}" "$base/metrics/job/$job"
