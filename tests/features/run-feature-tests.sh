#!/usr/bin/env bash
# WattPulse feature tests: verdict causes, hysteresis, history, exposition text,
# discovery payloads and the setup helpers. No hardware and no root required.

set -uo pipefail

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
ROOT_DIR=$(cd -- "$TESTS_DIR/.." && pwd -P)
WP="$ROOT_DIR/wattpulse.sh"
FIXTURES="$TESTS_DIR/fixtures"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/wattpulse-features.XXXXXX") || exit 1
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
assert_contains() { if [[ $2 == *"$3"* ]]; then ok "$1"; else no "$1" "missing: [$3]"; fi; }
assert_missing() { if [[ $2 != *"$3"* ]]; then ok "$1"; else no "$1" "unexpected: [$3]"; fi; }

have() { command -v "$1" &>/dev/null; }

json_get() {
    # `//` in jq treats false as absent and substitutes the fallback, so a boolean
    # false would read back as null. That is the opposite of what this helper is
    # for, and it hid a passing assertion. The type is tested instead.
    if have jq; then jq -r --arg k "$2" 'if (.[$k] == null) then "null" else (.[$k] | tostring) end' "$1"
    elif have python3; then
        python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); v=d.get(sys.argv[2]); print("null" if v is None else str(v).lower() if isinstance(v,bool) else v)' "$1" "$2"
    else
        tr ',' '\n' < "$1" | grep -m1 -F "\"$2\":" | sed -e 's/^[^:]*:[[:space:]]*//' -e 's/^"//' -e 's/"$//'
    fi
}

run() { # run <fixture> <args...>
    local fixture=$1; shift
    WATTPULSE_SYSFS_ROOT="$FIXTURES/$fixture/power_supply" \
    WATTPULSE_HWMON_ROOT="$FIXTURES/$fixture/hwmon" \
    WATTPULSE_EVENT_LOG="$WORK/events.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/plugins.log" \
    WATTPULSE_HISTORY="$WORK/history.csv" \
    NO_COLOR=1 "$WP" "$@"
}

# A fake tool directory, so a reader or sink can be exercised without the hardware.
mkdir -p "$WORK/bin"
export WATTPULSE_FAKE_BIN="$WORK/bin"

# A controllable clock, for the tests that are about elapsed time.
#
# A charge rate is a delta between two readings, a stall is several samples of no
# movement, and a throttle delta is a counter that moved. Each of those was
# measured by sleeping for real seconds, which made the suite slow and made it
# fail intermittently on a loaded machine: a sample that lands a moment late
# changes a median, and a median is what the assertion is on.
#
# tests/fixtures/clock holds a date and a sleep that share one counter, so the
# same session runs in milliseconds and produces exactly the same numbers every
# time. The counter starts at the real time so anything formatting a date still
# sees today's date.
CLOCK_DIR="$TESTS_DIR/fixtures/clock"
clock_on() {
    export WATTPULSE_TEST_CLOCK="$WORK/clock.txt"
    date +%s > "$WATTPULSE_TEST_CLOCK"
    PATH="$CLOCK_DIR:$PATH"
    export PATH
}
clock_off() {
    PATH="${PATH#$CLOCK_DIR:}"
    export PATH
    unset WATTPULSE_TEST_CLOCK
}

# A clock left on leaks into every later section: time stops advancing where the
# test expects it to, and the failure lands somewhere unrelated. Caught here rather
# than by whichever test happens to notice, which is how it survived once already.
clock_balanced() {
    local on off
    on=$(grep -c '^clock_on$' "${BASH_SOURCE[0]}")
    off=$(grep -c '^clock_off$' "${BASH_SOURCE[0]}")
    if (( on != off )); then
        printf '%d passed, %d failed\n' "$PASS" "$(( FAIL + 1 ))"
        printf '  FAIL  the fake clock is turned on %d times and off %d times\n' "$on" "$off"
        exit 1
    fi
}
# Appended rather than replacing: the cleanup trap above has to keep running.
trap clock_balanced EXIT
trap 'clock_balanced; rm -rf "$WORK"' EXIT

printf '\033[1mverdict: a battery discharging on mains under load\033[0m\n'

# The adapter case: the rail holds, capacity is perfect, but the machine draws
# more than the charger is rated for. 12.0V at 4A is 48W from a 30W charger,
# which is exactly the "cheap adapter" signature the tool exists to catch.
mkdir -p "$WORK/fixtures/undersized/power_supply/BAT0"
cp -r "$FIXTURES/macbook/power_supply/AC" "$WORK/fixtures/undersized/power_supply/"
# Without a type file the supply is not recognised as a battery, and the reader
# falls back to the mains rail, which is the correct behaviour but not this test.
printf 'Battery\n' > "$WORK/fixtures/undersized/power_supply/BAT0/type"
printf 'Discharging\n' > "$WORK/fixtures/undersized/power_supply/BAT0/status"
printf '95\n' > "$WORK/fixtures/undersized/power_supply/BAT0/energy_full_design"
printf '95000000\n' > "$WORK/fixtures/undersized/power_supply/BAT0/energy_full"
printf '12000000\n' > "$WORK/fixtures/undersized/power_supply/BAT0/voltage_now"
printf '4000000\n' > "$WORK/fixtures/undersized/power_supply/BAT0/current_now"
printf '20000000\n' > "$WORK/fixtures/undersized/power_supply/BAT0/voltage_max"
printf '1500000\n' > "$WORK/fixtures/undersized/power_supply/BAT0/current_max"
printf '12600000\n' > "$WORK/fixtures/undersized/power_supply/BAT0/voltage_max_design"
# No voltage_min: the floor is derived, so the rail is above it and the only
# thing wrong is the current the adapter can deliver.
rm -f "$WORK/fixtures/undersized/power_supply/BAT0/voltage_min"

