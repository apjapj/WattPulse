#!/usr/bin/env bash
# WattPulse sink: MQTT, for Home Assistant MQTT discovery, Node-RED and friends.
#
# Environment:
#   WATTPULSE_MQTT_HOST    required, broker host
#   WATTPULSE_MQTT_PORT    default 1883
#   WATTPULSE_MQTT_TOPIC   default wattpulse/<host>
#   WATTPULSE_MQTT_USER    optional
#   WATTPULSE_MQTT_PASS    optional
#   WATTPULSE_MQTT_RETAIN  set to 1 to retain the state messages (1 by default)
#   WATTPULSE_MQTT_SAMPLES set to 1 to publish every sample
#   WATTPULSE_MQTT_DISCOVER set to 1 to publish Home Assistant discovery config,
#                          1 by default. Set 0 for a plain MQTT setup.
#   WATTPULSE_MQTT_PREFIX  discovery topic prefix, default homeassistant
#   WATTPULSE_MQTT_EXPIRE_AFTER  seconds after which Home Assistant marks every
#                          entity unavailable if nothing has been published.
#                          Unset by default. This is how a machine that stopped
#                          reporting is noticed: a will is not, see below.
#
# Requires mosquitto_pub.
#
# Five topics per event, plus one per entity when discovery is on:
#
#   <topic>/state            one JSON object with every value. This is what
#                            Home Assistant sensors and automations read
#   <topic>/verdict          one word, the verdict in lower case, for a script
#   <topic>/event            the event name
#   <topic>/payload          the full JSON payload, for anything that wants detail
#   <topic>/availability     online
#
# With discovery on, each host appears in Home Assistant as one device with a
# sensor per measurement, no YAML and no restart. Availability is not a dead
# machine detector: mosquitto_pub disconnects cleanly, so the last will never
# fires. Watch for missing updates instead, see docs/HOMEASSISTANT.md.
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
# The host is part of the topic, so it has to survive being one: a slash in it
# would add a level and a newline would end the topic outright.
topic=${WATTPULSE_MQTT_TOPIC:-wattpulse/$(wp_topic_segment "${host:-unknown}")}
retain=${WATTPULSE_MQTT_RETAIN:-1}
discover=${WATTPULSE_MQTT_DISCOVER:-1}
disc_prefix=${WATTPULSE_MQTT_PREFIX:-homeassistant}
expire=""
if [[ ${WATTPULSE_MQTT_EXPIRE_AFTER:-} =~ ^[0-9]+$ ]] && (( WATTPULSE_MQTT_EXPIRE_AFTER > 0 )); then
    expire=",\"expire_after\":$WATTPULSE_MQTT_EXPIRE_AFTER"
fi

args=(-h "$WATTPULSE_MQTT_HOST" -p "$port" -q 1)
[[ -n ${WATTPULSE_MQTT_USER:-} ]] && args+=(-u "$WATTPULSE_MQTT_USER" -P "${WATTPULSE_MQTT_PASS:-}")
# Retain is a per publish flag, not part of the base argument list. It used to be
# appended there and the will registration sliced the last element off to drop
# "-r", which deleted the value of "-q" whenever retain was off and made the
# registration fail silently.
retain_arg=(-r)
[[ $retain == 0 ]] && retain_arg=(-R)

verdict=$(wp_field "$payload" verdict)
state=${verdict:-unknown}
state=${state,,}

pub() { # pub <topic> <message>
    mosquitto_pub "${args[@]}" "${retain_arg[@]}" -t "$1" -m "$2"
}

