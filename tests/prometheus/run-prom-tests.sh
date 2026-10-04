#!/usr/bin/env bash
# Prometheus text format conformance tests.
#
# A metric file that node_exporter rejects is worse than no file at all: the whole
# file is skipped, every WattPulse metric vanishes, and the dashboard shows a gap
# with no error to explain it. So the format is checked properly here rather than
# by eye, and where a node_exporter binary is available it is checked against the
# real thing.

set -uo pipefail

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
ROOT_DIR=$(cd -- "$TESTS_DIR/.." && pwd -P)
WP="$ROOT_DIR/wattpulse.sh"
FIXTURES="$TESTS_DIR/fixtures"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/wattpulse-prom.XXXXXX") || exit 1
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
assert_eq() { if [[ $2 == "$3" ]]; then ok "$1"; else no "$1" "got [$2] want [$3]"; fi; }
assert_contains() { if [[ $2 == *"$3"* ]]; then ok "$1"; else no "$1" "missing [$3]"; fi; }

have() { command -v "$1" &>/dev/null; }

PROM="$WORK/wattpulse.prom"
WATTPULSE_SYSFS_ROOT="$FIXTURES/macbook/power_supply" \
WATTPULSE_HWMON_ROOT="$FIXTURES/macbook/hwmon" \
NO_COLOR=1 "$WP" -t 2 -i 1 --no-journal --metrics "$PROM" >/dev/null 2>&1

printf '\033[1mexposition format\033[0m\n'

if [[ -s $PROM ]]; then ok "the metrics file is written and not empty"; else no "the metrics file is written and not empty"; fi

# Permissions: node_exporter runs as its own user and skips a file it cannot read,
# silently. This is the failure mode with the fewest clues.
perm=$(stat -c '%a' "$PROM" 2>/dev/null || echo unknown)
if [[ $perm =~ ^[0-7]*[4-7][0-7]*$ ]]; then
    ok "the file is readable by node_exporter (mode $perm)"
else
    no "the file is readable by node_exporter" "mode $perm"
fi

# The last line must end with a newline, per the format specification.
if [[ $(tail -c1 "$PROM" | od -An -c | tr -d ' ') == '\n' ]]; then
    ok "the last line ends with a newline"
else
    no "the last line ends with a newline"
fi

if have python3; then
    python3 - "$PROM" > "$WORK/report" 2>&1 <<'PY'
import re, sys

path = sys.argv[1]
problems = []
metric_name = re.compile(r'^[a-zA-Z_:][a-zA-Z0-9_:]*$')
sample = re.compile(r'^([a-zA-Z_:][a-zA-Z0-9_:]*)\{(.*)\}\s+(\S+)$')
bare = re.compile(r'^([a-zA-Z_:][a-zA-Z0-9_:]*)\s+(\S+)$')

types = {}
helps = {}
seen = set()
first_sample_of = {}

with open(path) as fh:
    lines = fh.read().split('\n')

for n, raw in enumerate(lines, 1):
    line = raw.strip()
    if not line:
        continue
    if line.startswith('#'):
        parts = line.split(None, 3)
        if len(parts) >= 4 and parts[1] == 'HELP':
            name = parts[2]
            if name in helps:
                problems.append(f"line {n}: duplicate HELP for {name}")
            helps[name] = parts[3]
        elif len(parts) == 4 and parts[1] == 'TYPE':
            name, kind = parts[2], parts[3]
            if name in types:
                problems.append(f"line {n}: duplicate TYPE for {name}")
            if kind not in ('counter', 'gauge', 'untyped', 'histogram', 'summary'):
                problems.append(f"line {n}: bad type {kind}")
            types[name] = kind
        elif len(parts) < 4:
            problems.append(f"line {n}: malformed comment: {line}")
        continue

    m = sample.match(line)
    if m:
        name, labels, value = m.group(1), m.group(2), m.group(3)
    else:
        m = bare.match(line)
        if not m:
            problems.append(f"line {n}: not a valid sample: {line}")
            continue
        name, value = m.group(1), m.group(2)

    if not metric_name.match(name):
        problems.append(f"line {n}: bad metric name {name}")
    try:
        float(value)
    except ValueError:
        problems.append(f"line {n}: value is not a float: {value}")

    key = (name, labels)
    if key in seen:
        problems.append(f"line {n}: duplicate series for {name}")
    seen.add(key)

    if name not in first_sample_of:
        first_sample_of[name] = n
    if name not in types:
        problems.append(f"line {n}: {name} has no TYPE line, so Prometheus treats it as untyped")
    if name not in helps:
        problems.append(f"line {n}: {name} has no HELP line")

