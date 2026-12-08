#!/usr/bin/env bash
# WattPulse reader tests.
#
# Each reader gets a fixture tree and one reader forced on with
# WATTPULSE_READER_ORDER, so a test proves what that reader sees rather than what
# the machine running the suite happens to have.

set -uo pipefail

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
ROOT_DIR=$(cd -- "$TESTS_DIR/.." && pwd -P)
WP="$ROOT_DIR/wattpulse.sh"
FIXTURES="$TESTS_DIR/fixtures"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/wattpulse-readers.XXXXXX") || exit 1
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

assert_eq() {
    if [[ $2 == "$3" ]]; then ok "$1"; else no "$1" "got:  [$2]" "want: [$3]"; fi
}

have() { command -v "$1" &>/dev/null; }

json_get() {
    if have jq; then jq -r --arg k "$2" '.[$k] // "null"' "$1"
    elif have python3; then
        python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); v=d.get(sys.argv[2]); print("null" if v is None else v)' "$1" "$2"
    else
        tr ',' '\n' < "$1" | grep -m1 -F "\"$2\":" | sed -e 's/^[^:]*:[[:space:]]*//' -e 's/^"//' -e 's/"$//'
    fi
}

# run <fixture> <reader-order> <args...>
run() {
    local fixture=$1 order=$2; shift 2
    WATTPULSE_SYSFS_ROOT="$FIXTURES/$fixture/power_supply" \
    WATTPULSE_HWMON_ROOT="$FIXTURES/$fixture/hwmon" \
    WATTPULSE_READER_ORDER="$order" \
    WATTPULSE_EVENT_LOG="$WORK/events.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/plugins.log" \
    NO_COLOR=1 "$WP" "$@"
}

printf '\033[1mreader: hwmon desktop rails\033[0m\n'

out=$(run desktop-rails hwmon --once 2>/dev/null)
printf '%s' "$out" > "$WORK/rails.json"
assert_eq "the 12V rail is the primary" "$(json_get "$WORK/rails.json" voltage_v)" "12.210"
assert_eq "nominal comes from the highest ceiling" "$(json_get "$WORK/rails.json" voltage_nominal_v)" "12.600"
assert_eq "the critical floor comes from in_crit" "$(json_get "$WORK/rails.json" voltage_floor_v)" "11.000"
assert_eq "the supply is named for the dashboard" "$(json_get "$WORK/rails.json" supply)" "hwmon it8728 Vcore"
assert_eq "a healthy rail is healthy" "$(json_get "$WORK/rails.json" verdict)" "HEALTHY"

out=$(run desktop-rails-sag hwmon --once 2>/dev/null)
printf '%s' "$out" > "$WORK/rails_sag.json"
assert_eq "a sagging rail is still measured" "$(json_get "$WORK/rails_sag.json" voltage_v)" "10.900"
assert_eq "a sagging rail breaches the absolute floor" "$(json_get "$WORK/rails_sag.json" floor_breach)" "true"

printf '\033[1mreader: hwmon threshold is the floor, not a sag percentage\033[0m\n'

# 11.69V against a 12.6V nominal is 7% sag, below the 15% brownout threshold, but
# the driver says the rail is below its own critical limit. The absolute rule has
# to win, otherwise a dying PSU hides behind a comfortable looking percentage.
out=$(WATTPULSE_SYSFS_ROOT=/nonexistent WATTPULSE_HWMON_ROOT="$FIXTURES/desktop-rails-sag/hwmon" \
    WATTPULSE_READER_ORDER=hwmon WATTPULSE_EVENT_LOG="$WORK/e.log" \
    WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 "$WP" --once 2>/dev/null); rc=$?
printf '%s' "$out" > "$WORK/rails_below.json"
assert_eq "a rail below in_crit is a floor breach" "$(json_get "$WORK/rails_below.json" floor_breach)" "true"
assert_eq "a rail below in_crit is a fault" "$(json_get "$WORK/rails_below.json" verdict)" "BROWNOUT"
if [[ $rc -eq 1 ]]; then ok "a rail below in_crit exits 1"; else no "a rail below in_crit exits 1" "got $rc"; fi