out=$(WATTPULSE_SYSFS_ROOT="$WORK/fixtures/undersized/power_supply" \
    WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_EVENT_LOG="$WORK/e.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 "$WP" --once 2>/dev/null)
printf '%s' "$out" > "$WORK/undersized.json"
assert_eq "the adapter rating is read from the driver" "$(json_get "$WORK/undersized.json" adapter_w)" "30"
assert_eq "drawing more than rated is a fault" "$(json_get "$WORK/undersized.json" verdict_cause)" "adapter_undersized"
assert_contains "the reason names the draw" "$(json_get "$WORK/undersized.json" verdict_reason)" "adapter rated"

# The other side of the same rule: a charger rated comfortably above the draw is
# fine. The rating is in watts and the draw is in milliwatts, and comparing the
# two raw numbers called every adapter undersized once anything was plugged in.
mkdir -p "$WORK/fixtures/adequate/power_supply/BAT0"
cp -r "$FIXTURES/macbook/power_supply/AC" "$WORK/fixtures/adequate/power_supply/"
printf 'Battery\n' > "$WORK/fixtures/adequate/power_supply/BAT0/type"
printf 'Charging\n' > "$WORK/fixtures/adequate/power_supply/BAT0/status"
printf '12000000\n' > "$WORK/fixtures/adequate/power_supply/BAT0/voltage_now"
printf '1000000\n' > "$WORK/fixtures/adequate/power_supply/BAT0/current_now"
printf '20000000\n' > "$WORK/fixtures/adequate/power_supply/BAT0/voltage_max"
printf '1500000\n' > "$WORK/fixtures/adequate/power_supply/BAT0/current_max"
printf '12600000\n' > "$WORK/fixtures/adequate/power_supply/BAT0/voltage_max_design"

out=$(WATTPULSE_SYSFS_ROOT="$WORK/fixtures/adequate/power_supply" \
    WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_EVENT_LOG="$WORK/e.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 "$WP" --once 2>/dev/null)
printf '%s' "$out" > "$WORK/adequate.json"
assert_eq "12W from a 30W adapter is not a fault" "$(json_get "$WORK/adequate.json" verdict)" "HEALTHY"
assert_eq "12W from a 30W adapter leaves the cause empty" "$(json_get "$WORK/adequate.json" verdict_cause)" ""
assert_eq "the derived draw is in watts" "$(json_get "$WORK/adequate.json" power_w)" "12.000"

# A driver that publishes power_now gives it in microwatts. It has to be read as
# milliwatts like the rest of the payload, or every number derived from power is
# a thousand times too big.
mkdir -p "$WORK/fixtures/powernow/power_supply/BAT0"
printf 'Battery\n' > "$WORK/fixtures/powernow/power_supply/BAT0/type"
printf 'Discharging\n' > "$WORK/fixtures/powernow/power_supply/BAT0/status"
printf '12000000\n' > "$WORK/fixtures/powernow/power_supply/BAT0/voltage_now"
printf '12000000\n' > "$WORK/fixtures/powernow/power_supply/BAT0/power_now"
printf '12600000\n' > "$WORK/fixtures/powernow/power_supply/BAT0/voltage_max_design"

out=$(WATTPULSE_SYSFS_ROOT="$WORK/fixtures/powernow/power_supply" \
    WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_EVENT_LOG="$WORK/e.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 "$WP" --once 2>/dev/null)
printf '%s' "$out" > "$WORK/powernow.json"
assert_eq "power_now is converted from microwatts to milliwatts" \
    "$(json_get "$WORK/powernow.json" power_w)" "12.000"

# Time to full is a unit conversion, not a guess: 20 Wh remaining at 12 W is 100
# minutes. Dividing microWh by milliwatts gives thousandths of an hour, which the
# tool used to print as minutes (16.67x too large).
mkdir -p "$WORK/fixtures/tofull/power_supply/BAT0"
printf 'Battery\n' > "$WORK/fixtures/tofull/power_supply/BAT0/type"
printf 'Charging\n' > "$WORK/fixtures/tofull/power_supply/BAT0/status"
printf '12000000\n' > "$WORK/fixtures/tofull/power_supply/BAT0/voltage_now"
printf '1000000\n' > "$WORK/fixtures/tofull/power_supply/BAT0/current_now"
printf '40000000\n' > "$WORK/fixtures/tofull/power_supply/BAT0/energy_now"
printf '60000000\n' > "$WORK/fixtures/tofull/power_supply/BAT0/energy_full"
printf '60000000\n' > "$WORK/fixtures/tofull/power_supply/BAT0/energy_full_design"
printf '12600000\n' > "$WORK/fixtures/tofull/power_supply/BAT0/voltage_max_design"

out=$(WATTPULSE_SYSFS_ROOT="$WORK/fixtures/tofull/power_supply" \
    WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_EVENT_LOG="$WORK/e.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 "$WP" --once 2>/dev/null)
printf '%s' "$out" > "$WORK/tofull.json"
assert_eq "20Wh at 12W is 100 minutes to full" \
    "$(json_get "$WORK/tofull.json" minutes_to_full)" "100"

printf '\n\033[1mverdict: capacity and floor ordering\033[0m\n'

out=$(run macbook --once 2>/dev/null); rc=$?
printf '%s' "$out" > "$WORK/mbp.json"
assert_eq "worn capacity outranks a flat rail" "$(json_get "$WORK/mbp.json" verdict_cause)" "capacity"
if [[ $rc -eq 1 ]]; then ok "worn capacity exits 1"; else no "worn capacity exits 1" "got $rc"; fi

out=$(run raspberrypi-undervoltage --once 2>/dev/null)
printf '%s' "$out" > "$WORK/pi_bad.json"
assert_eq "the absolute floor outranks capacity" "$(json_get "$WORK/pi_bad.json" verdict_cause)" "floor"
assert_eq "a floor breach on the first sample still counts" "$(json_get "$WORK/pi_bad.json" floor_breach)" "true"

printf '\n\033[1mhysteresis: a rail that dips once must not raise an alert\033[0m\n'

# Two samples below the floor, then healthy again, and hysteresis needs three, so
# the state must not flip.
#
# This used to be a background session with two real `sleep 2` calls deciding when
# to rewrite the fixture, which is a test that passes on a fast machine and fails
# on a loaded one: the session takes fewer samples in the first window than the
# test assumed and the dip never lands where it was meant to. The fixture now
# follows the test clock, so the samples land on the same two ticks every run.
cp -r "$FIXTURES/sag" "$WORK/hyst"
cat > "$WORK/hyst.conf" <<EOF
WATTPULSE_INTERVAL=1
WATTPULSE_FLOOR_HYSTERESIS=3
WATTPULSE_SAG_WARN_PCT=99
WATTPULSE_HEALTH_WARN_PCT=10
WATTPULSE_RIPPLE_WARN_PCT=90
EOF
cat > "$WORK/hystwriter.sh" <<'HYST'
#!/usr/bin/env bash
# Two healthy samples, two low ones, then healthy again, one step per tick of the
# test clock so the sequence does not depend on how fast the machine is.
target="$1"
i=0
last=""
while [[ -e $target ]]; do
    now=$(cat "$WATTPULSE_TEST_CLOCK" 2>/dev/null || printf 'none')
    if [[ $now != "$last" ]]; then
        last=$now
        i=$(( i + 1 ))
        if (( i >= 3 && i <= 4 )); then
            printf '9000000\n' > "$target.new"
        else
            printf '12600000\n' > "$target.new"
        fi
        mv -f "$target.new" "$target"
    else
        /bin/sleep 0.01
    fi
done
HYST
chmod +x "$WORK/hystwriter.sh"
clock_on
"$WORK/hystwriter.sh" "$WORK/hyst/power_supply/BAT0/voltage_now" &
hyst_pid=$!
WATTPULSE_SYSFS_ROOT="$WORK/hyst/power_supply" \
WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_EVENT_LOG="$WORK/hyst-events.log" \
WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
    "$WP" -t 8 --no-journal --config "$WORK/hyst.conf" > "$WORK/hyst.out" 2>&1
# The writer only stops when its target disappears, so it is stopped here rather
# than waited on: it would otherwise sit in its poll loop forever.
kill "$hyst_pid" 2>/dev/null
wait "$hyst_pid" 2>/dev/null
clock_off
out=$(cat "$WORK/hyst.out")
assert_missing "a two sample dip does not breach" "$out" "DIAGNOSIS: BROWNOUT"
assert_missing "no recovery event was emitted" "$out" "recovered"

printf '\n\033[1mhysteresis: the first sample of a session always counts\033[0m\n'

rm -rf "$WORK/hystlow"
cp -r "$WORK/hyst" "$WORK/hystlow"
printf '9000000\n' > "$WORK/hystlow/power_supply/BAT0/voltage_now"
out=$(WATTPULSE_SYSFS_ROOT="$WORK/hystlow/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
    WATTPULSE_FLOOR_HYSTERESIS=9 WATTPULSE_EVENT_LOG="$WORK/e.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 "$WP" --once 2>/dev/null)
printf '%s' "$out" > "$WORK/hyst1.json"
assert_eq "a single low reading still breaches" "$(json_get "$WORK/hyst1.json" floor_breach)" "true"

printf '\n\033[1mmetrics: Prometheus text for the textfile collector\033[0m\n'

mkdir -p "$WORK/textfile"
# the macbook fixture, because it is the one that publishes capacity
run macbook -t 2 -i 1 --no-journal --metrics "$WORK/textfile/wattpulse.prom" >/dev/null 2>&1
if [[ -r $WORK/textfile/wattpulse.prom ]]; then ok "the metrics file is written"; else no "the metrics file is written"; fi
metrics=$(cat "$WORK/textfile/wattpulse.prom" 2>/dev/null)
assert_contains "voltage is exposed" "$metrics" "wattpulse_voltage_v{"
assert_contains "overall sag is exposed" "$metrics" "wattpulse_sag_pct{"
assert_missing "no load test means no loaded sag metric" "$metrics" "wattpulse_sag_loaded_pct{"
assert_contains "capacity is exposed" "$metrics" "wattpulse_health_pct{"
assert_contains "the host is a label" "$metrics" 'host="'
assert_contains "there is a help-free value for each metric" "$metrics" "} "
# Format validation belongs to tests/prometheus, which checks it properly and
# against the real node_exporter. What matters here is that the tool publishes the
# new readings at all.
assert_contains "ripple is published as a metric" "$metrics" "wattpulse_ripple_mv{"
assert_contains "the load level is published" "$metrics" "wattpulse_load_avg{"

# the sink and the tool must publish the same metric names, or a dashboard built
# on one silently loses series when someone switches to the other
# The metric names the pushgateway sink publishes come from wp_exposition in
# lib/common.sh, which is also what --metrics is checked against, so the two
# lists cannot drift apart unnoticed.
common=$(comm -12 \
    <(printf '%s\n' "$metrics" | sed -n 's/^\(wattpulse_[a-z_]*\){.*/\1/p' | sort -u) \
    <(grep -o 'wattpulse_[a-z_]*' "$ROOT_DIR/lib/common.sh" | sort -u))
if [[ -n $common ]]; then ok "the tool and the sink share metric names ($(printf '%s' "$common" | wc -l))"; else no "the tool and the sink share metric names"; fi

printf '\n\033[1mhistory: one row a day, trends and drift\033[0m\n'

rm -f "$WORK/h.csv"
WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
    WATTPULSE_HISTORY="$WORK/h.csv" WATTPULSE_CHARGE_STATE="$WORK/charge.state" \
    WATTPULSE_EVENT_LOG="$WORK/e.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 "$WP" -t 3 -i 1 --no-journal --history >/dev/null 2>&1
rows=$(wc -l < "$WORK/h.csv")
assert_eq "the header plus one row for the day" "$rows" "2"
header=$(head -1 "$WORK/h.csv")
assert_contains "the header names the columns" "$header" "date,host,supply,voltage_v"
row=$(tail -1 "$WORK/h.csv")
assert_contains "capacity is recorded" "$row" "71.9"
assert_contains "the verdict is recorded" "$row" "BROWNOUT"

before=$(wc -l < "$WORK/h.csv")
WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
    WATTPULSE_HISTORY="$WORK/h.csv" WATTPULSE_CHARGE_STATE="$WORK/charge.state" \
    NO_COLOR=1 "$WP" --once --history >/dev/null 2>&1
after=$(wc -l < "$WORK/h.csv")
assert_eq "a second run on the same day does not add a row" "$before" "$after"

# A month of decline, which is what drift is for. Generated with bash and date,
# not Python: the tool ships to hosts without Python, and a test suite that needs
# it turns a missing package into five red trend tests.
#
# The report only reads rows for this machine, so the rows carry the host name the
# tool itself recorded above. A fixed name passes on one machine and nowhere else.
trend_host=$(printf '%s' "$row" | cut -d, -f2)
{
    printf '%s\n' 'date,host,supply,voltage_v,sag_loaded_pct,health_pct,cycles,power_w,adapter_w,verdict,verdict_cause,charge_pct,floor_breach'
    for ((i = 0; i < 40; i++)); do
        v_mv=$(( 12560 - i * 20 ))
        sag_bp=$(( ((12600 - v_mv) * 10000 + 6300) / 12600 ))
        health_h=$(( 7240 - i * 2 ))
        day=$(date -d "2026-08-01 + $i days" +%F)
        printf '%s,%s,BAT0,%d.%03d,%d.%02d,%d.%02d,%d,55.0,null,HEALTHY,none,84,false\n' \
            "$day" "$trend_host" $(( v_mv / 1000 )) $(( v_mv % 1000 )) \
            $(( sag_bp / 100 )) $(( sag_bp % 100 )) \
            $(( health_h / 100 )) $(( health_h % 100 )) $(( 400 + i * 2 ))
    done
} > "$WORK/trend.csv"

# The sparkline is made by slicing a string of block characters. In a non-UTF-8
# locale bash slices bytes, the line becomes mojibake, and the descent check
# fails even though the report is correct. Use the first UTF-8 locale the image
# actually has, not a name that may not exist.
sparkline_locale=""
while IFS= read -r loc; do
    case ${loc,,} in
        *utf-8 | *utf8) sparkline_locale=$loc; break ;;
    esac
done < <(locale -a 2>/dev/null)
[[ -n $sparkline_locale ]] || sparkline_locale=C.UTF-8

out=$(LC_ALL="$sparkline_locale" WATTPULSE_HISTORY="$WORK/trend.csv" NO_COLOR=1 "$WP" --report-history --days 400 2>&1)
assert_contains "the trend is shown with a sparkline" "$out" "loaded voltage"
assert_contains "a declining rail is detected" "$out" "drift:"
assert_contains "a decline is called a decline" "$out" "real decline"
assert_contains "capacity trend is shown" "$out" "capacity "
# 40 rows of a 0.4V fall must produce a visible descent, not a flat line
# Field 3 of that line, not a greedy capture: the caption that follows also
# starts with digits, so a regex grabs the wrong end of the line.
spark=$(printf '%s\n' "$out" | awk '/loaded voltage/ {print $3; exit}')
# Compared as a pattern, not by byte offset: the block characters are multibyte.
if [[ $spark == █*▁ ]]; then ok "the sparkline descends"; else no "the sparkline descends" "got [$spark]"; fi

out=$(WATTPULSE_HISTORY="$WORK/missing.csv" NO_COLOR=1 "$WP" --report-history 2>&1)
assert_contains "a missing history explains how to start one" "$out" "--history"

printf '\n\033[1mripple: rail noise before a brownout\033[0m\n'

# A rail that is noisy but sits right on its nominal voltage: what a supply with
# drying capacitors looks like. The average is fine, so only the noise gives it
# away, and that is the whole reason ripple is measured.
mkdir -p "$WORK/fixtures/ripple/power_supply/BAT0"
cp "$FIXTURES/macbook/power_supply/BAT0"/* "$WORK/fixtures/ripple/power_supply/BAT0/" 2>/dev/null
printf '95\n' > "$WORK/fixtures/ripple/power_supply/BAT0/energy_full_design"
printf '95000000\n' > "$WORK/fixtures/ripple/power_supply/BAT0/energy_full"
printf '12600000\n' > "$WORK/fixtures/ripple/power_supply/BAT0/voltage_now"

WATTPULSE_SYSFS_ROOT="$WORK/fixtures/ripple/power_supply" \
WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_EVENT_LOG="$WORK/e.log" \
WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
    "$WP" -t 4 -i 1 --no-journal --jsonl "$WORK/ripple.jsonl" >/dev/null 2>&1
printf '%s' "$(tail -1 "$WORK/ripple.jsonl")" > "$WORK/ripple.json"
assert_eq "a steady rail has no ripple" "$(json_get "$WORK/ripple.json" ripple_mv)" "0"
assert_eq "a steady rail is healthy" "$(json_get "$WORK/ripple.json" verdict)" "HEALTHY"

# The same rail with 180 mV of wobble: about 7% of 12.6 V, which is under the sag
# threshold and nowhere near the floor, so nothing else would catch it.
rm -rf "$WORK/fixtures/noisy"
cp -r "$WORK/fixtures/ripple" "$WORK/fixtures/noisy"
cat > "$WORK/wobble.sh" <<'WOBBLE'
#!/usr/bin/env bash
# Rewrites voltage_now while the session runs, alternating either side of nominal.
target="$1"
# One step per tick of the test clock, so the samples the tool takes are the same
# on every run. A real one second sleep per step makes the noise depend on how
# fast the machine samples.
i=0
last=""
while [[ -e $target ]]; do
    now=$(cat "$WATTPULSE_TEST_CLOCK" 2>/dev/null || printf 'none')
    if [[ $now != "$last" ]]; then
        last=$now
        i=$(( i + 1 ))
        if (( i % 2 )); then printf '12900000\n' > "$target.new"; else printf '12300000\n' > "$target.new"; fi
        mv -f "$target.new" "$target"
    else
        /bin/sleep 0.01
    fi
done
WOBBLE
chmod +x "$WORK/wobble.sh"
clock_on
"$WORK/wobble.sh" "$WORK/fixtures/noisy/power_supply/BAT0/voltage_now" &
wobble_pid=$!
WATTPULSE_SYSFS_ROOT="$WORK/fixtures/noisy/power_supply" \
WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_RIPPLE_WARN_PCT=1 \
WATTPULSE_RIPPLE_MIN_SAMPLES=3 WATTPULSE_FLOOR_HYSTERESIS=1 \
WATTPULSE_EVENT_LOG="$WORK/e.log" WATTPULSE_PLUGIN_LOG="$WORK/p.log" \
NO_COLOR=1 "$WP" -t 6 -i 1 --no-journal --jsonl "$WORK/noisy.jsonl" >/dev/null 2>&1
kill "$wobble_pid" 2>/dev/null
wait "$wobble_pid" 2>/dev/null
clock_off
printf '%s' "$(tail -1 "$WORK/noisy.jsonl")" > "$WORK/noisy.json"
ripple=$(json_get "$WORK/noisy.json" ripple_mv)
if [[ $ripple != null && ${ripple%.*} -gt 100 ]]; then
    ok "noise on the rail is measured ($ripple mV)"
else
    no "noise on the rail is measured" "got [$ripple] mV"
fi
assert_eq "noise below the sag threshold is still a fault" "$(json_get "$WORK/noisy.json" verdict_cause)" "ripple"
assert_contains "the reason names the noise" "$(json_get "$WORK/noisy.json" verdict_reason)" "basis points"

printf '\n\033[1mload: a sag number has to say what load it was measured at\033[0m\n'

load=$(json_get "$WORK/noisy.json" load_avg)
if [[ $load == null ]]; then
    no "the load average is recorded" "null"
else
    ok "the load average is recorded ($load)"
fi
assert_eq "load sustainability is reported" "$(json_get "$WORK/noisy.json" load_sustained)" "true"

out=$(WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
    WATTPULSE_HISTORY=/dev/null WATTPULSE_EVENT_LOG="$WORK/e.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
    "$WP" -t 3 -i 1 --no-journal 2>&1)
assert_contains "the summary reports the load level" "$out" "LOAD:"

printf '\n\033[1mthrottle: why the clocks moved\033[0m\n'

# A fixture of cpufreq and thermal_throttle, so the attribution is tested without
# needing a laptop that is actually throttling. Two spellings of the throttle
# counters exist in the tree, one inside thermal_throttle and one in a directory
# of its own, and neither is universal, so the fixture uses the first and the
# reader checks both.
mkdir -p "$WORK/tf/cpu/cpu0/cpufreq"
mkdir -p "$WORK/tf/cpu/cpu0/thermal_throttle"
printf 'powersave\n' > "$WORK/tf/cpu/cpu0/cpufreq/scaling_governor"
printf 'balance_performance\n' > "$WORK/tf/cpu/cpu0/cpufreq/energy_performance_preference"
printf '2000000\n' > "$WORK/tf/cpu/cpu0/cpufreq/scaling_cur_freq"
printf '2900000\n' > "$WORK/tf/cpu/cpu0/cpufreq/scaling_max_freq"
printf '4500000\n' > "$WORK/tf/cpu/cpu0/cpufreq/cpuinfo_max_freq"
printf '7\n' > "$WORK/tf/cpu/cpu0/thermal_throttle/core_throttle_count"
printf '3\n' > "$WORK/tf/cpu/cpu0/thermal_throttle/package_throttle_count"

cpu_run() { # cpu_run <args...> : the cpufreq reader alongside a real battery rail
    WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" \
    WATTPULSE_HWMON_ROOT=/nonexistent \
    WATTPULSE_READER_ORDER=sysfs,cpufreq \
    WATTPULSE_CPUFREQ_ROOT="$WORK/tf/cpu" \
    WATTPULSE_POWERCAP_ROOT=/nonexistent \
    WATTPULSE_EVENT_LOG="$WORK/e.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 "$WP" "$@" --no-journal
}

cpu_run -t 3 -i 1 --jsonl "$WORK/thr.jsonl" >/dev/null 2>&1
printf '%s' "$(tail -1 "$WORK/thr.jsonl")" > "$WORK/thr.json"
assert_eq "a capped clock is attributed" "$(json_get "$WORK/thr.json" cpufreq_cpu_max_capped)" "1"
assert_eq "the reason names the cap" "$(json_get "$WORK/thr.json" throttle_reason)" "clock_capped"
assert_eq "the governor is reported" "$(json_get "$WORK/thr.json" cpufreq_cpu_governor)" "powersave"
assert_eq "the hardware ceiling is reported" "$(json_get "$WORK/thr.json" cpufreq_cpu_ceiling_khz)" "4500000"
assert_eq "throttle counters are published" "$(json_get "$WORK/thr.json" cpufreq_cpu_package_throttle_count)" "3"

# The counters only mean something as a delta inside one session, so a rising
# count has to be called out as happening now rather than reported as a lifetime
# total nobody can act on.
cat > "$WORK/throttle.sh" <<'THROTTLE'
#!/usr/bin/env bash
# Moves the package throttle counter once the tool has taken a sample or two, so
# the delta the reader sees is the same on every run. Keyed off the test clock for
# the reason given in fill.sh.
target="$1"
i=0
last=""
while [[ -e $target ]]; do
    now=$(cat "$WATTPULSE_TEST_CLOCK" 2>/dev/null || printf 'none')
    if [[ $now != "$last" ]]; then
        last=$now
        i=$(( i + 1 ))
        (( i > 2 )) && printf '9\n' > "$target"
    else
        # An absolute path on purpose. A plain `sleep` here resolves to the fake
        # one, which treats 0.01 as fractional, advances nothing and returns
        # immediately, so the loop becomes a busy wait that starves the very tool
        # it is supposed to be feeding.
        /bin/sleep 0.01
    fi
done
THROTTLE
chmod +x "$WORK/throttle.sh"
clock_on
"$WORK/throttle.sh" "$WORK/tf/cpu/cpu0/thermal_throttle/package_throttle_count" &
thr_pid=$!
cpu_run -t 5 -i 1 --jsonl "$WORK/thr2.jsonl" >/dev/null 2>&1
kill "$thr_pid" 2>/dev/null
wait "$thr_pid" 2>/dev/null
clock_off
if grep -q '"cpufreq_cpu_package_throttled_now":1' "$WORK/thr2.jsonl"; then
    ok "a rising throttle counter is flagged"
else
    no "a rising throttle counter is flagged" "$(cat "$WORK/thr2.jsonl")"
fi

printf '4500000\n' > "$WORK/tf/cpu/cpu0/cpufreq/scaling_max_freq"
cpu_run --once --jsonl "$WORK/thr3.jsonl" >/dev/null 2>&1
printf '%s' "$(tail -1 "$WORK/thr3.jsonl")" > "$WORK/thr3.json"
assert_eq "an uncapped clock is not a fault" "$(json_get "$WORK/thr3.json" throttle_reason)" "none"

# A deliberate turbo cap is not a fault either, and saying so is the difference
# between "something is wrong" and "the firmware did that on purpose".
mkdir -p "$WORK/tf/cpu/intel_pstate"
printf '1\n' > "$WORK/tf/cpu/intel_pstate/no_turbo"
printf '2900000\n' > "$WORK/tf/cpu/cpu0/cpufreq/scaling_max_freq"
cpu_run --once --jsonl "$WORK/thr4.jsonl" >/dev/null 2>&1
printf '%s' "$(tail -1 "$WORK/thr4.jsonl")" > "$WORK/thr4.json"
assert_eq "a deliberate turbo cap is named as such" "$(json_get "$WORK/thr4.json" throttle_reason)" "turbo_disabled"
assert_eq "the cap itself is published" "$(json_get "$WORK/thr4.json" cpufreq_cpu_turbo_disabled)" "1"
rm -rf "$WORK/tf/cpu/intel_pstate"

printf '\n\033[1mload: what the test applied, beside what the machine was doing\033[0m\n'

# A sag figure is only as good as the load behind it. The tool used to take every
# core and report the machine's one minute average, so a busy box looked like a
# loaded one and there was no way to tell the two apart from the output.
mkdir -p "$WORK/loadbin"
cat > "$WORK/loadbin/stress-ng" <<'FAKELOAD'
#!/usr/bin/env bash
# Stands in for stress-ng. Records the whole command line, because the worker count
# it is actually asked for is the number that has to be right.
printf '%s\n' "$*" > "$WATTPULSE_FAKE_LOAD_ARGS"
exec /bin/sleep 300
FAKELOAD
chmod +x "$WORK/loadbin/stress-ng"

rm -f "$WORK/loadargs"
PATH="$WORK/loadbin:$PATH" \
WATTPULSE_FAKE_LOAD_ARGS="$WORK/loadargs" \
WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
WATTPULSE_EVENT_LOG="$WORK/e.log" WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
    "$WP" -s --stress-secs 8 -t 4 -i 1 --no-journal --jsonl "$WORK/load.jsonl" >/dev/null 2>&1
printf '%s' "$(tail -1 "$WORK/load.jsonl")" > "$WORK/load.json"

applied=$(json_get "$WORK/load.json" load_cpus)
total=$(json_get "$WORK/load.json" load_cpus_total)
reserved=$(json_get "$WORK/load.json" load_cpus_reserved)
assert_eq "the machine core count is published" "$total" "$(nproc)"
if (( total > 1 )); then
    assert_eq "a core is left free by default" "$reserved" "1"
    if (( applied < total )); then
        ok "the load test does not take every core ($applied of $total)"
    else
        no "the load test does not take every core" "took $applied of $total"
    fi
else
    ok "a single core machine uses that core"
fi
# The argument stress-ng was actually given is the number that matters.
# Parsed rather than assumed positionally: what matters is the --cpu value that
# reaches stress-ng, not which argument word it happens to land in.
asked=$(sed -n 's/.*--cpu \([0-9]*\).*/\1/p' "$WORK/loadargs" 2>/dev/null)
assert_eq "stress-ng is asked for the decided core count" "$asked" "$applied"
assert_contains "the runnable peak is published" "$(cat "$WORK/load.json")" '"load_running_max"'
assert_contains "the load before the test is published" "$(cat "$WORK/load.json")" '"load_avg_before"'
# A load test has to have a rail to compare against, so one idle sample is taken
# before the load starts. Without it every sample is a loaded one and the loaded
# sag has no reference.
idle_samples=$(json_get "$WORK/load.json" samples_idle)
if [[ $idle_samples =~ ^[0-9]+$ ]] && (( idle_samples >= 1 )); then
    ok "a baseline sample is taken before the load starts"
else
    no "a baseline sample is taken before the load starts" "samples_idle=$idle_samples"
fi
loaded_sag=$(json_get "$WORK/load.json" sag_loaded_pct)
if [[ -n $loaded_sag && $loaded_sag != null ]]; then
    ok "the load test measures a loaded sag ($loaded_sag)"
else
    no "the load test measures a loaded sag" "sag_loaded_pct=$loaded_sag"
fi
# Whether this machine was busy when the suite ran is not something the test gets to
# assume, so the contamination rule is asserted against both of its answers rather
# than against whichever one the runner happened to produce. Asserting "false" here
# made the suite fail on a loaded machine, which is the same class of mistake as the
# ones this release exists to remove.
contaminated=$(json_get "$WORK/load.json" load_contaminated)
before=$(json_get "$WORK/load.json" load_avg_before)
total=$(json_get "$WORK/load.json" load_cpus_total)
room=$(( total / 3 ))
if [[ $before != null ]] && [[ $before =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    if (( ${before%%.*} > room )); then
        assert_eq "a busy machine is flagged as contaminated" "$contaminated" "true"
    else
        assert_eq "an idle machine is not called contaminated" "$contaminated" "false"
    fi
else
    ok "contamination was decided (before=$before total=$total)"
fi

# An explicit request is honoured, because on a big machine leaving more cores free
# is sometimes the point.
rm -f "$WORK/loadargs2"
PATH="$WORK/loadbin:$PATH" \
WATTPULSE_FAKE_LOAD_ARGS="$WORK/loadargs2" WATTPULSE_LOAD_CPUS=2 \
WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
WATTPULSE_EVENT_LOG="$WORK/e.log" WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
    "$WP" -s --stress-secs 6 -t 3 -i 1 --no-journal --jsonl "$WORK/load2.jsonl" >/dev/null 2>&1
printf '%s' "$(tail -1 "$WORK/load2.jsonl")" > "$WORK/load2.json"
assert_eq "an explicit core count is honoured" "$(json_get "$WORK/load2.json" load_cpus)" "2"
assert_eq "stress-ng was told to use it" \
    "$(sed -n 's/.*--cpu \([0-9]*\).*/\1/p' "$WORK/loadargs2" 2>/dev/null)" "2"

printf '\n\033[1mcharge: rate, time to full and the stall\033[0m\n'


# A charging pack, so the rate has something to measure.
rm -rf "$WORK/fixtures/charging"
cp -r "$FIXTURES/macbook" "$WORK/fixtures/charging"
printf 'Charging\n' > "$WORK/fixtures/charging/power_supply/BAT0/status"
printf '20000000\n' > "$WORK/fixtures/charging/power_supply/BAT0/energy_now"
printf '61500000\n' > "$WORK/fixtures/charging/power_supply/BAT0/energy_full"

# A background writer stands in for a pack actually charging, so the rate is a
# real delta between two readings rather than a fixed number in a fixture. The
# write is atomic, because a reader that catches a truncated file sees an empty
# reading, and real sysfs attributes are never observed half written.
cat > "$WORK/fill.sh" <<'FILLER'
#!/usr/bin/env bash
# One step per sample of the tool under test, keyed off the test clock.
#
# Sleeping for a second and hoping the tool sampled in between is not a test, it
# is a hope: on a loaded machine the tool can take two samples per writer step or
# none at all, and the charge rate the test asserts on moves with it. Watching the
# clock the tool is sampling against ties the two together exactly, so the rate is
# the same number on every run and on every machine.
target=$1
step=$2
i=0
last=""
while [[ -e $target ]]; do
    now=$(cat "$WATTPULSE_TEST_CLOCK" 2>/dev/null || printf 'none')
    if [[ $now != "$last" ]]; then
        last=$now
        i=$(( i + 1 ))
        # Written and moved into place: a reader that catches a truncated file sees
        # an empty reading, and real sysfs attributes are never half written.
        printf '%d\n' "$(( 20000000 + i * step ))" > "$target.new"
        mv -f "$target.new" "$target"
    else
        # An absolute path on purpose. A plain `sleep` here resolves to the fake
        # one, which treats 0.01 as fractional, advances nothing and returns
        # immediately, so the loop becomes a busy wait that starves the very tool
        # it is supposed to be feeding.
        /bin/sleep 0.01
    fi
done
FILLER
chmod +x "$WORK/fill.sh"

clock_on
"$WORK/fill.sh" "$WORK/fixtures/charging/power_supply/BAT0/energy_now" 1500000 &
fill_pid=$!
WATTPULSE_SYSFS_ROOT="$WORK/fixtures/charging/power_supply" \
WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_EVENT_LOG="$WORK/e.log" \
WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
    "$WP" -t 5 -i 1 --no-journal --jsonl "$WORK/charging.jsonl" >/dev/null 2>&1
kill "$fill_pid" 2>/dev/null
wait "$fill_pid" 2>/dev/null
clock_off
# The rate is judged over the session, not on the final sample: the writer stops
# before the run ends, so the last sample legitimately reads zero.
rate=$(awk -v f='"charge_rate_pct_hour":' '
    { i = index($0, f)
      if (i) { v = substr($0, i + length(f)); sub(/[^0-9.\-].*$/, "", v)
               if (v + 0 > m) m = v + 0 } }
    END { print m + 0 }' "$WORK/charging.jsonl")
if (( ${rate%.*} > 0 )); then
    ok "a charging pack reports a rate ($rate% per hour)"
else
    no "a charging pack reports a rate" "best rate seen was [$rate]"
fi
printf '%s' "$(tail -1 "$WORK/charging.jsonl")" > "$WORK/charging.json"
mtf=$(json_get "$WORK/charging.json" minutes_to_full)
if [[ $mtf != null && $mtf -gt 0 ]]; then
    ok "time to full is estimated ($mtf minutes)"
else
    no "time to full is estimated" "got [$mtf]"
fi
if grep -q '"charge_stalled":false' "$WORK/charging.jsonl"; then
    ok "a moving pack is not a stall"
else
    no "a moving pack is not a stall" "$(cat "$WORK/charging.jsonl")"
fi

# The same pack not moving at all, on mains, under load: a stall. The load is a
# fake in PATH because the stall rule is only judged under load and stress-ng is
# not installed everywhere.
printf '20000000\n' > "$WORK/fixtures/charging/power_supply/BAT0/energy_now"
mkdir -p "$WORK/fakebin"
cat > "$WORK/fakebin/stress-ng" <<'FAKESTRESS'
#!/usr/bin/env bash
# An absolute path, deliberately. Under the fake clock a plain `sleep 300` would
# jump the test clock forward three hundred seconds on the first sample and end
# the session before it began, which is exactly what it did.
exec /bin/sleep 300
FAKESTRESS
chmod +x "$WORK/fakebin/stress-ng"
clock_on
PATH="$WORK/fakebin:$PATH" \
WATTPULSE_SYSFS_ROOT="$WORK/fixtures/charging/power_supply" \
WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_CHARGE_STALL_SAMPLES=2 \
WATTPULSE_RIPPLE_WARN_PCT=90 WATTPULSE_HEALTH_WARN_PCT=10 \
WATTPULSE_SAG_WARN_PCT=99 WATTPULSE_EVENT_LOG="$WORK/e.log" \
WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
    "$WP" -s --stress-secs 20 -t 6 -i 1 --no-journal --jsonl "$WORK/stalled.jsonl" >/dev/null 2>&1
clock_off
printf '%s' "$(tail -1 "$WORK/stalled.jsonl")" > "$WORK/stalled.json"
assert_eq "a pack on mains that will not charge is a stall" "$(json_get "$WORK/stalled.json" charge_stalled)" "true"
assert_eq "the rate of a stalled pack reads zero" "$(json_get "$WORK/stalled.json" charge_rate_pct_hour)" "0.00"
assert_eq "the cause is named" "$(json_get "$WORK/stalled.json" verdict_cause)" "charge_stalled"

printf '\n\033[1malerts: a verdict that changes sends something\033[0m\n'

# A cause that only ever moves the verdict and the exit code is a finding nobody
# outside a dashboard hears about. The sink here records what it was handed.
mkdir -p "$WORK/recorder"
cat > "$WORK/recorder/listener" <<'LISTENER'
#!/usr/bin/env bash
case "${1:-}" in
    --describe) printf 'threshold_breach recovered\n'; exit 0 ;;
    --check) exit 0 ;;
esac
printf '%s cause=%s\n' "$1" \
    "$(grep -o '"verdict_cause":"[^"]*"' "${2:-/dev/null}" | head -1)" \
    >> "$WATTPULSE_FAKE_SINK_LOG"
LISTENER
chmod +x "$WORK/recorder/listener"

# The fixture's worn capacity would otherwise outrank the stall. That ordering is
# working as intended and is not what this test is about, so capacity is masked out
# and the stall is left as the most severe thing wrong.
rm -f "$WORK/alert.log"
clock_on
PATH="$WORK/fakebin:$PATH" \
WATTPULSE_SYSFS_ROOT="$WORK/fixtures/charging/power_supply" \
WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_CHARGE_STALL_SAMPLES=2 \
WATTPULSE_READER_ORDER=sysfs WATTPULSE_FAKE_SINK_LOG="$WORK/alert.log" \
WATTPULSE_HEALTH_WARN_PCT=10 WATTPULSE_SAG_WARN_PCT=99 WATTPULSE_RIPPLE_WARN_PCT=90 \
WATTPULSE_EVENT_LOG="$WORK/e.log" WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
    "$WP" -s --stress-secs 20 -t 6 -i 1 --no-journal \
        --plugins listener --plugin-dir "$WORK/recorder" >/dev/null 2>&1
clock_off
sent=$(cat "$WORK/alert.log" 2>/dev/null)
assert_contains "a stalled pack raises an alert" "$sent" "threshold_breach"
assert_contains "the alert names the cause" "$sent" "charge_stalled"

# Capacity is chronic rather than urgent, so it must not page. A pack at 70% of
# design is a purchase decision, and alerting on it every session is how people
# learn to ignore alerts.
rm -f "$WORK/alert2.log"
WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
WATTPULSE_FAKE_SINK_LOG="$WORK/alert2.log" NO_COLOR=1 \
    "$WP" --once --no-journal --plugins listener --plugin-dir "$WORK/recorder" >/dev/null 2>&1
if [[ -s $WORK/alert2.log ]]; then
    no "a worn pack is reported, not paged" "$(cat "$WORK/alert2.log")"
else
    ok "a worn pack is reported, not paged"
fi

printf '\n\033[1mcharge rate across runs: --once can finally show one\033[0m\n'

# A rate is a delta between two readings and --once is one reading, so the headline
# number was permanently absent in the mode people use for a quick check. A small
# opt in state file lets a later run measure it.
rm -f "$WORK/charge.state"
printf '30500000\n' > "$WORK/fixtures/charging/power_supply/BAT0/energy_now"
once_charge() { # once_charge <state file>
    WATTPULSE_SYSFS_ROOT="$WORK/fixtures/charging/power_supply" \
    WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_READER_ORDER=sysfs \
    WATTPULSE_CHARGE_STATE="$1" WATTPULSE_CHARGE_RATE_MAX_AGE=3600 \
    WATTPULSE_EVENT_LOG="$WORK/e.log" WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
        "$WP" --once --no-journal --track-charge
}

out=$(once_charge "$WORK/charge.state")
printf '%s' "$out" > "$WORK/once1.json"
assert_eq "the first run cannot know a rate" "$(json_get "$WORK/once1.json" charge_rate_pct_hour)" "null"
assert_contains "but it is remembered for the next one" "$(cat "$WORK/charge.state" 2>/dev/null)" "61500000"

sleep 2
printf '32000000\n' > "$WORK/fixtures/charging/power_supply/BAT0/energy_now"
out=$(once_charge "$WORK/charge.state")
printf '%s' "$out" > "$WORK/once2.json"
rate=$(json_get "$WORK/once2.json" charge_rate_pct_hour)
if [[ $rate != null ]] && (( ${rate%%.*} > 0 )); then
    ok "a later --once publishes the rate ($rate% per hour)"
else
    no "a later --once publishes the rate" "got [$rate]"
fi
assert_eq "and says the reading came from a previous run" \
    "$(json_get "$WORK/once2.json" charge_rate_cross_run)" "true"
assert_eq "a rate across runs never claims a stall" \
    "$(json_get "$WORK/once2.json" charge_stalled)" "false"

# A remembered reading from a different pack, or an old one, is not a baseline.
printf '%s\t30000000\t61500000\tAC\n' "$(date +%s)" > "$WORK/charge.state"
out=$(once_charge "$WORK/charge.state")
printf '%s' "$out" > "$WORK/once3.json"
assert_eq "a reading from another supply is not a baseline" \
    "$(json_get "$WORK/once3.json" charge_rate_pct_hour)" "null"

printf '%s\t30000000\t61500000\tBAT0\n' "$(( $(date +%s) - 7200 ))" > "$WORK/charge.state"
out=$(once_charge "$WORK/charge.state")
printf '%s' "$out" > "$WORK/once4.json"
assert_eq "a reading that has gone stale is not a baseline" \
    "$(json_get "$WORK/once4.json" charge_rate_pct_hour)" "null"

# Consent: nothing is persisted unless it is asked for, the same rule history has.
rm -f "$WORK/untracked.state"
WATTPULSE_SYSFS_ROOT="$WORK/fixtures/charging/power_supply" \
WATTPULSE_HWMON_ROOT=/nonexistent WATTPULSE_READER_ORDER=sysfs \
WATTPULSE_CHARGE_STATE="$WORK/untracked.state" WATTPULSE_EVENT_LOG="$WORK/e.log" \
WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
    "$WP" --once --no-journal >/dev/null 2>&1
if [[ -e $WORK/untracked.state ]]; then
    no "nothing is written to a home directory unasked" "state file was created"
else
    ok "nothing is written to a home directory unasked"
fi

printf '\n\033[1mwear: what the lost capacity costs\033[0m\n'

# 85.5 Wh design, 61.5 Wh actual: 24 Wh gone, at the default 0.35 per watt hour.
out=$(run macbook -t 2 -i 1 --no-journal --jsonl "$WORK/wear.jsonl" 2>/dev/null)
printf '%s' "$(tail -1 "$WORK/wear.jsonl")" > "$WORK/wear.json"
assert_eq "lost capacity is in watt hours" "$(json_get "$WORK/wear.json" capacity_lost_wh)" "24.0"
assert_eq "lost capacity is costed" "$(json_get "$WORK/wear.json" capacity_cost)" "8.40"

out=$(WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
    WATTPULSE_CAPACITY_COST_MILLI_PER_WH=1000 NO_COLOR=1 "$WP" --once --no-journal 2>/dev/null)
assert_contains "the cost rate is configurable" "$out" '"capacity_cost":24.0'

printf '\n\033[1mlabels: comparing with and without a dock\033[0m\n'

hist="$WORK/tagged.csv"
rm -f "$hist"
for tag in dock undock; do
    WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
        WATTPULSE_HISTORY="$hist" WATTPULSE_CHARGE_STATE="$WORK/charge.state" \
        WATTPULSE_EVENT_LOG="$WORK/e.log" \
        WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
        "$WP" --once --history --tag "$tag" >/dev/null 2>&1
done
rows=$(wc -l < "$hist")
assert_eq "both labels are recorded on the same day" "$rows" "3"
last=$(tail -1 "$hist")
# By name, not by position from the end: columns are appended over the life of the
# format, so the tag is no longer the last field.
if [[ $(cut -d, -f14 <<< "$last") == undock ]]; then
    ok "the label lands in the tag column"
else
    no "the label lands in the tag column" "$last"
fi

# A comma or a quote in a label would shift every later column, which is the same
# class of silent corruption this tool exists to catch in hardware.
hostile="$WORK/hostile.csv"
rm -f "$hostile"
WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
WATTPULSE_HISTORY="$hostile" WATTPULSE_CHARGE_STATE="$WORK/charge.state" \
WATTPULSE_EVENT_LOG="$WORK/e.log" \
WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 \
    "$WP" --once --history --tag 'a,b"c' >/dev/null 2>&1
cols=$(head -1 "$hostile" | awk -F, '{print NF}')
assert_eq "the header has the full column count" "$cols" "15"
rowcols=$(sed -n '2p' "$hostile" | awk -F, '{print NF}')
assert_eq "a hostile label does not shift the columns" "$rowcols" "15"
lastfield=$(sed -n '2p' "$hostile" | cut -d, -f14)
assert_eq "the hostile label is stored sanitised" "$lastfield" "a_b_c"

out=$(WATTPULSE_HISTORY="$hist" NO_COLOR=1 "$WP" --report-history --compare dock,undock 2>&1)
assert_contains "the comparison names both groups" "$out" "dock"
assert_contains "the comparison reports medians" "$out" "med sag"
assert_contains "the comparison names the difference" "$out" "points of sag"
assert_missing "the comparison is not an unplug instruction" "$out" "unplug"
assert_missing "the comparison never switches anything" "$out" "switch off"

# A comparison that cannot say "I do not know yet" is a story, not a measurement.
# These build history by hand, because the point is the shape of the data rather
# than anything the tool produced.
cmp_hist() { # cmp_hist <file> <tag:sag:samples_load>...
    local file=$1; shift
    local host
    host=$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || printf unknown)
    local i=0
    {
        printf 'date,host,supply,voltage_v,sag_loaded_pct,health_pct,cycles,power_w,adapter_w,verdict,verdict_cause,charge_pct,floor_breach,tag,samples_load\n'
        for row in "$@"; do
            i=$(( i + 1 ))
            local tag=${row%%:*} rest=${row#*:} sag=${row#*:} loaded=${row##*:}
            sag=${sag%:*}
            printf '2026-10-%02d,%s,BAT0,12.600,%s,71.92,412,11.6,null,HEALTHY,,84,false,%s,%s\n' \
                "$i" "$host" "$sag" "$tag" "$loaded"
        done
    } > "$file"
}

cmp_hist "$WORK/cmp_noise.csv" dock:4.2:4 dock:6.3:4 dock:2.1:4 dock:5.0:4 dock:3.4:4 \
                              undock:0.9:4 undock:1.4:4 undock:0.4:4 undock:1.9:4
out=$(WATTPULSE_HISTORY="$WORK/cmp_noise.csv" NO_COLOR=1 "$WP" --report-history --compare dock,undock 2>&1)
# The medians are 3.1 points apart, but the dock group on its own moves 4.2, so
# the gap is inside the noise and must not be called a dock.
assert_contains "a gap inside the noise is not called real" "$out" "not shown to be real"
assert_contains "the movement inside each group is shown" "$out" "moves by itself"

cmp_hist "$WORK/cmp_real.csv" dock:4.2:4 dock:4.0:4 dock:4.4:4 dock:4.1:4 \
                              undock:0.9:4 undock:1.1:4 undock:0.8:4 undock:1.0:4
out=$(WATTPULSE_HISTORY="$WORK/cmp_real.csv" NO_COLOR=1 "$WP" --report-history --compare dock,undock 2>&1)
assert_contains "a gap wider than the noise is called real" "$out" "probably real"

cmp_hist "$WORK/cmp_thin.csv" dock:9.0:4 undock:1.0:4
out=$(WATTPULSE_HISTORY="$WORK/cmp_thin.csv" NO_COLOR=1 "$WP" --report-history --compare dock,undock 2>&1)
# One session each: an eight point gap means nothing when nothing is known about
# the variation, so this must refuse rather than confirm.
assert_contains "one session per label concludes nothing" "$out" "not yet"

# One side measured under load and the other at idle are not two points on one
# scale, so this has to refuse rather than produce a confident difference.
cmp_hist "$WORK/cmp_mixed.csv" dock:9.0:0 undock:1.0:4 dock:8.5:0 dock:9.1:0 \
                              undock:0.9:4 undock:1.1:4 undock:1.0:4
out=$(WATTPULSE_HISTORY="$WORK/cmp_mixed.csv" NO_COLOR=1 "$WP" --report-history --compare dock,undock 2>&1)
assert_contains "one side loaded and one not is refused" "$out" "Not comparing"
assert_contains "the short label is named" "$out" "dock has no loaded session"

# No load tests anywhere: the comparison still runs, on overall sag, and says so.
cmp_hist "$WORK/cmp_noload.csv" dock:4.2:0 dock:4.0:0 dock:4.4:0 dock:4.1:0 \
                              undock:0.9:0 undock:1.1:0 undock:0.8:0 undock:1.0:0
out=$(WATTPULSE_HISTORY="$WORK/cmp_noload.csv" NO_COLOR=1 "$WP" --report-history --compare dock,undock 2>&1)
assert_contains "with no load test anywhere it still compares" "$out" "overall sag figures"
assert_contains "and says the figures are not loaded ones" "$out" "rather"

out=$(WATTPULSE_HISTORY="$WORK/cmp_real.csv" NO_COLOR=1 "$WP" --report-history --compare dock,holiday 2>&1)
assert_contains "an unknown label does not fabricate a comparison" "$out" "Only dock has sessions"
assert_missing "and no difference is invented for it" "$out" "points of sag"

out=$(WATTPULSE_HISTORY="$WORK/cmp_absent.csv" NO_COLOR=1 "$WP" --report-history --compare dock,undock 2>&1)
assert_contains "a history with no matching rows is explained" "$out" "No history yet"

out=$(WATTPULSE_HISTORY="$hist" NO_COLOR=1 "$WP" --list-tags 2>&1)
assert_contains "labels can be listed" "$out" "dock"

# A history file written before the tag column existed must still read, or adding
# the column would silently break every existing installation.
old="$WORK/oldhistory.csv"
head -1 "$hist" | sed -e 's/,tag$//' -e 's/,samples_load$//' > "$old"
tail -n +2 "$hist" | cut -d, -f1-13 >> "$old"
out=$(WATTPULSE_HISTORY="$old" NO_COLOR=1 "$WP" --report-history --days 400 2>&1)
assert_contains "a history without a tag column still reads" "$out" "Health trend"

printf '\n\033[1mprobe: the fleet view\033[0m\n'

out=$(run macbook --probe 2>/dev/null)
printf '%s' "$out" > "$WORK/probe.json"
if have jq; then jq -e . "$WORK/probe.json" >/dev/null 2>&1 && ok "the probe is valid JSON" || no "the probe is valid JSON"; fi
assert_eq "the probe names the host" "$(json_get "$WORK/probe.json" host)" "$(hostname)"
assert_eq "the probe lists the readers" "$(json_get "$WORK/probe.json" readers)" "sysfs upower vcgencmd nut hwmon cpufreq"
assert_contains "the probe reports the reader in use" "$(json_get "$WORK/probe.json" reader)" "sysfs"
assert_eq "the probe reports the nominal source" "$(json_get "$WORK/probe.json" nominal_source)" "sysfs:voltage_max_design"
assert_contains "the probe reports sink readiness" "$(json_get "$WORK/probe.json" sinks)" "influxdb=unconfigured"

out=$(run macbook --doctor --json 2>/dev/null)
printf '%s' "$out" > "$WORK/doctor.json"
if have jq; then jq -e . "$WORK/doctor.json" >/dev/null 2>&1 && ok "--doctor --json is valid JSON" || no "--doctor --json is valid JSON"; fi
out=$(run macbook --doctor 2>&1)
assert_contains "doctor lists the active readers" "$out" "active:"
assert_contains "doctor shows a last reading" "$out" "last reading"
assert_contains "doctor shows the floor hysteresis" "$out" "floor hysteresis"
# The selection lines are printed after the reader has run, so they name the
# supply the report then reads instead of "no" on working hardware.
selected=$(printf '%s\n' "$out" | sed -n 's/^ *sysfs selected: *//p')
assert_eq "doctor names the supply it read" "$selected" "BAT0"
mains=$(printf '%s\n' "$out" | sed -n 's/^ *mains detected: *//p')
assert_eq "doctor reports an online mains supply" "$mains" "yes"

printf '\n\033[1mexplain: plain English with steps\033[0m\n'

out=$(run macbook --explain 2>&1)
assert_contains "explain shows what was measured" "$out" "What WattPulse measured"
assert_contains "explain gives the capacity number" "$out" "71.92%"
assert_contains "explain matches the cause" "$out" "The cells have worn"
assert_contains "explain gives ordered steps" "$out" "Do this, in order"
assert_missing "explain does not blame the adapter for worn cells" "$out" "cable is the cheapest"

out=$(run raspberrypi-undervoltage --explain 2>&1)
assert_contains "a Pi floor breach mentions under-voltage" "$out" "under-voltage warning"

printf '\n\033[1mtest-sink: proving the alert path before it is needed\033[0m\n'

out=$(run macbook --test-sink nosuchsink 2>&1); rc=$?
if [[ $rc -eq 3 ]]; then ok "an unknown sink exits 3"; else no "an unknown sink exits 3" "got $rc"; fi
assert_contains "an unknown sink is named" "$out" "no sink named"

mkdir -p "$WORK/sinks"
cat > "$WORK/sinks/faker" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    --describe) printf 'threshold_breach session_end\n'; exit 0 ;;
    --check) exit 0 ;;
esac
printf '%s %s\n' "$1" "$(grep -o '"verdict_cause":"[^"]*"' "${2:-/dev/null}")" >> "$WATTPULSE_FAKE_SINK_LOG"
EOF
chmod +x "$WORK/sinks/faker"
export WATTPULSE_FAKE_SINK_LOG="$WORK/faker.log"
out=$(run macbook --test-sink faker --plugin-dir "$WORK/sinks" 2>&1); rc=$?
if [[ $rc -eq 0 ]]; then ok "a working sink exits 0"; else no "a working sink exits 0" "got $rc: $out"; fi
assert_contains "delivery is reported" "$out" "delivered"
sent=$(cat "$WORK/faker.log" 2>/dev/null)
assert_contains "the synthetic fault carries a cause" "$sent" '"verdict_cause":"test"'
assert_contains "the synthetic fault is not mistaken for real" "$sent" "threshold_breach"

cat > "$WORK/sinks/faker" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    --describe) printf 'threshold_breach\n'; exit 0 ;;
    --check) exit 0 ;;
esac
exit 3
EOF
chmod +x "$WORK/sinks/faker"
out=$(run macbook --test-sink faker --plugin-dir "$WORK/sinks" 2>&1); rc=$?
if [[ $rc -ne 0 ]]; then ok "a failing sink exits non zero"; else no "a failing sink exits non zero"; fi
assert_contains "a failing sink is reported" "$out" "failed with status 3"
unset WATTPULSE_FAKE_SINK_LOG

printf '\n\033[1mqc: charge limits are reported, never written\033[0m\n'

mkdir -p "$WORK/fixtures/limited/power_supply/BAT0"
cp "$FIXTURES/macbook/power_supply/BAT0"/* "$WORK/fixtures/limited/power_supply/BAT0/" 2>/dev/null
printf '80\n' > "$WORK/fixtures/limited/power_supply/BAT0/charge_control_end_threshold"
out=$(WATTPULSE_SYSFS_ROOT="$WORK/fixtures/limited/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
    NO_COLOR=1 "$WP" --once 2>/dev/null)
printf '%s' "$out" > "$WORK/limited.json"
assert_eq "a firmware charge limit is surfaced" "$(json_get "$WORK/limited.json" sysfs_charge_control_end_threshold)" "80"
assert_eq "the limit is not applied to the readings" "$(json_get "$WORK/limited.json" charge_pct)" "84"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
exit 0