# ---------------------------------------------------------------------------
# Home Assistant discovery.
#
# One sensor per measurement, each with its own unit, icon and state class, so the
# HA history database records them properly and the energy dashboard can use them.
# The discovery payload is a JSON object per entity on a topic Home Assistant
# polls; retained, so it survives a broker restart.
# ---------------------------------------------------------------------------
publish_discovery() {
    [[ $discover != 0 ]] || return 0

    local base="wattpulse_${host//[^a-zA-Z0-9_-]/_}"
    local unique
    unique=$(printf '%s' "$host" | md5sum 2>/dev/null | cut -c1-8)
    [[ -n $unique ]] || unique=${host//[^a-zA-Z0-9_-]/_}
    local dev_id="wattpulse_${unique}"

    # One combined state message carries every value, so each entity is a cheap
    # lookup in Home Assistant's template rather than its own topic.
    #
    # The pairs are "state_key:payload_key" rather than stripping a prefix: the
    # payload names things in engineering units (voltage_v, sag_pct) and the
    # state keys are Home Assistant's, so guessing one from the other is how
    # half the entities end up empty.
    local -a pairs=(
        "voltage:voltage_v"
        "voltage_min:voltage_min_v"
        "sag:sag_pct"
        "sag_loaded:sag_loaded_pct"
        "sag_idle:sag_idle_pct"
        "health:health_pct"
        "cycles:cycles"
        "power:power_w"
        "charge:charge_pct"
        "events:events_total"
        "floor:voltage_floor_v"
        "adapter:adapter_w"
    )
    # Text values keep the state_ prefix too, so every value_template in the
    # discovery payloads below can use the same {{ value_json.state_* }} shape.
    local -a texts=(
        "state_reason:verdict_reason"
        "state_cause:verdict_cause"
        "state_supply:supply"
        "state_name:state"
    )

    local state_json='{' suffix value first=1 pair
    for pair in "${pairs[@]}"; do
        suffix=state_${pair%%:*}
        value=$(wp_field "$payload" "${pair##*:}")
        [[ -n $value && $value != null ]] || continue
        if (( first )); then first=0; else state_json+=','; fi
        state_json+="\"$suffix\":$value"
    done
    for pair in "${texts[@]}"; do
        suffix=${pair%%:*}
        value=$(wp_field "$payload" "${pair##*:}")
        [[ -n $value && $value != null ]] || continue
        if (( first )); then first=0; else state_json+=','; fi
        state_json+="\"$suffix\":\"$(wp_json_escape "$value")\""
    done
    if (( first )); then first=0; fi
    state_json+=",\"state\":\"$(wp_json_escape "$state")\""

    # binary sensor value for problems, the thing automations trigger on
    # A string, because a JSON boolean is rendered by a template as True, which
    # is not the payload_on a binary sensor was told to expect, and the sensor
    # would then never leave unknown.
    # Only a verdict of a fault is a problem. UNKNOWN is what a session reports
    # before its first sample, and must not raise one.
    local problem=OFF
    [[ $verdict == BROWNOUT || $verdict == INTERMITTENT ]] && problem=ON
    state_json+=",\"state_problem\":\"$problem\""
    state_json+='}'

    ha_sensor() { # ha_sensor <suffix> <name> <unit> <icon> <state_class> [requires] [device_class]
        local suffix=$1 name=$2 unit=$3 icon=$4 sclass=$5 requires=${6:-} dclass=${7:-}
        # An entity whose value never arrives is an entity that sits at unknown
        # forever, so a value we know can be absent is not published at all.
        if [[ -n $requires ]]; then
            local v; v=$(wp_field "$payload" "$requires")
            [[ -n $v && $v != null ]] || return 0
        fi
        local cfg="\"name\":\"$name\",\"unique_id\":\"${dev_id}_${suffix}\""
        cfg+=",\"state_topic\":\"$topic/state\""
        cfg+=",\"value_template\":\"{{ value_json.state_${suffix} }}\""
        cfg+="$expire"
        cfg+=",\"availability_topic\":\"$topic/availability\""
        cfg+=",\"payload_available\":\"online\",\"payload_not_available\":\"offline\""
        cfg+=",\"device\":{\"identifiers\":[\"$dev_id\"],\"name\":\"WattPulse $host\",\"manufacturer\":\"WattPulse\",\"model\":\"power monitor\",\"sw_version\":\"$(wp_field "$payload" version)\"}"
        [[ -n $unit ]] && cfg+=",\"unit_of_measurement\":\"$unit\""
        [[ -n $icon ]] && cfg+=",\"icon\":\"$icon\""
        [[ -n $sclass ]] && cfg+=",\"state_class\":\"$sclass\""
        [[ -n $dclass ]] && cfg+=",\"device_class\":\"$dclass\""
        pub "$disc_prefix/sensor/${base}_${suffix}/config" "{$cfg}"
    }

    ha_sensor voltage    "Supply voltage"    "V"    "mdi:flash"        measurement "" voltage
    ha_sensor sag        "Sag"               "%"    "mdi:chart-bell-curve" measurement
    ha_sensor sag_loaded "Sag under load"    "%"    "mdi:weight"       measurement
    ha_sensor health     "Battery capacity"  "%"    "mdi:battery"      measurement
    ha_sensor cycles     "Charge cycles"     ""     "mdi:battery-sync"  measurement
    ha_sensor power      "Power draw"        "W"    "mdi:flash-outline" measurement "" power
    ha_sensor charge     "Charge"            "%"    "mdi:battery-charging" measurement "" battery
    ha_sensor events     "Power events"      ""     "mdi:alert"        measurement
    ha_sensor adapter    "Adapter rating"    "W"    "mdi:power-plug"   measurement adapter_w

    # binary sensor: the one an automation watches
    pub "$disc_prefix/binary_sensor/${base}_problem/config" \
        "{\"name\":\"Power problem\",\"unique_id\":\"${dev_id}_problem\",\"state_topic\":\"$topic/state\",\"value_template\":\"{{ value_json.state_problem }}\",\"payload_on\":\"ON\",\"payload_off\":\"OFF\",\"device_class\":\"problem\",\"availability_topic\":\"$topic/availability\",\"payload_available\":\"online\",\"payload_not_available\":\"offline\"$expire,\"device\":{\"identifiers\":[\"$dev_id\"],\"name\":\"WattPulse $host\",\"manufacturer\":\"WattPulse\",\"model\":\"power monitor\"}}"

    # enum sensor: the verdict, so Home Assistant shows which fault it is
    pub "$disc_prefix/sensor/${base}_verdict/config" \
        "{\"name\":\"Verdict\",\"unique_id\":\"${dev_id}_verdict\",\"state_topic\":\"$topic/state\",\"value_template\":\"{{ value_json.state }}\",\"device_class\":\"enum\",\"options\":[\"healthy\",\"brownout\",\"intermittent\",\"unknown\"],\"icon\":\"mdi:stethoscope\",\"availability_topic\":\"$topic/availability\",\"payload_available\":\"online\",\"payload_not_available\":\"offline\"$expire,\"device\":{\"identifiers\":[\"$dev_id\"],\"name\":\"WattPulse $host\",\"manufacturer\":\"WattPulse\",\"model\":\"power monitor\"}}"

    # last event, useful for automations that react to what changed
    pub "$disc_prefix/sensor/${base}_last_event/config" \
        "{\"name\":\"Last event\",\"unique_id\":\"${dev_id}_last_event\",\"state_topic\":\"$topic/state\",\"value_template\":\"{{ value_json.state_reason }}\",\"icon\":\"mdi:message-alert\",\"availability_topic\":\"$topic/availability\",\"payload_available\":\"online\",\"payload_not_available\":\"offline\"$expire,\"device\":{\"identifiers\":[\"$dev_id\"],\"name\":\"WattPulse $host\",\"manufacturer\":\"WattPulse\",\"model\":\"power monitor\"}}"

    # The last will is what makes a dead machine show as unavailable rather than
    # frozen at its last healthy value. Registered once, and retained like the
    # state, or a subscriber that connects after the machine dies still reads
    # "online" from the broker.
    local -a will_retain=()
    (( retain != 0 )) && will_retain=(--will-retain)
    mosquitto_pub "${args[@]}" "${retain_arg[@]}" \
        -t "$topic/availability" -m offline \
        --will-topic "$topic/availability" --will-payload offline \
        --will-qos 1 "${will_retain[@]}" 2>/dev/null || true

    STATE_JSON=$state_json
    return 0
}

STATE_JSON=""
publish_discovery
[[ -n $STATE_JSON ]] && state_json=$STATE_JSON || state_json=$(printf '{"state":"%s"}' "$state")

# Home Assistant reads the JSON state; a plain subscriber gets the word on
# <topic>/verdict so a shell script or an ESPHome node does not have to parse.
pub "$topic/availability" "online"
pub "$topic/state" "$state_json"
pub "$topic/verdict" "$state"
pub "$topic/event" "$event"
pub "$topic/payload" "$(tr -d '\n' < "$payload")"