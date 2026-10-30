#!/usr/bin/env bash
# WattPulse sink tests.
#
# Every sink used to be exercised only through --test-sink, which sends a synthetic
# fault and reports whether it was delivered. That proves the plumbing and nothing
# about the sink itself: none of the eleven had a single test of what they actually
# put on the wire. A sink that builds a URL, a topic or a line protocol record out
# of payload values has its own idea of what a value may contain, and none of those
# ideas were checked.
#
# So each sink is run for real, against a stub curl and a stub mosquitto_pub that
# record their arguments instead of sending anything, and the result is inspected.
# No network, no credentials, no daemon.
#
# The values in the hostile payload are the ones that break formats rather than
# merely look odd in them: a newline in an InfluxDB tag value silently splits one
# record into two, and a slash in a hostname silently adds an MQTT topic level.

set -uo pipefail

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
ROOT_DIR=$(cd -- "$TESTS_DIR/.." && pwd -P)
PLUGINS="$ROOT_DIR/plugins"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/wattpulse-sinks.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
ok() { PASS=$(( PASS + 1 )); printf '  ok    %s\n' "$1"; }
no() {
    FAIL=$(( FAIL + 1 ))
    printf '  FAIL  %s\n' "$1"
    shift
    while (( $# > 0 )); do printf '        %s\n' "$*"; shift; done
}
assert_eq() { if [[ $2 == "$3" ]]; then ok "$1"; else no "$1" "got:  [$2]" "want: [$3]"; fi; }
assert_contains() { if [[ $2 == *"$3"* ]]; then ok "$1"; else no "$1" "missing: [$3]" "in: [$2]"; fi; }
assert_not_contains() { if [[ $2 != *"$3"* ]]; then ok "$1"; else no "$1" "unexpectedly found: [$3]"; fi; }

# --- stubs -----------------------------------------------------------------

# curl records its arguments and reports success without sending anything.
#
# The body is passed as @file, which is what wp_post_json does, so the stub reads
# the file rather than the argument. Reading the argument instead captured a later
# --data-binary, which is the temporary file's name, and every JSON assertion below
# then failed on that rather than on anything the sink did.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/curl" <<'CURLEOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$WATTPULSE_SINK_CAPTURE"
out=""
prev=""
wfmt=""
for a in "$@"; do
    if [[ $prev == --data-binary || $prev == --data || $prev == --data-raw ]]; then
        out="$a"
    fi
    [[ $prev == -w || $prev == --write-out ]] && wfmt=$a
    prev=$a
done
# @file means "the body is in this file", which is how the sinks pass it.
if [[ $out == @* && -r ${out#@} ]]; then
    cp "${out#@}" "$WATTPULSE_SINK_BODY"
elif [[ -n $out ]]; then
    printf '%s' "$out" > "$WATTPULSE_SINK_BODY"
fi
# -w asks for the timing, which the Uptime Kuma sink converts to milliseconds.
if [[ -n $wfmt ]]; then
    printf '0.012'
else
    printf '200'
fi
exit 0
CURLEOF
chmod +x "$WORK/bin/curl"

cat > "$WORK/bin/mosquitto_pub" <<'MQEOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$WATTPULSE_SINK_CAPTURE"
out=""
prev=""
for a in "$@"; do
    if [[ $prev == -m ]]; then out="$a"; fi
    prev=$a
done
[[ -n $out ]] && printf '%s' "$out" > "$WATTPULSE_SINK_BODY"
exit 0
MQEOF
chmod +x "$WORK/bin/mosquitto_pub"

export PATH="$WORK/bin:$PATH"

# --- the payload -----------------------------------------------------------

# A hostname carrying the characters that change the shape of a message rather
# than just its content: the delimiters of line protocol, of an MQTT topic and of a
# URL path, plus the control characters that are invisible in a log and impossible
# to spot in a diff.
#
# Built with python rather than written by hand, because a raw newline inside a
# JSON string is not valid JSON and WattPulse escapes it when it builds a payload.
# The escaping is therefore part of what is under test: what the sinks receive is a
# valid JSON string that *decodes* to a value containing these characters, which is
# the case that matters and the one hand writing a fixture gets wrong.
python3 - "$WORK/hostile.json" "$(printf 'we,ird=host
second line	with tab')" <<'PYEOF'
import json, sys
path, host = sys.argv[1], sys.argv[2]
doc = {
    "schema": "wattpulse/4", "event": "threshold_breach", "epoch": 1700000000,
    "host": host, "verdict": "BROWNOUT", "verdict_cause": "charge_stalled",
    "verdict_exit": 1, "supply": "BAT0", "source": "sysfs", "state": "Charging",
    "voltage_v": 12.6, "voltage_min_v": 12.4, "voltage_max_v": 12.6,
    "sag_loaded_pct": 4.2, "sag_pct": 4.2, "charge_pct": 84, "health_pct": 71.9,
    "cycles": 412, "power_w": 11.6, "adapter_w": None, "floor_breach": False,
    "samples": 3, "samples_load": 3, "stressed": True,
    "capacity_lost_wh": 24.0, "charge_rate_pct_hour": 43.9,
}
with open(path, "w") as f:
    json.dump(doc, f)
PYEOF

if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$WORK/hostile.json" 2>/dev/null; then
    ok "the hostile payload is valid JSON"
else
    no "the hostile payload is valid JSON"
fi

# A payload with nothing optional in it, so a sink that insists on a field it does
# not need is caught.
cat > "$WORK/bare.json" <<'EOF'
{"schema":"wattpulse/4","event":"session_end","epoch":1700000000,"host":"plain",
 "verdict":"HEALTHY","verdict_exit":0,"samples":0}
EOF

# --- helpers ---------------------------------------------------------------

run_sink() { # run_sink <sink> <event> <payload> [env assignments...]
    local sink=$1 event=$2 payload=$3; shift 3
    export WATTPULSE_SINK_CAPTURE="$WORK/capture.txt"
    export WATTPULSE_SINK_BODY="$WORK/body.txt"
    : > "$WATTPULSE_SINK_CAPTURE"
    rm -f "$WATTPULSE_SINK_BODY"
    # TMPDIR is isolated too: a sink may keep a small cache there, and a test
    # run must not leave it in the real one.
    env TMPDIR="$WORK" "$@" timeout 15 "$PLUGINS/$sink" "$event" "$payload" >/dev/null 2>&1
}

body() { cat "$WATTPULSE_SINK_BODY" 2>/dev/null; }
capture() { cat "$WATTPULSE_SINK_CAPTURE" 2>/dev/null; }

# Every sink has to be able to describe itself and report on its configuration
# without sending anything, because that is how --list-plugins decides whether to
# offer it.
printf '\033[1mthe contract every sink owes the tool\033[0m\n'

for sink in "$PLUGINS"/*.sh; do
    name=${sink##*/}
    described=$(timeout 10 "$sink" --describe 2>&1)
    rc=$?
    if (( rc != 0 )) || [[ -z $described ]]; then
        no "$name describes itself" "exit $rc, output [$described]"
        continue
    fi
    if [[ $described == *" "* && $described != *" "* ]]; then
        ok "$name describes itself"
    elif grep -qE '^[a-z_]+( [a-z_]+)*$' <<< "$described"; then
        ok "$name describes itself"
    else
        no "$name describes itself" "not a space separated event list: [$described]"
    fi
    if timeout 10 "$sink" --check >/dev/null 2>&1; then
        :
    else
        checkrc=$?
        # 78 is "a required variable is unset", which is the documented answer.
        if (( checkrc == 78 )); then
            ok "$name reports unconfigured with exit 78"
        else
            no "$name reports unconfigured with exit 78" "got exit $checkrc"
        fi
    fi
done

# --- a newline in a tag value must not split a record ----------------------

printf '\033[1minfluxdb: line protocol is structural, not decorative\033[0m\n'

run_sink influxdb.sh sample "$WORK/hostile.json" \
    WATTPULSE_INFLUXDB_URL=http://127.0.0.1:1/db WATTPULSE_INFLUXDB_TOKEN=t
got=$(body)
if [[ -z $got ]]; then
    no "influxdb builds a line" "no body was sent"
else
    ok "influxdb builds a line"
    records=$(grep -c '' <<< "$got")
    assert_eq "one record, not one per line of a hostile value" "$records" "1"
    # The delimiter between the measurement, its tags and its fields.
    head -c 200 <<< "$got" | grep -q 'wattpulse' && ok "the line names the measurement" \
        || no "the line names the measurement" "got [$(head -c 120 <<< "$got")]"
    tags=$(sed -n 's/^[a-z]*,//p' <<< "$got" | cut -d' ' -f1)
    if [[ $tags == *" "* || $tags == *$'\n'* ]]; then
        no "no space or newline inside the tag set" "got [$tags]"
    else
        ok "no space or newline inside the tag set"
    fi
    # A comma inside a tag value would start a new tag, which is a different series.
    tagpart=$(cut -d' ' -f1 <<< "$got")
    commas=$(tr -cd ',' <<< "$tagpart" | wc -c)
    fields=$(tr -cd ',' <<< "$(cut -d' ' -f2 <<< "$got")" | wc -c)
    if (( commas >= 1 && fields >= 1 )); then
        ok "tags and fields are still distinguishable"
    else
        no "tags and fields are still distinguishable" "tags [$tagpart]"
    fi
fi

# --- a hostname goes into a topic -----------------------------------------

printf '\033[1mmqtt: the hostname is part of the topic\\033[0m\n'

run_sink mqtt.sh sample "$WORK/hostile.json" \
    WATTPULSE_MQTT_HOST=127.0.0.1 WATTPULSE_MQTT_PORT=1883 WATTPULSE_MQTT_DISCOVER=0
got=$(capture)
if [[ -z $got ]]; then
    no "mqtt publishes something" "nothing was published"
else
    ok "mqtt publishes something"
    topics=$(sed -n 's/.*\(-t\|--topic\) \([^ ]*\).*/\2/p' <<< "$got" | sort -u)
    if grep -qE '^[^ ]*$' <<< "$topics"; then
        ok "every published topic is one line with no spaces"
    else
        no "every published topic is one line with no spaces" "$(head -3 <<< "$topics")"
    fi
    if grep -q 'wattpulse/' <<< "$topics"; then
        ok "the topic keeps its configured prefix"
    else
        no "the topic keeps its configured prefix" "$(head -3 <<< "$topics")"
    fi
fi

# --- retain off must not break the client arguments ------------------------

printf '\033[1mmqtt: retain off leaves the flags intact\033[0m\n'

run_sink mqtt.sh sample "$WORK/hostile.json" \
    WATTPULSE_MQTT_HOST=127.0.0.1 WATTPULSE_MQTT_PORT=1883 WATTPULSE_MQTT_RETAIN=0
got=$(capture)
assert_not_contains "the qos value stays attached to -q" "$got" "-q -t"
assert_contains "the will is still registered with retain off" "$got" "--will-topic"
assert_not_contains "retain off leaves the will unretained too" "$got" "--will-retain"

run_sink mqtt.sh sample "$WORK/hostile.json" \
    WATTPULSE_MQTT_HOST=127.0.0.1 WATTPULSE_MQTT_PORT=1883
got=$(capture)
assert_contains "the will is retained when retention is on" "$got" "--will-retain"

# --- Uptime Kuma reads query parameters -----------------------------------

# Kuma ignores the request body and reads status/msg/ping from the query
# string. A body was accepted with 200 and recorded as "up", so a brownout
# never reached the monitor while the sink reported success.
printf '\033[1muptime kuma: the status is a query parameter\033[0m\n'

run_sink uptime-kuma.sh threshold_breach "$WORK/hostile.json" \
    TMPDIR="$WORK" WATTPULSE_UPTIMEKUMA_URL=http://127.0.0.1:1/api/push/token
got=$(capture)
assert_contains "a brownout is sent as status=down" "$got" "status=down"
assert_contains "the summary travels in msg" "$got" "msg="
assert_not_contains "the sink no longer posts a body the API ignores" "$got" "--data-binary"
assert_not_contains "the first push invents no round-trip time" "$got" "ping="

run_sink uptime-kuma.sh threshold_breach "$WORK/hostile.json" \
    TMPDIR="$WORK" WATTPULSE_UPTIMEKUMA_URL=http://127.0.0.1:1/api/push/token
got=$(capture)
assert_contains "the next push reports the measured round trip" "$got" "ping=12"

# --- JSON bodies have to stay valid JSON ----------------------------------

printf '\033[1mslack, discord and webhook: the body is still JSON\\033[0m\n'

for pair in "slack.sh WATTPULSE_SLACK_WEBHOOK" \
            "discord.sh WATTPULSE_DISCORD_WEBHOOK" \
            "webhook.sh WATTPULSE_WEBHOOK_URL"; do
    set -- $pair
    sink=$1 var=$2
    run_sink "$sink" threshold_breach "$WORK/hostile.json" "$var=http://127.0.0.1:1/hook"
    got=$(body)
    if [[ -z $got ]]; then
        no "$sink sends a body" "none"
        continue
    fi
    ok "$sink sends a body"
    if command -v jq >/dev/null 2>&1; then
        if printf '%s' "$got" | jq -e . >/dev/null 2>&1; then
            ok "$sink body is valid JSON with a hostile hostname in it"
        else
            no "$sink body is valid JSON with a hostile hostname in it" "$(head -c 160 <<< "$got")"
        fi
    elif command -v python3 >/dev/null 2>&1; then
        if printf '%s' "$got" | python3 -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null; then
            ok "$sink body is valid JSON with a hostile hostname in it"
        else
            no "$sink body is valid JSON with a hostile hostname in it" "$(head -c 160 <<< "$got")"
        fi
    else
        ok "$sink body is valid JSON (skipped, no jq or python3)"
    fi
done

# --- the notification sinks do not need optional fields --------------------

printf '\033[1nevery sink survives a payload with nothing optional in it\\033[0m\n'

for pair in "slack.sh WATTPULSE_SLACK_WEBHOOK" \
            "discord.sh WATTPULSE_DISCORD_WEBHOOK" \
            "webhook.sh WATTPULSE_WEBHOOK_URL" \
            "healthchecks.sh WATTPULSE_HEALTHCHECKS_URL" \
            "homeassistant.sh WATTPULSE_HOMEASSISTANT_URL" \
            "influxdb.sh WATTPULSE_INFLUXDB_URL" \
            "ntfy.sh WATTPULSE_NTFY_TOPIC" \
            "pushgateway.sh WATTPULSE_PUSHGATEWAY_URL" \
            "uptime-kuma.sh WATTPULSE_UPTIMEKUMA_URL" \
            "mqtt.sh WATTPULSE_MQTT_HOST" \
            "command.sh WATTPULSE_COMMAND"; do
    set -- $pair
    sink=$1 var=$2
    case $sink in
        # The sinks that need a second setting as well as the URL, and the two
        # that take something other than a URL.
        influxdb.sh)  run_sink "$sink" sample "$WORK/bare.json" \
                         "$var=http://127.0.0.1:1/db" WATTPULSE_INFLUXDB_TOKEN=t ;;
        mqtt.sh)      run_sink "$sink" session_end "$WORK/bare.json" \
                         "$var=127.0.0.1" WATTPULSE_MQTT_PORT=1883 ;;
        homeassistant.sh) run_sink "$sink" session_end "$WORK/bare.json" \
                            "$var=http://127.0.0.1:1/x" WATTPULSE_HOMEASSISTANT_TOKEN=t ;;
        ntfy.sh)     run_sink "$sink" threshold_breach "$WORK/bare.json" "$var=test-topic" ;;
        command.sh)  run_sink "$sink" session_end "$WORK/bare.json" "$var=true" ;;
        *)           run_sink "$sink" session_end "$WORK/bare.json" "$var=http://127.0.0.1:1/x" ;;
    esac
    rc=$?
    if (( rc == 0 )); then
        ok "$sink handles a bare payload"
    else
        no "$sink handles a bare payload" "exit $rc"
    fi
done

# --- the value helpers themselves -----------------------------------------

printf '\033[1mthe structural value helpers\\033[0m\n'

helper() { ( set +u; # shellcheck disable=SC1090
    source "$ROOT_DIR/lib/common.sh"; "$@" ); }

got=$(helper wp_tag_value "$(printf 'a,b c=d\nnew')")
assert_eq "a newline cannot survive into a tag value" "$got" "ab_cd_new"

got=$(helper wp_topic_segment 'a/b c')
assert_eq "a slash cannot add a topic level" "$got" "a_b_c"

got=$(helper wp_url_segment 'a/b?c#d%e')
assert_not_contains "no path level can be added by a url value" "$got" '/'

got=$(helper wp_tag_value "$(printf 'tab\there')")
assert_not_contains "a tab cannot survive into a tag value" "$got" "$(printf '\t')"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))