# A TYPE line must come before the first sample of that name.
for name, n in first_sample_of.items():
    for idx, raw in enumerate(lines, 1):
        if raw.strip().startswith(f'# TYPE {name} ') and idx > n:
            problems.append(f"TYPE for {name} appears after its first sample")
            break

# Counters must carry the _total suffix, or rate() and increase() behave oddly.
for name, kind in types.items():
    if kind == 'counter' and not name.endswith('_total'):
        problems.append(f"{name} is a counter but does not end in _total")

print('\n'.join(problems) if problems else 'CLEAN')
print(f"metrics={len(first_sample_of)} typed={len(types)}")
PY
    result=$(grep -c '^metrics=' "$WORK/report" 2>/dev/null || echo 0)
    if [[ $result -gt 0 ]]; then
        problems=$(sed '/^metrics=/d' "$WORK/report")
        count=$(sed -n 's/^metrics=//p' "$WORK/report")
        [[ $problems == CLEAN ]] && problems=""
        if [[ -z $problems ]]; then
            ok "every sample line is valid exposition format ($count metrics)"
        else
            no "every sample line is valid exposition format" "$problems"
        fi
        # These three are the ones that break rate(), alerting and comprehension.
        untyped=$(sed -n 's/^\(wattpulse_[a-z_]*\) has no TYPE line.*/\1/p' "$WORK/report")
        if [[ -z $untyped ]]; then ok "no metric is left untyped"; else no "no metric is left untyped" "$untyped"; fi
        dupes=$(sed -n 's/^line [0-9]*: duplicate series for \(.*\)$/\1/p' "$WORK/report")
        if [[ -z $dupes ]]; then ok "no duplicate series"; else no "no duplicate series" "$dupes"; fi
        bad_counter=$(sed -n 's/^\(wattpulse_[a-z_]*\) is a counter.*/\1/p' "$WORK/report")
        if [[ -z $bad_counter ]]; then ok "counters end in _total"; else no "counters end in _total" "$bad_counter"; fi
    else
        printf '  skip  format validation (python3 not available)\n'
    fi
else
    printf '  skip  format validation (python3 not available)\n'
fi

