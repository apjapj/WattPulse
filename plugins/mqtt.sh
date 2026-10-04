#!/usr/bin/env bash
# WattPulse sink: MQTT, for Home Assistant MQTT discovery, Node-RED and friends.
#
# Environment:
#   WATTPULSE_MQTT_HOST    required, broker host
#   WATTPULSE_MQTT_PORT    default 1883
#   WATTPULSE_MQTT_TOPIC   default wattpulse/<host>
#   WATTPULSE_MQTT_USER    optional
#   WATTPULSE_MQTT_PASS    optional
#   WATTPULSE_MQTT_RETAIN  set to 1 to retain the retained state message
#   WATTPULSE_MQTT_SAMPLES set to 1 to publish every sample
#
# Requires mosquitto_pub. The JSON payload is published on <topic>/payload and
# a single word state on <topic>/state, which is what MQTT discovery expects.
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/../lib/common.sh"

case "${1:-}" in
    --describe)
        if [[ -n ${WATTPULSE_MQTT_SAMPLES:-} ]]; then
            printf 'session_start sample threshold_breach fault recovered session_end\n'
        else
            printf 'session_start threshold_breach fault recovered session_end\n'
        fi
        exit 0
        ;;
    --check)
        wp_require WATTPULSE_MQTT_HOST
        wp_need_cmd mosquitto_pub
        ;;
esac

wp_require WATTPULSE_MQTT_HOST
wp_need_cmd mosquitto_pub

payload=${2:?payload path missing}
event=${1:-unknown}
port=${WATTPULSE_MQTT_PORT:-1883}
host=$(wp_field "$payload" host)
topic=${WATTPULSE_MQTT_TOPIC:-wattpulse/${host:-unknown}}

args=(-h "$WATTPULSE_MQTT_HOST" -p "$port" -q 1)
[[ -n ${WATTPULSE_MQTT_USER:-} ]] && args+=(-u "$WATTPULSE_MQTT_USER" -P "${WATTPULSE_MQTT_PASS:-}")
[[ -n ${WATTPULSE_MQTT_RETAIN:-} ]] && args+=(-r)

verdict=$(wp_field "$payload" verdict)
state=${verdict:-unknown}
state=${state,,}

mosquitto_pub "${args[@]}" -t "$topic/state" -m "$state"
mosquitto_pub "${args[@]}" -t "$topic/event" -m "$event"
mosquitto_pub "${args[@]}" -t "$topic/payload" -m "$(tr -d '\n' < "$payload")"
