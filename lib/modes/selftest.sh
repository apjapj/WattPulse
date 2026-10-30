#!/usr/bin/env bash
# WattPulse: --selftest: pure internal checks, no hardware needed, used by CI.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# --selftest. Pure internal checks, no hardware needed, used by CI.
# ---------------------------------------------------------------------------
SELFTEST_FAILURES=0
assert_eq() {
    local desc=$1 got=$2 want=$3
    if [[ $got == "$want" ]]; then
        printf '  ok    %s\n' "$desc"
    else
        printf '  FAIL  %s: got [%s] want [%s]\n' "$desc" "$got" "$want"
        SELFTEST_FAILURES=$(( SELFTEST_FAILURES + 1 ))
    fi
}

selftest() {
    printf '%s\n' "$WATTPULSE_PROGNAME selftest, v${WATTPULSE_VERSION}"
    init_event_kinds

    assert_eq "uv_from_volts 12.60" "$(uv_from_volts 12.60)" "12600000"
    assert_eq "uv_from_volts 5" "$(uv_from_volts 5)" "5000000"
    assert_eq "uv_from_volts rejects junk" "$(uv_from_volts abc; echo rc=$?)" "rc=1"
    assert_eq "vformat 12600000" "$(vformat 12600000)" "12.60V"
    assert_eq "vformat 0 is n/a" "$(vformat 0)" "n/a"
    assert_eq "to_bp 12.34" "$(to_bp 12.34)" "12.34"
    assert_eq "to_bp 7" "$(to_bp 7)" "7.00"
    assert_eq "pct_bp 80" "$(pct_bp 80)" "8000"
    assert_eq "pct_bp 79.5" "$(pct_bp 79.5)" "7950"
    assert_eq "ratio_pct 0.90" "$(ratio_pct 0.90)" "90"
    assert_eq "ratio_pct 0.955" "$(ratio_pct 0.955)" "95"
    assert_eq "bp_str 1234" "$(bp_str 1234)" "12.34"
    assert_eq "bp_str 8" "$(bp_str 8)" "0.08"
    assert_eq "tenths_str 38" "$(tenths_str 38)" "3.8"
    assert_eq "tenths_str 5" "$(tenths_str 5)" "0.5"
    assert_eq "tenths_str 126" "$(tenths_str 126)" "12.6"
    assert_eq "tenths_str negative" "$(tenths_str -12)" "-1.2"
    assert_eq "wall draw at 88 pct" "$(cost_wall_mw 8000 8800)" "9090"
    assert_eq "wall draw without an efficiency" "$(cost_wall_mw 8000 0)" "8000"
    assert_eq "65W for 8h a year" "$(cost_kwh_year 65000 800 365)" "189.80"
    assert_eq "and its cost at 0.30" "$(cost_money_year 65000 800 365 300)" "56.94"
    assert_eq "8W around the clock" "$(cost_kwh_year 8000 2400 365)" "70.08"
    assert_eq "and its cost at 0.30" "$(cost_money_year 8000 2400 365 300)" "21.02"
    assert_eq "sag_bp 12.6 to 11.5" "$(bp_str "$(sag_bp 12600000 11500000)")" "8.73"
    assert_eq "sag_bp guards zero" "$(bp_str "$(sag_bp 0 0)")" "0.00"
    assert_eq "drop_bp clamps negatives" "$(bp_str "$(drop_bp -5 100)")" "0.00"
    assert_eq "bp_gt 8.73 > 5" "$(bp_gt 8.73 5.0 && echo yes)" "yes"
    assert_eq "bp_gt 8.73 > 15" "$(bp_gt 8.73 15.0 && echo yes || echo no)" "no"
    assert_eq "bp_lt equal is not less" "$(bp_lt 5.0 5.0 && echo yes || echo no)" "no"
    assert_eq "json_escape quotes" "$(json_escape 'a"b\c')" 'a\"b\\c'
    assert_eq "classify under-voltage" "$(classify_event 'kernel: under-voltage detected')" "undervoltage"
    assert_eq "classify disconnect" "$(classify_event 'ACPI: ac_adapter 0-0: disconnected')" "connection"
    assert_eq "classify throttle" "$(classify_event 'cpu: throttling for 30ms')" "throttling"

    NOMINAL_V_UV=12600000
    VOLT_FLOOR_UV=0
    assert_eq "floor from ratio 0.90" "$(floor_volt)" "11340000"
    WATTPULSE_FLOOR_RATIO=0.85
    assert_eq "floor from ratio 0.85" "$(floor_volt)" "10710000"
    WATTPULSE_FLOOR_RATIO=0.90
    VOLT_FLOOR_UV=4630000
    assert_eq "driver floor wins" "$(floor_volt)" "4630000"
    VOLT_FLOOR_UV=0

    local saved_idle=$IDLE_MAX_V_UV saved_load=$LOAD_MIN_V_UV saved_min=$MIN_V_UV saved_max=$MAX_V_UV
    local saved_samples=$SAMPLE_COUNT saved_conn=${EVENT_KINDS[connection]} saved_health=$PS_HEALTH_PCT
    local saved_load_samples=$SAMPLE_COUNT_LOAD saved_idle_min=$IDLE_MIN_V_UV

    IDLE_MAX_V_UV=12600000; LOAD_MIN_V_UV=10710000; MIN_V_UV=10710000; MAX_V_UV=12600000
    SAMPLE_COUNT=5; SAMPLE_COUNT_LOAD=5; EVENT_KINDS[connection]=0; PS_HEALTH_PCT=""
    assert_eq "loaded sag 15%" "$(sag_loaded_pct)" "15.00"
    compute_verdict
    assert_eq "verdict brownout on 15 pct sag" "$VERDICT" "BROWNOUT"
    assert_eq "verdict exit code" "$VERDICT_EXIT" "$EXIT_FAULT"

    # The same drop with no sample taken under load is not a loaded sag and must
    # not be judged as one: on a discharging pack the overall drop is charge, not
    # sag, and the under-load threshold does not apply to it.
    SAMPLE_COUNT_LOAD=0
    assert_eq "no load sample means no loaded sag" "$(sag_loaded_pct)" ""
    compute_verdict
    assert_eq "an unmeasured sag is not a sag verdict" "$VERDICT" "HEALTHY"
    assert_eq "and carries no sag cause" "$VERDICT_CAUSE" ""
    SAMPLE_COUNT_LOAD=5

    LOAD_MIN_V_UV=12500000
    compute_verdict
    assert_eq "verdict healthy on flat rail" "$VERDICT" "HEALTHY"
    assert_eq "verdict exit code healthy" "$VERDICT_EXIT" "$EXIT_OK"

    EVENT_KINDS[connection]=3
    compute_verdict
    assert_eq "verdict intermittent on connect events" "$VERDICT" "INTERMITTENT"
    assert_eq "verdict exit code intermittent" "$VERDICT_EXIT" "$EXIT_INTERMITTENT"
    EVENT_KINDS[connection]=0

    PS_HEALTH_PCT=6500
    compute_verdict
    assert_eq "verdict brownout on 65 pct capacity" "$VERDICT" "BROWNOUT"

    PS_HEALTH_PCT=8000
    compute_verdict
    assert_eq "capacity exactly at the threshold is healthy" "$VERDICT" "HEALTHY"

    saved_warn=$WATTPULSE_HEALTH_WARN_PCT
    WATTPULSE_HEALTH_WARN_PCT=50
    compute_verdict
    assert_eq "a lowered capacity threshold accepts 80 pct" "$VERDICT" "HEALTHY"
    WATTPULSE_HEALTH_WARN_PCT=$saved_warn
    PS_HEALTH_PCT=""

    FLOOR_BREACH=true
    compute_verdict
    assert_eq "verdict brownout on floor breach" "$VERDICT" "BROWNOUT"
    FLOOR_BREACH=false

    IDLE_MAX_V_UV=$saved_idle; LOAD_MIN_V_UV=$saved_load; MIN_V_UV=$saved_min; MAX_V_UV=$saved_max
    SAMPLE_COUNT=$saved_samples; EVENT_KINDS[connection]=$saved_conn; PS_HEALTH_PCT=$saved_health
    SAMPLE_COUNT_LOAD=$saved_load_samples; IDLE_MIN_V_UV=$saved_idle_min

    local json
    json=$(build_payload selftest 0)
    if have jq; then
        assert_eq "payload is valid JSON" "$(printf '%s' "$json" | jq -e . >/dev/null 2>&1 && echo yes || echo no)" "yes"
        assert_eq "payload carries verdict" "$(printf '%s' "$json" | jq -r .event)" "selftest"
        assert_eq "payload version" "$(printf '%s' "$json" | jq -r .version)" "$WATTPULSE_VERSION"
        assert_eq "payload schema" "$(printf '%s' "$json" | jq -r .schema)" "wattpulse/4"
    elif have python3; then
        assert_eq "payload is valid JSON" "$(printf '%s' "$json" | python3 -c 'import json,sys; json.load(sys.stdin); print("yes")' 2>/dev/null || echo no)" "yes"
    else
        printf '  skip  JSON validation (install jq or python3)\n'
    fi

    if (( SELFTEST_FAILURES > 0 )); then
        printf '\n  %s failure(s)\n' "$SELFTEST_FAILURES"
        return 1
    fi
    printf '\n  all checks passed\n'
    return 0
}
