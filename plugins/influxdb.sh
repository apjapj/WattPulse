#!/usr/bin/env bash
# WattPulse sink: InfluxDB 2.x line protocol.
#
# Environment:
#   WATTPULSE_INFLUXDB_URL   required, for example http://influx.local:8086
#   WATTPULSE_INFLUXDB_TOKEN required, API token with write permission
#   WATTPULSE_INFLUXDB_ORG   default wattpulse
#   WATTPULSE_INFLUXDB_BUCKET default wattpulse
#   WATTPULSE_INFLUXDB_MEASUREMENT default wattpulse
#   WATTPULSE_INFLUXDB_SAMPLES set to 1 to push every sample, not only events
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/../lib/common.sh"

case "${1:-}" in
    --describe)
        if [[ -n ${WATTPULSE_INFLUXDB_SAMPLES:-} ]]; then
            printf 'session_start sample threshold_breach fault recovered session_end\n'
        else
            printf 'session_start threshold_breach fault recovered session_end\n'
        fi
        exit 0
        ;;
    --check)
        wp_require WATTPULSE_INFLUXDB_URL WATTPULSE_INFLUXDB_TOKEN
        ;;
esac

wp_require WATTPULSE_INFLUXDB_URL WATTPULSE_INFLUXDB_TOKEN
wp_need_cmd curl

payload=${2:?payload path missing}
event=${1:-unknown}
url=${WATTPULSE_INFLUXDB_URL%/}
org=${WATTPULSE_INFLUXDB_ORG:-wattpulse}
bucket=${WATTPULSE_INFLUXDB_BUCKET:-wattpulse}
measurement=${WATTPULSE_INFLUXDB_MEASUREMENT:-wattpulse}

host=$(wp_field "$payload" host)
state=$(wp_field "$payload" state)
verdict=$(wp_field "$payload" verdict)
supply=$(wp_field "$payload" supply)
epoch=$(wp_field "$payload" epoch)
samples=$(wp_field "$payload" samples)
[[ $epoch =~ ^[0-9]+$ ]] || epoch=$(date +%s)

# Tag values may not contain a comma, an equals sign, a space or a newline. The
# last one splits a record in two and is the reason this is a shared helper rather
# than three substitutions written here.
sanitise() { wp_tag_value "$1"; }

# Fields are accumulated in a variable rather than printed, so they end up in
# the request body instead of on this sink's stdout.
FIELDS=""
add_field() {
    local key=$1 value
    value=$(wp_field "$payload" "$key")
    [[ $value =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || return 0
    FIELDS+=",${key}=${value}"
}

if [[ $samples =~ ^[0-9]+$ ]] && (( samples > 0 )); then
    for key in voltage_v voltage_min_v voltage_max_v sag_pct sag_loaded_pct sag_idle_pct \
               charge_pct charge_min_pct charge_max_pct current_a power_w health_pct \
               events_total samples samples_load duration_s; do
        add_field "$key"
    done
fi

line="${measurement},host=$(sanitise "$host")"
[[ $state != null && -n $state ]] && line+=",state=$(sanitise "$state")"
[[ $verdict != null && -n $verdict ]] && line+=",verdict=$(sanitise "$verdict")"
[[ $supply != null && -n $supply ]] && line+=",supply=$(sanitise "$supply")"
line+=" event=\"$(sanitise "$event")\"${FIELDS} $(( epoch * 1000000000 ))"

url="$url/api/v2/write?org=$(printf '%s' "$org" | sed 's/ /%20/g')&bucket=$(printf '%s' "$bucket" | sed 's/ /%20/g')&precision=ns"

args=(-sS --fail-with-body --max-time "${WATTPULSE_HTTP_TIMEOUT:-10}"
    -H "Authorization: Token $WATTPULSE_INFLUXDB_TOKEN"
    -H 'Content-Type: text/plain; charset=utf-8'
    --data-binary "$line")
extra=""
while IFS= read -r -d '' extra; do
    args+=("$extra")
done < <(wp_curl_opts)
curl "${args[@]}" "$url"