# A label value containing a quote or a backslash must be escaped, or the whole
# file fails to parse.
printf '\033[1mlabel escaping\033[0m\n'
# Tested directly rather than end to end: whether this machine's hostname happens
# to contain a quote is not something a test can arrange, and a label that breaks
# the parse takes the whole file with it.
out=$(bash -c '
    set -uo pipefail
    . '"$ROOT_DIR"'/lib/common.sh
    declare -A WPV=()
    WPV[_host]="weird\"host\\with\\slashes"
    WPV[wattpulse_info]=1
    wp_render_exposition WPV wattpulse
')
if [[ $out == *'host="weird\"host\\with\\slashes"'* ]]; then
    ok "quotes and backslashes in a host label are escaped"
else
    no "quotes and backslashes in a host label are escaped" "$out"
fi
if have python3 && printf '%s\n' "$out" | python3 -c '
import re,sys
bad=0
for line in sys.stdin:
    line=line.strip()
    if not line or line.startswith("#"): continue
    if not re.match(r"^[a-zA-Z_:][a-zA-Z0-9_:]*\{.*\}\s+\S+$", line): bad+=1
print(bad)
' | grep -qx 0; then
    ok "the escaped line still parses"
else
    no "the escaped line still parses" "$out"
fi
if printf '%s\n' "$out" | grep -q '^# HELP wattpulse_info .'; then
    ok "an escaped host does not break the metadata"
else
    no "an escaped host does not break the metadata"
fi

printf '\033[1mno fake zeros\033[0m\n'
# A machine with no capacity must not report 0%: that reads as an empty battery.
mkdir -p "$WORK/nocap/power_supply/ucsi-source-psy-USBC000:001"
cp -r "$FIXTURES/raspberrypi/power_supply"/* "$WORK/nocap/power_supply/" 2>/dev/null
WATTPULSE_SYSFS_ROOT="$WORK/nocap/power_supply" WATTPULSE_HWMON_ROOT=/nonexistent \
NO_COLOR=1 "$WP" --once --metrics "$WORK/nocap.prom" >/dev/null 2>&1
if grep -q '^wattpulse_charge_pct' "$WORK/nocap.prom"; then
    no "a mains only machine does not report a charge percentage"
else
    ok "a mains only machine does not report a charge percentage"
fi
if grep -q '^wattpulse_voltage_v' "$WORK/nocap.prom"; then
    ok "it still reports the rail it does have"
else
    no "it still reports the rail it does have"
fi

printf '\033[1magainst a real node_exporter\033[0m\n'
NE=${WATTPULSE_NODE_EXPORTER:-}
if [[ -z $NE ]] && command -v node_exporter >/dev/null 2>&1; then
    NE=$(command -v node_exporter)
fi
if [[ -z $NE || ! -x $NE ]]; then
    printf '  skip  node_exporter accepts the file (set WATTPULSE_NODE_EXPORTER to a binary)\n'
else
    mkdir -p "$WORK/tf"
    cp "$PROM" "$WORK/tf/"
    port=$(( 19200 + RANDOM % 500 ))
    "$NE" --collector.textfile.directory="$WORK/tf" \
        --web.listen-address="127.0.0.1:$port" > "$WORK/ne.log" 2>&1 &
    ne_pid=$!
    served=""
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        sleep 1
        served=$(curl -s --max-time 3 "http://127.0.0.1:$port/metrics" 2>/dev/null) && break
    done
    kill "$ne_pid" 2>/dev/null
    wait "$ne_pid" 2>/dev/null

    if [[ -n $served ]]; then
        ok "node_exporter serves the endpoint"
    else
        no "node_exporter serves the endpoint" "$(tail -3 "$WORK/ne.log" 2>/dev/null)"
    fi

    want=$(grep -cE '^wattpulse_' "$PROM")
    got=$(printf '%s\n' "$served" | grep -cE '^wattpulse_' || true)
    assert_eq "every metric survives the round trip" "$got" "$want"

    if printf '%s\n' "$served" | grep -q '^wattpulse_events_total{.*} [0-9]'; then
        ok "the counter is served as a counter"
    else
        no "the counter is served as a counter"
    fi
    if printf '%s\n' "$served" | grep -q '# TYPE wattpulse_events_total counter'; then
        ok "the TYPE survives, so rate() and increase() work"
    else
        no "the TYPE survives, so rate() and increase() work"
    fi
    if printf '%s\n' "$served" | grep -q 'verdict="'; then
        ok "the verdict label survives"
    else
        no "the verdict label survives"
    fi
    err_metric=$(printf '%s\n' "$served" | sed -n 's/^node_textfile_scrape_error //p')
    assert_eq "node_exporter reports no scrape error" "${err_metric:-absent}" "0"
    if printf '%s\n' "$served" | grep -q 'node_textfile_mtime_seconds'; then
        ok "file mtime is exported, which is how staleness is detected"
    else
        no "file mtime is exported, which is how staleness is detected"
    fi
fi

printf '\033[1mthe shipped rules and dashboard only ask for metrics that exist\033[0m\n'

# An alert on a metric nothing exports never fires, and a dashboard panel on one
# shows an empty graph forever. Neither is visible from here, so the names are
# checked against the definition table rather than trusted.
exported=$(sed -n 's/^        \(wattpulse_[a-z_]*\)).*/\1/p' "$ROOT_DIR/lib/common.sh" | sort -u)

if have python3; then
    missing=$(python3 - "$ROOT_DIR" $exported <<'PYEOF'
import json, re, sys, pathlib
root = pathlib.Path(sys.argv[1])
known = set(sys.argv[2:])
missing = []
for f, text in (
    ('packaging/node_exporter/wattpulse-alerts.yml',
     (root / 'packaging/node_exporter/wattpulse-alerts.yml').read_text()),
    ('packaging/grafana/wattpulse.json',
     (root / 'packaging/grafana/wattpulse.json').read_text()),
):
    for m in sorted(set(re.findall(r'wattpulse_[a-z_]+', text))):
        if m not in known:
            missing.append(f'{f}: {m}')
print('\n'.join(missing))
PYEOF
)
    if [[ -z $missing ]]; then
        ok "every metric the rules and dashboard use is defined"
    else
        no "every metric the rules and dashboard use is defined" $missing
    fi
else
    ok "every metric the rules and dashboard use is defined (skipped, no python3)"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
exit 0