printf '\033[1mreader: reader order and detection\033[0m\n'

out=$(run macbook "sysfs,hwmon" --doctor 2>/dev/null)
if [[ $out == *sysfs* ]]; then ok "doctor names the active readers"; else no "doctor names the active readers" "$(printf '%s' "$out" | head -5)"; fi

out=$(run macbook "nosuchreader" --once 2>&1)
if [[ $out == *"unknown reader in WATTPULSE_READER_ORDER"* ]]; then
    ok "an unknown reader name is reported"
else
    no "an unknown reader name is reported" "$out"
fi

printf '\033[1mreader: vcgencmd throttle decoding\033[0m\n'

# vcgencmd get_throttled bitmask decoding, checked against the firmware layout
# without needing a Pi.
mkdir -p "$WORK/fakebin"
cat > "$WORK/fakebin/vcgencmd" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} == get_throttled ]] || exit 1
printf 'throttled=0x%s\n' "$FAKE_THROTTLED"
EOF
chmod +x "$WORK/fakebin/vcgencmd"

vc_case() { # vc_case <hex> <key> <expected> <description>
    local hex=$1 key=$2 want=$3 desc=$4
    mkdir -p "$WORK/vc/hwmon"
    local json
    json=$(PATH="$WORK/fakebin:$PATH" FAKE_THROTTLED="$hex" \
        WATTPULSE_SYSFS_ROOT=/nonexistent WATTPULSE_HWMON_ROOT="$WORK/vc/hwmon" \
        WATTPULSE_READER_ORDER=vcgencmd WATTPULSE_EVENT_LOG="$WORK/e.log" \
        WATTPULSE_PLUGIN_LOG="$WORK/p.log" NO_COLOR=1 "$WP" --once 2>/dev/null)
    printf '%s' "$json" > "$WORK/vc.json"
    assert_eq "$desc" "$(json_get "$WORK/vc.json" "$key")" "$want"
}

vc_case 1 "vcgencmd_under_voltage_now" "1" "bit 0 is under-voltage now"
vc_case 2 "vcgencmd_frequency_capped_now" "1" "bit 1 is frequency capped now"
vc_case 4 "vcgencmd_throttled_now" "1" "bit 2 is throttled now"
vc_case 8 "vcgencmd_thermal_active_now" "1" "bit 3 is the soft temperature limit now"
vc_case 10000 "vcgencmd_under_voltage_seen" "1" "bit 16 is under-voltage since boot"
vc_case 20000 "vcgencmd_frequency_capped_seen" "1" "bit 17 is frequency capped since boot"
vc_case 20000 "vcgencmd_frequency_capped" "1" "the older capped field still follows bit 17"
vc_case 40000 "vcgencmd_throttled_seen" "1" "bit 18 is throttled since boot"
vc_case 80000 "vcgencmd_thermal_seen" "1" "bit 19 is the soft temperature limit since boot"

# vc_flags <hex> <flags expected set> <reason> <description>: every flag is
# asserted, so a bit that leaks into a second field fails too.
vc_flags() {
    local hex=$1 set=" $2 " reason=$3 desc=$4 key got="" want="" value
    vc_case "$hex" "vcgencmd_throttle_reason_now" "$reason" "$desc: reason"
    for key in under_voltage_now frequency_capped_now throttled_now thermal_active_now \
               under_voltage_seen frequency_capped_seen throttled_seen thermal_seen; do
        value=0
        [[ $set == *" $key "* ]] && value=1
        want+="$key=$value "
        got+="$key=$(json_get "$WORK/vc.json" "vcgencmd_$key") "
    done
    assert_eq "$desc: flags" "$got" "$want"
}

# A Pi 5 with no history prints a single digit.
vc_flags 0 "" "null" "0x0, a healthy Pi"
vc_flags 50005 "under_voltage_now throttled_now under_voltage_seen throttled_seen" \
    "under-voltage + throttled" "0x50005, a weak supply while it happens"
