#!/usr/bin/env bash
# WattPulse test suite. No hardware and no root required: every sensor test runs
# against a fixture tree under tests/fixtures through WATTPULSE_SYSFS_ROOT.
#
#   ./tests/run-tests.sh            run everything
#   ./tests/run-tests.sh sensors    run only tests whose name matches "sensors"
#
# Exits non zero if any check fails, so CI can gate on it.

set -uo pipefail

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT_DIR=$(cd -- "$TESTS_DIR/.." && pwd -P)
WP="$ROOT_DIR/wattpulse.sh"
FIXTURES="$TESTS_DIR/fixtures"
FILTER=${1:-}

PASS=0
FAIL=0
SKIP=0

WORK=$(mktemp -d "${TMPDIR:-/tmp}/wattpulse-tests.XXXXXX") || exit 1
cleanup() { chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
pass() { PASS=$(( PASS + 1 )); printf '  ok    %s\n' "$1"; }
fail() {
    FAIL=$(( FAIL + 1 ))
    printf '  FAIL  %s\n' "$1"
    shift
    while (( $# > 0 )); do printf '        %s\n' "$*"; shift; done
}
skip() { SKIP=$(( SKIP + 1 )); printf '  skip  %s (%s)\n' "$1" "$2"; }

assert_eq() { # desc got want
    if [[ $2 == "$3" ]]; then pass "$1"; else fail "$1" "got:  [$2]" "want: [$3]"; fi
}

assert_contains() { # desc haystack needle
    if [[ $2 == *"$3"* ]]; then pass "$1"; else fail "$1" "missing: $3" "in: $(printf '%s' "$2" | head -c 400)"; fi
}

assert_not_contains() {
    if [[ $2 != *"$3"* ]]; then pass "$1"; else fail "$1" "unexpected: $3"; fi
}

assert_exit() { # desc expected actual
    if [[ $3 == "$2" ]]; then pass "$1"; else fail "$1" "expected exit $2, got $3"; fi
}

json_get() { # file key
    if have jq; then
        jq -r --arg k "$2" '.[$k]' "$1"
    elif have python3; then
        python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); v=d.get(sys.argv[2]); print("null" if v is None else v)' "$1" "$2"
    else
        tr ',' '\n' < "$1" | grep -m1 -F "\"$2\":" | sed -e 's/^[^:]*:[[:space:]]*//' -e 's/^"//' -e 's/"$//'
    fi
}

have() { command -v "$1" &>/dev/null; }

json_valid() {
    if have jq; then jq -e . "$1" >/dev/null 2>&1
    elif have python3; then python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$1" 2>/dev/null
    else return 0; fi
}

# wp <fixture> <args...> : run the tool against a fixture tree.
#
# Both roots are pointed at the fixture, or a test would see the real machine's
# hwmon rails even when it means to model a machine with no supply at all.
wp() {
    local fixture=$1; shift
    WATTPULSE_SYSFS_ROOT="$FIXTURES/$fixture/power_supply" \
    WATTPULSE_HWMON_ROOT="$FIXTURES/$fixture/hwmon" \
    WATTPULSE_EVENT_LOG="$WORK/events.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/plugins.log" \
    NO_COLOR=1 "$WP" "$@"
}

test_case() {
    if [[ -n $FILTER && $1 != *"$FILTER"* ]]; then return 1; fi
    bold "$1"
    return 0
}

# ---------------------------------------------------------------------------
test_case "cli: version, help and usage errors" && {
    out=$(wp empty --version)
    assert_eq "--version prints the version" "$out" "v$(bash "$ROOT_DIR/wattpulse.sh" --version | tr -d v)"

    version=$(sed -n 's/^readonly WATTPULSE_VERSION="\(.*\)"$/\1/p' "$WP" | head -1)
    out=$("$WP" --version)
    assert_eq "version matches the VERSION constant" "$out" "v$version"

    out=$("$WP" --help); rc=$?
    assert_exit "--help exits 0" 0 "$rc"
    assert_contains "--help documents the sinks" "$out" "EXTERNAL MONITORING"
    assert_contains "--help documents exit codes" "$out" "EXIT CODES"

    out=$("$WP" --nope 2>&1); rc=$?
    assert_exit "unknown option exits 3" 3 "$rc"
    assert_contains "unknown option is named" "$out" "unknown option"

    out=$("$WP" -t 2>&1); rc=$?
    assert_exit "--timer without a value exits 3" 3 "$rc"

    out=$("$WP" --timer abc 2>&1); rc=$?
    assert_exit "non numeric timer exits 3" 3 "$rc"

    out=$("$WP" --interval 0 2>&1); rc=$?
    assert_exit "zero interval exits 3" 3 "$rc"

    out=$("$WP" --config /nonexistent/wattpulse.conf 2>&1); rc=$?
    assert_exit "missing config file exits 3" 3 "$rc"

    out=$(wp empty --once 2>&1); rc=$?
    assert_exit "no power supply exits 3" 3 "$rc"
    assert_contains "no supply is explained" "$out" "no reader found usable hardware"
    assert_contains "no supply points at doctor" "$out" "--doctor"
}

test_case "cost: what a label and a reading cost to run" && {
    out=$("$WP" --cost --watts 65 --hours 8 --price 0.30); rc=$?
    assert_exit "cost mode exits 0" 0 "$rc"
    assert_contains "the annual energy is shown" "$out" "189.80 kWh/year"
    assert_contains "the annual cost is shown" "$out" "56.94 per year"
    assert_contains "a label value is called a maximum" "$out" "label rating is a maximum"

    # 8 W at 80% efficiency is 10 W at the wall, which is what the meter counts.
    out=$("$WP" --cost --watts 8 --hours 24 --price 0.30 --efficiency 80); rc=$?
    assert_exit "efficiency is accepted" 0 "$rc"
    assert_contains "efficiency changes the wall draw" "$out" "wall draw 10.0 W"
    assert_contains "efficiency changes the energy" "$out" "87.60 kWh/year"
    assert_contains "efficiency changes the cost" "$out" "26.28 per year"

    out=$("$WP" --cost --watts 65 --hours 8 --price 0.30 --json); rc=$?
    assert_exit "cost json exits 0" 0 "$rc"
    got=$(printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["kwh_year"], d["cost_year"], d["source"])' 2>/dev/null)
    assert_eq "cost json carries the numbers and the source" "$got" "189.8 56.94 from --watts (a label rating is a maximum, not a draw)"

    out=$("$WP" --cost --watts 5 2>&1); rc=$?
    assert_exit "a missing price is a usage error" 3 "$rc"
    assert_contains "the missing price is explained" "$out" "no electricity price"

    cat > "$WORK/cost.conf" <<'EOF'
WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH=300
WATTPULSE_CURRENCY=EUR
EOF
    out=$("$WP" --cost --watts 8 --hours 24 -c "$WORK/cost.conf"); rc=$?
    assert_exit "the price can come from the config" 0 "$rc"
    assert_contains "the config price is used" "$out" "21.02 EUR per year"

    out=$("$WP" --cost --watts 65 --hours 25 --price 0.30 2>&1); rc=$?
    assert_exit "more than 24 hours a day is rejected" 3 "$rc"

    out=$("$WP" --cost --watts 65 --hours 8 --price 0.30 --efficiency 0 2>&1); rc=$?
    assert_exit "zero efficiency is rejected" 3 "$rc"

    # The same golden cases the PWA test reads, so the two implementations cannot
    # drift apart without both suites noticing.
    while IFS=$'\t' read -r cw ch cd cp ce ck cc; do
        [[ -z $cw || $cw == \#* ]] && continue
        price=$(printf '%d.%03d' $(( cp / 1000 )) $(( cp % 1000 )))
        args=(--cost --watts "$cw" --hours "$ch" --year-days "$cd" --price "$price" --json)
        if (( ce > 0 )); then
            eff=$(printf '%d.%02d' $(( ce / 100 )) $(( ce % 100 )))
            args+=(--efficiency "$eff")
        fi
        out=$("$WP" "${args[@]}")
        got=$(printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("%.2f %.2f" % (d["kwh_year"], d["cost_year"]))' 2>/dev/null)
        assert_eq "shared case ${cw}W ${ch}h ${cd}d ${cp}m ${ce}bp" "$got" "$ck $cc"
    done < "$ROOT_DIR/tests/cost/cases.tsv"
}

test_case "cli: selftest and doctor" && {
    out=$("$WP" --selftest); rc=$?
    assert_exit "selftest exits 0" 0 "$rc"
    assert_contains "selftest reports success" "$out" "all checks passed"

    out=$(wp macbook --doctor); rc=$?
    assert_exit "doctor exits 0" 0 "$rc"
    assert_contains "doctor lists the battery" "$out" "BAT0"
    assert_contains "doctor reports the nominal voltage" "$out" "nominal voltage:"
    assert_contains "doctor reports sinks" "$out" "sinks found"

    out=$("$WP" --list-plugins)
    assert_contains "list-plugins shows influxdb" "$out" "influxdb"
    assert_contains "list-plugins shows pushgateway" "$out" "pushgateway"
    assert_contains "list-plugins reports missing configuration" "$out" "needs configuration"
}

test_case "output: text log file" && {
    logdir="$WORK/logs"
    mkdir -p "$logdir"
    ( cd "$logdir" && WATTPULSE_SYSFS_ROOT="$FIXTURES/raspberrypi/power_supply" \
        WATTPULSE_EVENT_LOG="$WORK/events.log" NO_COLOR=1 "$WP" -t 2 -i 1 --no-journal -l >/dev/null 2>&1 )
    logs=$(ls "$logdir" 2>/dev/null)
    if [[ -n $logs ]]; then pass "a timestamped log file is written ($logs)"; else fail "a timestamped log file is written" "none found"; fi
    body=$(cat "$logdir"/*.log 2>/dev/null)
    assert_contains "the log records every sample" "$body" "sample volt=4.75V"
    assert_contains "the log includes the summary" "$body" "SESSION SUMMARY"
    assert_contains "the log includes the verdict" "$body" "DIAGNOSIS"
}

test_case "sensors: macbook fixture parsing" && {
    out=$(wp macbook --once 2>/dev/null)
    printf '%s' "$out" > "$WORK/mbp.json"
    assert_eq "voltage is read from sysfs" "$(json_get "$WORK/mbp.json" voltage_v)" "12.600"
    assert_eq "capacity is read from sysfs" "$(json_get "$WORK/mbp.json" charge_pct)" "84"
    assert_eq "state is read from sysfs" "$(json_get "$WORK/mbp.json" state)" "Discharging"
    assert_eq "supply is reported" "$(json_get "$WORK/mbp.json" supply)" "BAT0"
    assert_eq "source is sysfs" "$(json_get "$WORK/mbp.json" source)" "sysfs"
    assert_eq "current is converted from microamps" "$(json_get "$WORK/mbp.json" current_a)" "0.920"
    assert_eq "power is voltage times current" "$(json_get "$WORK/mbp.json" power_w)" "11.592"
    assert_eq "capacity health is full over design" "$(json_get "$WORK/mbp.json" health_pct)" "71.92"
    assert_eq "cycle count is read" "$(json_get "$WORK/mbp.json" cycles)" "412"
    assert_eq "nominal voltage comes from the driver" "$(json_get "$WORK/mbp.json" voltage_nominal_v)" "12.600"
    assert_eq "critical floor comes from voltage_min" "$(json_get "$WORK/mbp.json" voltage_floor_v)" "10.800"
    assert_eq "mains presence is detected" "$(json_get "$WORK/mbp.json" on_ac)" "true"

    out=$(wp macbook --once 2>/dev/null); rc=$?
    assert_exit "worn cells exit 1" 1 "$rc"
    assert_contains "worn cells are reported as a fault" "$out" '"verdict":"BROWNOUT"'
    assert_contains "the reason names capacity" "$out" "capacity degraded"
}

test_case "sensors: raspberry pi USB-C fixture" && {
    out=$(wp raspberrypi --once 2>/dev/null)
    printf '%s' "$out" > "$WORK/pi.json"
    assert_eq "USB-C rail is read" "$(json_get "$WORK/pi.json" voltage_v)" "4.750"
    assert_eq "USB-C nominal is read" "$(json_get "$WORK/pi.json" voltage_nominal_v)" "5.000"
    assert_eq "USB-C floor is read" "$(json_get "$WORK/pi.json" voltage_floor_v)" "4.630"
    assert_eq "charge is absent, not zero" "$(json_get "$WORK/pi.json" charge_pct)" "null"
    assert_eq "healthy rail is healthy" "$(json_get "$WORK/pi.json" verdict)" "HEALTHY"
    out=$(wp raspberrypi --once 2>/dev/null); rc=$?
    assert_exit "healthy USB-C exits 0" 0 "$rc"

    out=$(wp raspberrypi-undervoltage --once 2>/dev/null)
    printf '%s' "$out" > "$WORK/pibad.json"
    assert_eq "under voltage is detected" "$(json_get "$WORK/pibad.json" floor_breach)" "true"
    assert_eq "under voltage is a fault" "$(json_get "$WORK/pibad.json" verdict)" "BROWNOUT"
    assert_eq "under voltage exits 1" "$(json_get "$WORK/pibad.json" verdict_exit)" "1"
}

test_case "sensors: mains only machine" && {
    out=$(wp desktop --once 2>/dev/null)
    printf '%s' "$out" > "$WORK/desktop.json"
    assert_eq "mains rail is read" "$(json_get "$WORK/desktop.json" voltage_v)" "230.000"
    assert_eq "a machine without a battery still works" "$(json_get "$WORK/desktop.json" verdict)" "HEALTHY"
}

test_case "sensors: uevent only driver" && {
    mkdir -p "$WORK/ueventonly/power_supply/BATX"
    printf 'Battery\n' > "$WORK/ueventonly/power_supply/BATX/uevent"
    printf 'POWER_SUPPLY_TYPE=Battery\n' >> "$WORK/ueventonly/power_supply/BATX/uevent"
    printf 'POWER_SUPPLY_VOLTAGE_NOW=12000000\n' >> "$WORK/ueventonly/power_supply/BATX/uevent"
    printf 'POWER_SUPPLY_CAPACITY=55\n' >> "$WORK/ueventonly/power_supply/BATX/uevent"
    printf 'POWER_SUPPLY_STATUS=Full\n' >> "$WORK/ueventonly/power_supply/BATX/uevent"
    out=$(WATTPULSE_SYSFS_ROOT="$WORK/ueventonly/power_supply" NO_COLOR=1 "$WP" --once 2>/dev/null)
    printf '%s' "$out" > "$WORK/uevent.json"
    assert_eq "voltage falls back to uevent" "$(json_get "$WORK/uevent.json" voltage_v)" "12.000"
    assert_eq "capacity falls back to uevent" "$(json_get "$WORK/uevent.json" charge_pct)" "55"
    assert_eq "state falls back to uevent" "$(json_get "$WORK/uevent.json" state)" "Full"
}

test_case "diagnostics: sag detection across a session" && {
    cp -r "$FIXTURES/sag" "$WORK/sag"
    cat > "$WORK/sag.conf" <<EOF
WATTPULSE_SAG_WARN_PCT=5
WATTPULSE_INTERVAL=1
EOF
    # A load has to actually run for the drop to be a loaded sag: the baseline is
    # taken before it starts, the changed rail is read under it.
    mkdir -p "$WORK/fakebin"
    cat > "$WORK/fakebin/stress-ng" <<'EOF'
#!/usr/bin/env bash
exec sleep 300
EOF
    chmod +x "$WORK/fakebin/stress-ng"
    PATH="$WORK/fakebin:$PATH" \
    WATTPULSE_SYSFS_ROOT="$WORK/sag/power_supply" \
    WATTPULSE_EVENT_LOG="$WORK/events.log" NO_COLOR=1 \
        "$WP" -s --stress-secs 6 -t 6 --no-journal --config "$WORK/sag.conf" > "$WORK/sag.out" 2>&1 &
    pid=$!
    sleep 2
    printf '11500000\n' > "$WORK/sag/power_supply/BAT0/voltage_now"
    wait "$pid"; rc=$?
    out=$(cat "$WORK/sag.out")
    assert_exit "sag above the threshold exits 1" 1 "$rc"
    assert_contains "the summary says brownout" "$out" "DIAGNOSIS: BROWNOUT"
    assert_contains "the summary reports the measured sag" "$out" "under load 8.73%"
    # The baseline was read before the load started, so the idle drop is zero and
    # the whole 8.73 points belong to the loaded rail.
    assert_contains "the summary keeps idle and loaded sag apart" "$out" "idle 0.00%   under load 8.73%"
    assert_not_contains "the floor rule does not fire" "$out" "critical floor of 10.80V"
}

test_case "diagnostics: healthy session summary" && {
    out=$(wp macbook -t 2 -i 1 --no-journal 2>&1); rc=$?
    assert_exit "capacity fault still exits 1" 1 "$rc"
    assert_contains "the summary is printed" "$out" "SESSION SUMMARY"
    assert_contains "samples are counted" "$out" "SAMPLES:"
    assert_contains "sag lines are printed" "$out" "SAG:"
    assert_contains "events are listed" "$out" "POWER EVENTS"

    out=$(wp raspberrypi -t 2 -i 1 --no-journal 2>&1); rc=$?
    assert_exit "a healthy session exits 0" 0 "$rc"
    assert_contains "healthy verdict is spelled out" "$out" "DIAGNOSIS: SYSTEM HEALTHY"
}

test_case "output: jsonl stream and report file" && {
    out=$(wp raspberrypi -t 2 -i 1 --no-journal --jsonl "$WORK/stream.jsonl" 2>/dev/null); rc=$?
    assert_exit "jsonl run exits 0" 0 "$rc"
    lines=$(wc -l < "$WORK/stream.jsonl")
    if (( lines >= 2 )); then pass "one JSON object per sample ($lines)"; else fail "one JSON object per sample" "got $lines"; fi
    valid=true
    while IFS= read -r line; do
        printf '%s' "$line" > "$WORK/one.json"
        json_valid "$WORK/one.json" || valid=false
    done < "$WORK/stream.jsonl"
    assert_eq "every jsonl line parses" "true" "$valid"
    printf '%s' "$(head -1 "$WORK/stream.jsonl")" > "$WORK/first.json"
    assert_eq "jsonl lines carry the event name" "$(json_get "$WORK/first.json" event)" "sample"
    assert_eq "jsonl lines carry the schema" "$(json_get "$WORK/first.json" schema)" "wattpulse/4"

    wp raspberrypi -t 2 -i 1 --no-journal -o "$WORK/report.json" >/dev/null 2>&1
    if json_valid "$WORK/report.json"; then pass "report is valid JSON"; else fail "report is valid JSON"; fi
    assert_eq "report carries the session verdict" "$(json_get "$WORK/report.json" verdict)" "HEALTHY"
    assert_eq "report records the duration" "$(json_get "$WORK/report.json" event)" "session_end"
}

test_case "sinks: dispatch, subscription and payload delivery" && {
    mkdir -p "$WORK/sinks"
    cat > "$WORK/sinks/capture" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
case "${1:-}" in
    --describe) printf 'session_start sample session_end\n'; exit 0 ;;
    --check) exit 0 ;;
esac
printf '%s %s\n' "$1" "${2:-}" >> "$WATTPULSE_CAPTURE_LOG"
cp "${2:-/dev/null}" "$WATTPULSE_CAPTURE_DIR/$1.json"
EOF
    chmod +x "$WORK/sinks/capture"
    mkdir -p "$WORK/captured"
    export WATTPULSE_CAPTURE_LOG="$WORK/capture.log" WATTPULSE_CAPTURE_DIR="$WORK/captured"
    wp raspberrypi -t 2 -i 1 --no-journal --plugin-dir "$WORK/sinks" --plugins capture >/dev/null 2>&1
    log=$(cat "$WORK/capture.log" 2>/dev/null)
    assert_contains "sink receives session_start" "$log" "session_start"
    assert_contains "sink receives samples" "$log" "sample"
    assert_contains "sink receives session_end" "$log" "session_end"
    assert_contains "sink receives the payload path" "$log" "payload.json"
    if json_valid "$WORK/captured/session_start.json"; then pass "session_start payload is valid JSON"; else fail "session_start payload is valid JSON"; fi
    assert_eq "payload names the event" "$(json_get "$WORK/captured/session_end.json" event)" "session_end"
    unset WATTPULSE_CAPTURE_LOG WATTPULSE_CAPTURE_DIR

    wp raspberrypi -t 1 --no-journal --plugin-dir "$WORK/sinks" --plugins nosuchsink >/dev/null 2>"$WORK/missing.err"
    assert_contains "a missing sink is reported" "$(cat "$WORK/missing.err")" "plugin not found"
}

test_case "sinks: HTTP delivery against a local recorder" && {
    if ! have python3 || ! have curl; then
        skip "every sink delivers the right payload" "python3 and curl are required"
    else
        port=$(( 18000 + RANDOM % 2000 ))
        log="$WORK/http.log"
        python3 "$FIXTURES/recorder.py" "$port" "$log" &
        recorder=$!
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            curl -s -o /dev/null "http://127.0.0.1:$port/ping" && break
            sleep 0.3
        done
        base="http://127.0.0.1:$port"
        WATTPULSE_SYSFS_ROOT="$FIXTURES/raspberrypi-undervoltage/power_supply" \
        TMPDIR="$WORK" \
        WATTPULSE_EVENT_LOG="$WORK/events.log" \
        WATTPULSE_PLUGIN_LOG="$WORK/plugins.log" \
        WATTPULSE_WEBHOOK_URL="$base/webhook" \
        WATTPULSE_INFLUXDB_URL="$base" WATTPULSE_INFLUXDB_TOKEN=secret-token \
        WATTPULSE_PUSHGATEWAY_URL="$base" WATTPULSE_PUSHGATEWAY_JOB=watt \
        WATTPULSE_HOMEASSISTANT_URL="$base" WATTPULSE_HOMEASSISTANT_TOKEN=ha-token \
        WATTPULSE_NTFY_TOPIC=wattpulse WATTPULSE_NTFY_SERVER="$base" \
        WATTPULSE_SLACK_WEBHOOK="$base/slack" \
        WATTPULSE_DISCORD_WEBHOOK="$base/discord" \
        WATTPULSE_UPTIMEKUMA_URL="$base/kuma" \
        WATTPULSE_HEALTHCHECKS_URL="$base/hc/uuid-1234" \
        WATTPULSE_COMMAND='printf "%s %s\\n" "$WATTPULSE_EVENT" "$WATTPULSE_VERDICT" >> "'"$WORK"'/command.log"' \
        NO_COLOR=1 "$WP" --once --plugins webhook influxdb pushgateway homeassistant \
            ntfy slack discord uptime-kuma healthchecks command > "$WORK/sinks.out" 2>&1
        rc=$?
        kill "$recorder" 2>/dev/null
        wait "$recorder" 2>/dev/null

        assert_exit "a brownout still exits 1 with sinks enabled" 1 "$rc"
        paths=$(python3 -c 'import json,sys; [print(json.loads(l)["path"]) for l in open(sys.argv[1])]' "$log" 2>/dev/null)
        bodies=$(python3 -c 'import json,sys; [print(json.loads(l)["body"]) for l in open(sys.argv[1])]' "$log" 2>/dev/null)

        assert_contains "webhook receives the payload" "$paths" "/webhook"
        assert_contains "influxdb gets the v2 write path" "$paths" "/api/v2/write?org=wattpulse&bucket=wattpulse&precision=ns"
        assert_contains "pushgateway gets the job path" "$paths" "/metrics/job/watt"
        assert_contains "home assistant gets the state path" "$paths" "/api/states/sensor.wattpulse"
        assert_contains "slack posts to its webhook" "$paths" "/slack"
        assert_contains "discord posts to its webhook" "$paths" "/discord"
        assert_contains "uptime kuma posts to its push url" "$paths" "/kuma"
        assert_contains "healthchecks pings start on session start" "$paths" "/hc/uuid-1234/start"
        assert_contains "healthchecks pings fail on a fault" "$paths" "/hc/uuid-1234/fail"

        assert_contains "influxdb line carries the measurement" "$bodies" "wattpulse,host="
        assert_contains "influxdb line carries numeric fields" "$bodies" "voltage_v=4.600"
        assert_contains "influxdb line carries the verdict tag" "$bodies" "verdict=BROWNOUT"
        # Nanosecond precision is a 19 digit epoch at the end of the line. The old
        # assertion hardcoded " 1791", the leading digits on the day it was
        # written, so the suite went red as soon as the clock moved past them.
        if printf '%s\n' "$bodies" | grep -Eq '^wattpulse,.* [0-9]{19}$'; then
            pass "influxdb line uses nanosecond precision"
        else
            fail "influxdb line uses nanosecond precision" "no 19 digit timestamp in a wattpulse line"
        fi
        assert_not_contains "influxdb fields do not leak to the sink log" \
            "$(cat "$WORK/plugins.log")" "voltage_v=4.600"
        assert_contains "pushgateway exposes the overall sag" "$bodies" "wattpulse_sag_pct{"
        # No load ran in this session, so there is no loaded sag to publish. A
        # fallback under that name would be read as a measurement by every rule.
        assert_not_contains "and publishes no loaded sag it did not measure" \
            "$bodies" "wattpulse_sag_loaded_pct{"
        assert_contains "pushgateway tags the host" "$bodies" "host=\""
        assert_contains "home assistant state is the verdict" "$bodies" '"state":"brownout"'
        assert_contains "home assistant sends a bearer token" \
            "$(python3 -c 'import json,sys; [print(json.loads(l)["headers"].get("authorization","")) for l in open(sys.argv[1])]' "$log")" \
            "Bearer ha-token"
        assert_contains "ntfy sends the topic in the body" "$bodies" '"topic":"wattpulse"'
        assert_contains "ntfy raises the priority on a fault" "$bodies" '"priority":5'
        assert_contains "slack sends a text field" "$bodies" '"text":'
        assert_contains "discord sends an embed" "$bodies" '"embeds":['
        assert_contains "uptime kuma reports down in the query string" "$paths" "status=down"
        assert_contains "the command sink sees the event" "$(cat "$WORK/command.log" 2>/dev/null)" "session_start"
        assert_contains "the command sink sees the verdict" "$(cat "$WORK/command.log" 2>/dev/null)" "threshold_breach BROWNOUT"
    fi
}

test_case "sinks: mqtt publishes three topics" && {
    mkdir -p "$WORK/fakebin"
    cat > "$WORK/fakebin/mosquitto_pub" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$WATTPULSE_FAKE_MQTT_LOG"
EOF
    chmod +x "$WORK/fakebin/mosquitto_pub"
    export WATTPULSE_FAKE_MQTT_LOG="$WORK/mqtt.log"
    PATH="$WORK/fakebin:$PATH" \
    WATTPULSE_SYSFS_ROOT="$FIXTURES/raspberrypi/power_supply" \
    WATTPULSE_EVENT_LOG="$WORK/events.log" WATTPULSE_PLUGIN_LOG="$WORK/plugins.log" \
    WATTPULSE_MQTT_HOST=broker.local WATTPULSE_MQTT_RETAIN=1 NO_COLOR=1 \
        "$WP" --once --plugins mqtt >/dev/null 2>&1
    log=$(cat "$WORK/mqtt.log" 2>/dev/null)
    assert_contains "mqtt publishes the state topic" "$log" "-t wattpulse/"
    assert_contains "mqtt publishes the event topic" "$log" "/event"
    assert_contains "mqtt publishes the payload topic" "$log" "/payload"
    assert_contains "mqtt retains as configured" "$log" "-r"
    unset WATTPULSE_FAKE_MQTT_LOG
}

test_case "sinks: a hanging sink is killed, not waited on" && {
    mkdir -p "$WORK/slow"
    cat > "$WORK/slow/slowpoke" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    --describe) printf 'session_start session_end\n'; exit 0 ;;
    --check) exit 0 ;;
esac
sleep 120
EOF
    chmod +x "$WORK/slow/slowpoke"
    begin=$SECONDS
    WATTPULSE_SYSFS_ROOT="$FIXTURES/raspberrypi/power_supply" \
    WATTPULSE_EVENT_LOG="$WORK/events.log" WATTPULSE_PLUGIN_LOG="$WORK/plugins.log" \
    WATTPULSE_PLUGIN_TIMEOUT=2 NO_COLOR=1 \
        "$WP" --once --plugin-dir "$WORK/slow" --plugins slowpoke >/dev/null 2>&1
    elapsed=$(( SECONDS - begin ))
    if (( elapsed < 20 )); then pass "the run finished in ${elapsed}s"; else fail "the run finished quickly" "took ${elapsed}s"; fi
    assert_contains "the killed sink is named in the log" "$(cat "$WORK/plugins.log")" "slowpoke"
    assert_contains "the timeout is explained" "$(cat "$WORK/plugins.log")" "timed out"
}

test_case "sinks: unconfigured sinks are skipped, not failed" && {
    wp raspberrypi -t 1 --no-journal --plugins ntfy slack >"$WORK/skip.out" 2>&1
    rc=$?
    assert_exit "an unconfigured sink does not fail the run" 0 "$rc"
    assert_contains "the summary explains the skip" "$(cat "$WORK/skip.out")" "not configured"
}

test_case "config: file values and environment precedence" && {
    cat > "$WORK/override.conf" <<'EOF'
WATTPULSE_NOMINAL_V=8.5
WATTPULSE_INTERVAL=7
EOF
    out=$(wp macbook --once --config "$WORK/override.conf" 2>/dev/null)
    printf '%s' "$out" > "$WORK/cfg.json"
    assert_eq "config sets the nominal voltage" "$(json_get "$WORK/cfg.json" voltage_nominal_v)" "8.500"

    out=$(WATTPULSE_NOMINAL_V=9.9 wp macbook --once --config "$WORK/override.conf" 2>/dev/null)
    printf '%s' "$out" > "$WORK/cfgenv.json"
    assert_eq "the environment wins over the file" "$(json_get "$WORK/cfgenv.json" voltage_nominal_v)" "9.900"

    out=$(WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" WATTPULSE_NOMINAL_V=9.9 \
        NO_COLOR=1 "$WP" --once 2>/dev/null)
    printf '%s' "$out" > "$WORK/cfgenv2.json"
    assert_eq "the environment alone is honoured" "$(json_get "$WORK/cfgenv2.json" voltage_nominal_v)" "9.900"

    # --history is resolved after the config file is read, so a history path in
    # the file is used. Capturing it during argument parsing silently wrote to the
    # built-in path instead.
    cat > "$WORK/history.conf" <<EOF
WATTPULSE_HISTORY=$WORK/config-history.csv
EOF
    WATTPULSE_CHARGE_STATE="$WORK/charge.state" \
        wp macbook --once --history --config "$WORK/history.conf" >/dev/null 2>&1
    if [[ -s $WORK/config-history.csv ]] && head -1 "$WORK/config-history.csv" | grep -q '^date,host,'; then
        pass "--history writes the path from the config file"
    else
        fail "--history writes the path from the config file" "no header at $WORK/config-history.csv"
    fi

    out=$(wp macbook --once --config "$WORK/override.conf" --no-plugins 2>&1)
    assert_not_contains "--no-plugins disables the configured sinks" "$out" "plugin loaded"

    printf 'WATTPULSE_SAG_WARN_PCT=notanumber\n' > "$WORK/bad.conf"
    out=$(wp macbook --once --config "$WORK/bad.conf" 2>&1); rc=$?
    assert_exit "an invalid threshold exits 3" 3 "$rc"
    assert_contains "the invalid key is named" "$out" "WATTPULSE_SAG_WARN_PCT"
}

test_case "events: journal capture, classification and fault verdict" && {
    mkdir -p "$WORK/fakebin"
    # A fake journalctl that keeps producing power events, which is the only way
    # to exercise the FIFO, the classifier and the intermittent verdict without
    # a real kernel log or root.
    cat > "$WORK/fakebin/journalctl" <<'EOF'
#!/usr/bin/env bash
i=0
while :; do
    i=$(( i + 1 ))
    printf '%s host kernel: acpi PM: ACPI Adapter: %s\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%S)" \
        "$( (( i % 2 )) && echo disconnected || echo connected )"
    printf '%s host kernel: battery 0-1: status: %s\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%S)" \
        "$( (( i % 2 )) && echo Discharging || echo Charging )"
    printf '%s host unrelated daemon: nothing to see here\n' "$(date -u +%Y-%m-%dT%H:%M:%S)"
    sleep 0.4
done
EOF
    chmod +x "$WORK/fakebin/journalctl"
    # Health is lowered so the capacity rule cannot outrank the connection
    # rule, which is what this test is about.
    printf 'WATTPULSE_HEALTH_WARN_PCT=50\n' > "$WORK/health.conf"
    PATH="$WORK/fakebin:$PATH" \
    WATTPULSE_JOURNAL_SUDO='' \
    WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" \
    WATTPULSE_EVENT_LOG="$WORK/journal-events.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/plugins.log" NO_COLOR=1 \
        "$WP" -t 3 -i 1 --config "$WORK/health.conf" > "$WORK/journal.out" 2>&1
    rc=$?
    out=$(cat "$WORK/journal.out")

    if grep -q "ACPI Adapter" "$WORK/journal-events.log"; then pass "events reach the event log"; else fail "events reach the event log" "nothing captured"; fi
    if grep -q "daemon: nothing to see" "$WORK/journal-events.log"; then
        fail "the filter drops unrelated lines" "an unrelated line was captured"
    else
        pass "the filter drops unrelated lines"
    fi
    assert_contains "the summary counts connection events" "$out" "connection"
    assert_contains "the summary reports the total" "$out" "POWER EVENTS:"
    assert_not_contains "no under-voltage events are invented" "$out" "under-voltage  1"
    assert_exit "connection events with stable voltage exit 2" 2 "$rc"
}

test_case "load: the stress lifecycle starts and stops" && {
    mkdir -p "$WORK/fakebin"
    cat > "$WORK/fakebin/stress-ng" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$WATTPULSE_FAKE_STRESS_PID"
exec sleep 300
EOF
    chmod +x "$WORK/fakebin/stress-ng"
    export WATTPULSE_FAKE_STRESS_PID="$WORK/stress.pid"
    PATH="$WORK/fakebin:$PATH" \
    WATTPULSE_SYSFS_ROOT="$FIXTURES/raspberrypi/power_supply" \
    WATTPULSE_EVENT_LOG="$WORK/events.log" WATTPULSE_PLUGIN_LOG="$WORK/plugins.log" \
    NO_COLOR=1 "$WP" -s --stress-secs 60 -t 3 -i 1 --no-journal > "$WORK/stress.out" 2>&1
    rc=$?
    out=$(cat "$WORK/stress.out")
    stress_pid=$(cat "$WORK/stress.pid" 2>/dev/null)
    if [[ -n $stress_pid ]] && kill -0 "$stress_pid" 2>/dev/null; then
        fail "the load test is stopped on exit" "pid $stress_pid is still running"
    else
        pass "the load test is stopped on exit"
    fi
    assert_contains "the session summary appears" "$out" "SESSION SUMMARY"
    assert_exit "an interrupted load run reports the verdict" 0 "$rc"
    unset WATTPULSE_FAKE_STRESS_PID
}

test_case "processes: nothing is left running" && {
    before=$(ls /tmp/wattpulse.fifo.* 2>/dev/null | wc -l)
    wp raspberrypi -t 2 -i 1 --no-journal >/dev/null 2>&1
    after=$(ls /tmp/wattpulse.fifo.* 2>/dev/null | wc -l)
    assert_eq "no journal fifo is left behind" "$before" "$after"

    if have stress-ng; then
        wp raspberrypi -s --stress-secs 30 -t 4 -i 1 --no-journal >/dev/null 2>&1
        sleep 1
        # pgrep -c prints 0 itself and then exits 1, so a "|| printf 0" would add a second.
        left=$(pgrep -c -x stress-ng 2>/dev/null)
        left=${left:-0}
        assert_eq "stress-ng is stopped when the session ends" "0" "$left"
    else
        skip "stress-ng is stopped when the session ends" "stress-ng not installed"
    fi

    out=$(wp raspberrypi -t 2 -i 1 --no-journal --quiet 2>&1)
    assert_contains "quiet mode writes one line per sample" "$out" "sample volt=4.75V"
    assert_not_contains "quiet mode has no escape codes" "$out" $'\033'
}

test_case "sources: every script parses" && {
    # A character dropped by an edit does not fail where it is written: bash
    # reports it somewhere else entirely, which is how a missing quote in a config
    # default turned into an error about the ASCII banner forty lines later. The
    # parse is what catches it, so the parse is what gets asserted, over every file
    # the tool and its sinks and tests are made of.
    bad=""
    file=""
    for file in wattpulse.sh lib/*.sh lib/*/*.sh plugins/*.sh \
                tests/run-tests.sh tests/readers/*.sh tests/features/*.sh \
                tests/prometheus/*.sh packaging/completions/wattpulse.bash; do
        [[ -r $file ]] || continue
        bash -n "$file" 2>/dev/null || bad+="$file "
    done
    assert_eq "every shell script parses" "$bad" ""
}

test_case "sources: no function ends on a bare conditional" && {
    # A function whose last statement is an && or || chain returns the status of
    # that test instead of a value of its own. Nothing is broken today, because
    # every caller either ignores the status or runs where errexit cannot see it.
    # It went wrong once already: a chain added to exposition_text returned 1 and
    # the sample died with it, because the tool runs with errexit in places.
    #
    # So the pattern is banned rather than fixed case by case. A function that
    # wants to return a test says `return 0` or `return 1`, which says what it
    # means and cannot be broken by the next line somebody appends.
    #
    # The awk program is a heredoc because quoting it inline was how it ended up
    # being a syntax error that printed nothing, and a check that prints nothing
    # passes. Its own exit status is asserted for the same reason.
    bad=""
    awkrc=0
    file=""
    for file in wattpulse.sh lib/common.sh lib/*/*.sh; do
        [[ -r $file ]] || continue
        offenders=$(awk -v FILENAME="$file" '
            function flush(   last) {
                if (fname == "" || n == 0) { fname = ""; n = 0; delete st; return }
                last = st[n]
                if (last ~ /(&&|\|\|)/) {
                    if (last !~ /(\|\| true|\|\| return 0)$/) {
                        if (!saw_return && last !~ /^return /) {
                            printf "%s:%d %s() ends on [%s]\n", FILENAME, startline, fname, last
                        }
                    }
                }
                fname = ""; n = 0; saw_return = 0; delete st
            }
            FNR == 1 { flush() }
            {
                line = $0
                sub(/^[ \t]+/, "", line)
                if (line ~ /^#/ || line == "") next
                if (fname == "" && line ~ /^[a-z_][a-zA-Z0-9_]*\(\)[ \t]*\{[ \t]*$/) {
                    fname = line
                    sub(/\(\).*/, "", fname)
                    startline = FNR
                    n = 0
                    saw_return = 0
                    delete st
                    opens = gsub(/\{/, "{")
                    closes = gsub(/\}/, "}")
                    depth = opens - closes
                    next
                }
                if (fname == "") next
                opens = gsub(/\{/, "{")
                closes = gsub(/\}/, "}")
                depth += opens - closes
                if (depth <= 0) { flush(); next }
                if (line ~ /^return\b/) saw_return = 1
                st[++n] = line
            }
            END { flush() }
        ' "$file")
        [[ $? -ne 0 ]] && awkrc=1
        [[ -n $offenders ]] && bad+="$offenders"
    done
    assert_eq "the guard program itself runs" "$awkrc" "0"
    assert_eq "no function returns a test result by accident" "$bad" ""
}

test_case "sources: no comment inside a line continuation" && {
    # A backslash at the end of a line continues the command, so a comment on the
    # next line is not a comment: it comments out the whole rest of the command.
    # That is silent when the command's output is redirected, which is exactly
    # how it is written in a test. It cost an afternoon once already, where a
    # whole invocation quietly became a no-op.
    bad=""
    file=""
    for file in wattpulse.sh lib/common.sh lib/*/*.sh plugins/*.sh \
                tests/run-tests.sh tests/readers/*.sh tests/features/*.sh \
                tests/prometheus/*.sh; do
        [[ -r $file ]] || continue
        offenders=$(awk '
            { lines[NR] = $0 }
            END {
                for (n = 1; n <= NR; n++) {
                    prev = lines[n - 1]
                    if (prev ~ /\\$/ && lines[n] ~ /^[ 	]*#/) {
                        printf "%s:%d a comment continues from line %d\n", FILENAME, n, n - 1
                    }
                }
            }
        ' "$file" 2>/dev/null)
        [[ -n $offenders ]] && bad+="$offenders"
    done
    assert_eq "no comment sits inside a continued command" "$bad" ""
}

test_case "service: no HOME in the environment" && {
    # A system unit without User= has no HOME. env -i is that environment.
    bare() {
        env -i PATH="$PATH" WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" \
            WATTPULSE_HWMON_ROOT="$FIXTURES/macbook/hwmon" "$@"
    }
    out=$(bare "$WP" --once --no-journal 2>&1)
    assert_not_contains "a reading does not need HOME" "$out" "unbound variable"
    assert_contains "and it is a reading" "$out" '"schema":"wattpulse/4"'
    out=$(bare "$WP" --list-plugins 2>&1)
    assert_not_contains "the sink search does not need HOME" "$out" "unbound variable"
    mkdir -p "$WORK/state"
    bare STATE_DIRECTORY="$WORK/state" "$WP" --once --no-journal --history >/dev/null 2>&1
    if [[ -s "$WORK/state/history.csv" ]]; then
        pass "history goes to the state directory"
    else
        fail "history goes to the state directory" "no $WORK/state/history.csv"
    fi
    for unit in "$ROOT_DIR"/packaging/systemd/*.service; do
        assert_contains "${unit##*/} names the config file" "$(cat "$unit")" \
            "Environment=WATTPULSE_CONFIG=/etc/wattpulse.conf"
    done
}

test_case "docs: version is consistent" && {
    version=$(sed -n 's/^readonly WATTPULSE_VERSION="\(.*\)"$/\1/p' "$WP" | head -1)
    header_version=$(sed -n 's/^# VERSION: \(.*\)$/\1/p' "$WP" | head -1)
    assert_eq "the header comment matches the constant" "$version" "$header_version"
    if [[ -f "$ROOT_DIR/CHANGELOG.md" ]]; then
        if grep -qE "^## ${version//./\\.}( |$)" "$ROOT_DIR/CHANGELOG.md"; then
            pass "CHANGELOG has a section for this version"
        else
            fail "CHANGELOG has a section for this version" "no heading matching ## $version"
        fi
    else
        fail "CHANGELOG has a section for this version" "CHANGELOG.md is missing"
    fi
    assert_contains "README documents this version" "$(cat "$ROOT_DIR/README.md")" "v$version"
    if grep -q $'\u2014' "$ROOT_DIR/README.md" 2>/dev/null; then
        fail "README avoids em dashes" "found an em dash"
    else
        pass "README avoids em dashes"
    fi
}

# ---------------------------------------------------------------------------
printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
(( FAIL == 0 )) || exit 1
exit 0
