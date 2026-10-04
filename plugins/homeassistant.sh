#!/usr/bin/env bash
# WattPulse sink: Home Assistant state API.
#
# Environment:
#   WATTPULSE_HOMEASSISTANT_URL   required, for example http://homeassistant.local:8123
#   WATTPULSE_HOMEASSISTANT_TOKEN required, long lived access token
#   WATTPULSE_HOMEASSISTANT_ENTITY default sensor.wattpulse
#   WATTPULSE_HOMEASSISTANT_SAMPLES set to 1 to update the entity every sample
#
# The entity state becomes the verdict (healthy, brownout, intermittent), which
# makes it usable as a Home Assistant binary sensor driving an automation.
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/../lib/common.sh"

case "${1:-}" in
    --describe)
        if [[ -n ${WATTPULSE_HOMEASSISTANT_SAMPLES:-} ]]; then
            printf 'session_start sample threshold_breach fault recovered session_end\n'
        else
            printf 'session_start threshold_breach fault recovered session_end\n'
        fi
        exit 0
        ;;
    --check)
        wp_require WATTPULSE_HOMEASSISTANT_URL WATTPULSE_HOMEASSISTANT_TOKEN
        ;;
esac

wp_require WATTPULSE_HOMEASSISTANT_URL WATTPULSE_HOMEASSISTANT_TOKEN

payload=${2:?payload path missing}
event=${1:-unknown}
entity=${WATTPULSE_HOMEASSISTANT_ENTITY:-sensor.wattpulse}
base=${WATTPULSE_HOMEASSISTANT_URL%/}

verdict=$(wp_field "$payload" verdict)
if [[ $event == session_start ]]; then
    state="starting"
else
    state=${verdict:-unknown}
    state=${state,,}
fi

attrs="\"friendly_name\":\"WattPulse\",\"event\":\"$event\",\"host\":\"$(wp_field "$payload" host)\""
for key in voltage_v sag_pct sag_loaded_pct charge_pct power_w health_pct \
           events_total voltage_nominal_v voltage_floor_v duration_s; do
    value=$(wp_field "$payload" "$key")
    [[ $value == null || -z $value ]] && continue
    attrs+=",\"$key\":$value"
done

body="{\"state\":\"$(wp_json_escape "$state")\",\"attributes\":{$attrs}}"
tmp=$(mktemp "${TMPDIR:-/tmp}/wattpulse-ha.XXXXXX") || wp_die "cannot create a temporary file"
trap 'rm -f "$tmp"' EXIT
printf '%s' "$body" > "$tmp"

wp_post_json "$base/api/states/$entity" "$tmp" "Bearer $WATTPULSE_HOMEASSISTANT_TOKEN"