vc_flags 50000 "under_voltage_seen throttled_seen" "null" "0x50000, afterwards nothing is current"
vc_flags 80008 "thermal_active_now thermal_seen" "thermal limit" "0x80008, the soft temperature limit"
vc_case 00000 "vcgencmd_throttled_hex" "0x00000" "a full-width zero reads the same"
vc_case 50005 "vcgencmd_throttled_hex" "0x50005" "the raw bitmask is reported verbatim"
vc_case 3 "vcgencmd_throttle_reason_now" "under-voltage + frequency capped" "the reason names both causes"

printf '\033[1mreader: NUT UPS on battery\033[0m\n'

cat > "$WORK/fakebin/upsc" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} == -l ]] && { printf 'myups\n'; exit 0; }
cat <<OUT
battery.runtime: 1425
battery.voltage: 27.10
input.transfer.reason: input voltage out of range
input.voltage: 231
ups.efficiency: 94
ups.load: 38
ups.status: OL CHRG
ups.temperature: 27.4
ups.type: online
OUT
EOF
chmod +x "$WORK/fakebin/upsc"

out=$(PATH="$WORK/fakebin:$PATH" WATTPULSE_SYSFS_ROOT=/nonexistent \
    WATTPULSE_HWMON_ROOT="$WORK/vc/hwmon" WATTPULSE_READER_ORDER=nut \
    WATTPULSE_EVENT_LOG="$WORK/e.log" WATTPULSE_PLUGIN_LOG="$WORK/p.log" \
    NO_COLOR=1 "$WP" --once 2>/dev/null)
printf '%s' "$out" > "$WORK/nut.json"
assert_eq "input voltage is read" "$(json_get "$WORK/nut.json" voltage_v)" "231.000"
assert_eq "the UPS name is recorded" "$(json_get "$WORK/nut.json" nut_ups_name)" "myups"
assert_eq "load percentage is read" "$(json_get "$WORK/nut.json" nut_ups_load_pct)" "38"
assert_eq "runtime is read" "$(json_get "$WORK/nut.json" nut_ups_runtime_s)" "1425"
assert_eq "on line status is not on battery" "$(json_get "$WORK/nut.json" nut_ups_on_battery)" "0"

cat > "$WORK/fakebin/upsc" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} == -l ]] && { printf 'myups\n'; exit 0; }
cat <<OUT
battery.runtime: 214
input.voltage: 189
ups.load: 71
ups.status: OB DISCHRG
ups.type: online
OUT
EOF
out=$(PATH="$WORK/fakebin:$PATH" WATTPULSE_SYSFS_ROOT=/nonexistent \
    WATTPULSE_HWMON_ROOT="$WORK/vc/hwmon" WATTPULSE_READER_ORDER=nut \
    WATTPULSE_EVENT_LOG="$WORK/e.log" WATTPULSE_PLUGIN_LOG="$WORK/p.log" \
    NO_COLOR=1 "$WP" --once 2>/dev/null); rc=$?
printf '%s' "$out" > "$WORK/nut_ob.json"
assert_eq "on battery is detected from OB" "$(json_get "$WORK/nut_ob.json" nut_ups_on_battery)" "1"
assert_eq "the low input voltage is read" "$(json_get "$WORK/nut_ob.json" voltage_v)" "189.000"
if [[ $rc -eq 1 ]]; then ok "mains instability exits 1"; else no "mains instability exits 1" "got $rc"; fi

# A status flag is a word, not a substring. The old test asked whether the
# status contained "ol", which read every other flag as on line unless it
# happened to match, and the default branch then called it on battery. A boost
# flag on its own is the case that tells the two rules apart.
cat > "$WORK/fakebin/upsc" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} == -l ]] && { printf 'myups\n'; exit 0; }
cat <<OUT
battery.runtime: 900
input.voltage: 208
ups.load: 55
ups.status: BOOST
ups.type: online
OUT
EOF
out=$(PATH="$WORK/fakebin:$PATH" WATTPULSE_SYSFS_ROOT=/nonexistent \
    WATTPULSE_HWMON_ROOT="$WORK/vc/hwmon" WATTPULSE_READER_ORDER=nut \
    WATTPULSE_EVENT_LOG="$WORK/e.log" WATTPULSE_PLUGIN_LOG="$WORK/p.log" \
    NO_COLOR=1 "$WP" --once 2>/dev/null)
printf '%s' "$out" > "$WORK/nut_boost.json"
assert_eq "a boost flag without OB is not on battery" "$(json_get "$WORK/nut_boost.json" nut_ups_on_battery)" "0"

printf '\033[1mthe sysfs reader, one concern at a time\033[0m\n'

# The reader was one 178 line function because reading a supply genuinely is one
# job. It is now seven, and this checks each piece on its own, which is the reason
# for splitting it: a fault inside one part used to mean reading the whole thing.
#
# The pieces are called in a subshell that has sourced the tool's libraries, so the
# functions under test are the ones the tool actually runs rather than a copy.
read_part() { # read_part <function> [root] : run one reader piece, print key=value
    (
        set +u
        # shellcheck disable=SC1090
        source "$ROOT_DIR/lib/common.sh"
        for m in core/state core/measure; do
            # shellcheck disable=SC1090
            source "$ROOT_DIR/lib/$m.sh"
        done
        for m in readers/_contract readers/10-sysfs; do
            # shellcheck disable=SC1090
            source "$ROOT_DIR/lib/$m.sh"
        done
        # shellcheck disable=SC2034
        [[ -n ${2:-} ]] && WATTPULSE_SYSFS_ROOT=$2
        case "$1" in
            select)
                ps_cache_uevents
                sysfs_select_rail || exit 1
                printf 'bat=%s\n' "$BAT_SUPPLY"
                ;;
            energy)
                ps_cache_uevents
                BAT_SUPPLY=BAT0
                wp_ctx_reset sysfs
                sysfs_read_energy
                # Context is recorded per reader and merged by the framework, so a
                # piece running on its own has to flush for the lookup to see it.
                wp_ctx_flush
                printf 'now=%s full=%s unit=%s health=%s ctx=%s\n' \
                    "$PS_ENERGY_NOW_UWH" "$PS_ENERGY_FULL_UWH" "$PS_ENERGY_UNIT" \
                    "$PS_HEALTH_PCT" "$(wp_ctx_get sysfs_energy_full_uwh)"
                ;;
            power)
                ps_cache_uevents
                BAT_SUPPLY=BAT0
                # shellcheck disable=SC2034
                PS_VOLT_UV=12600000
                # shellcheck disable=SC2034
                PS_CURRENT_UA=920000
                sysfs_read_power
                wp_ctx_reset sysfs
                wp_ctx_flush
                printf 'mw=%s\n' "${PS_POWER_MW:-unset}"
                ;;
            reneg)
                ps_cache_uevents
                BAT_SUPPLY=BAT0
                # shellcheck disable=SC2034
                PD_SUPPLY=USB0
                sysfs_read_renegotiation
                printf 'changes=%s\n' "$(wp_ctx_get sysfs_pd_voltage_changes)"
                ;;
        esac
    )
}

out=$(read_part select "$FIXTURES/macbook/power_supply" 2>/dev/null)
assert_eq "a rail is selected on its own" "$out" "bat=BAT0"

out=$(read_part energy "$FIXTURES/macbook/power_supply" 2>/dev/null)
case $out in
    *now=51660000*full=61500000*unit=uWh*) ok "the charge state piece reads energy, full and the unit" ;;
    *) no "the charge state piece reads energy, full and the unit" "got [$out]" ;;
esac
case $out in
    *ctx=61500000*) ok "and publishes the reading as context" ;;
    *) no "and publishes the reading as context" "got [$out]" ;;
esac

out=$(read_part power "$FIXTURES/macbook/power_supply" 2>/dev/null)
mw=${out#mw=}
if [[ $mw =~ ^[0-9]+$ ]] && (( mw > 0 )); then
    ok "the power piece derives milliwatts on its own ($mw)"
else
    no "the power piece derives milliwatts on its own" "got [$out]"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
exit 0