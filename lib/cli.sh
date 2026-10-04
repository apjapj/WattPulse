#!/usr/bin/env bash
# WattPulse: Help, argument parsing, configuration, --doctor and --selftest.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.

# ---------------------------------------------------------------------------
# Help.
# ---------------------------------------------------------------------------
show_help() {
    banner
    printf '\n'
    cat << EOF
Universal Linux power diagnostics with sag analysis and dashboard sinks.

USAGE: ${0##*/} [OPTION]

BASIC:
  -h, --help             Show this help menu and hardware diagnostic tips.
  -v, --version          Show version.
  -c, --config FILE      Load settings from FILE (see docs/CONFIGURATION.md).
  -i, --interval SEC     Sampling interval in seconds (default ${WATTPULSE_INTERVAL}).

RUN CONTROL:
  -t, --timer SEC        Run for SEC seconds then print the summary and exit.
                         0 means run until interrupted.
  -s, --stress           Run a CPU load test during the session.
      --stress-secs SEC  Load test duration (default ${STRESS_SECS}).
      --once             Take a single reading, print JSON, then exit.
      --no-journal       Do not follow the system journal.
      --no-dim           Do not suspend OS idle dimming or blanking.

OUTPUT:
  -l, --log-file         Save a timestamped text log of the session.
  -o, --report FILE      Write a JSON report at the end ("-" for stdout).
      --jsonl FILE       Stream one JSON object per sample ("-" for stdout).
      --no-color         Disable ANSI colour.
      --quiet            Log lines only, no dashboard (for systemd or cron).

EXTERNAL MONITORING:
      --plugins "A B"    Enable sinks by name, for example: "influxdb ntfy".
      --plugin-dir DIR   Extra directory searched for sinks.
      --no-plugins       Disable all sinks, ignoring the config file.
      --list-plugins     List available sinks with their subscription lists.

DIAGNOSTICS:
      --doctor           Report hardware, tools, config and sink status.
      --selftest         Run internal arithmetic and parsing checks.

VOLTAGE "FLOOR" REFERENCE:
  Model                Typical Full | Critical Floor | Recommended
  ------------------------------------------------------------------------
  MBP 15" (2015)       ~12.0V - 12.6V |    ~10.8V     | 85W MagSafe 2
  MBP 13" (2015)       ~11.5V - 12.1V |    ~10.5V     | 60W MagSafe 2
  MBA 13" (2015)       ~8.0V  - 8.6V  |    ~7.2V      | 45W MagSafe 2
  Raspberry Pi 4 / 5   ~5.0V          |    ~4.63V     | 3.0A USB-C PD

  The floor is read from the driver when it publishes one (voltage_min on
  USB-C PD sources) and otherwise derived as WATTPULSE_FLOOR_RATIO of nominal.

DIAGNOSTIC LOGIC:
  1. VOLTAGE SAG: drop under load relative to the idle rail. Sag above
     WATTPULSE_SAG_WARN_PCT indicates a supply or battery that cannot hold its
     voltage under load (brownout).
  2. HANDSHAKE/CONNECTION: when sag stays below WATTPULSE_SAG_INFO_PCT but the
     kernel logs power state changes, the fault is physical: dirty or bent
     connector pins, a cracked cable, or a failing DC port.
  3. CAPACITY: full charge measured against the design capacity. Below
     WATTPULSE_HEALTH_WARN_PCT the cells, not the adapter, are the problem.

EXIT CODES:
  0 healthy   1 fault (brownout or capacity)   2 intermittent connection
  3 usage, configuration or no data
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing.
# ---------------------------------------------------------------------------
need_value() {
    [[ -n ${2:-} ]] || usage_error "$1 requires a value"
}

is_uint() { [[ $1 =~ ^[0-9]+$ ]]; }

parse_args() {
    while (( $# > 0 )); do
        case $1 in
            -h|--help) INFO_MODE=true; show_help; exit 0 ;;
            -v|--version) INFO_MODE=true; printf 'v%s\n' "$WATTPULSE_VERSION"; exit 0 ;;
            -c|--config) need_value "$1" "${2:-}"; CONFIG_FILE=$2; shift ;;
            -i|--interval) need_value "$1" "${2:-}"
                is_uint "$2" || usage_error "--interval needs a whole number of seconds"
                (( $2 >= 1 && $2 <= 3600 )) || usage_error "--interval must be between 1 and 3600"
                WATTPULSE_INTERVAL=$2; shift ;;
            -t|--timer) need_value "$1" "${2:-}"
                is_uint "$2" || usage_error "--timer needs a whole number of seconds (0 runs forever)"
                RUN_DURATION=$2; shift ;;
            -s|--stress) RUN_STRESS=true ;;
            --stress-secs) need_value "$1" "${2:-}"
                is_uint "$2" || usage_error "--stress-secs needs a whole number of seconds"
                (( $2 >= 1 )) || usage_error "--stress-secs must be at least 1"
                STRESS_SECS=$2; RUN_STRESS=true; shift ;;
            --once) RUN_ONCE=true ;;
            --no-journal) WATCH_JOURNAL=false ;;
            --no-dim) SUSPEND_IDLE_DIM=false ;;
            -l|--log-file) SAVE_LOG=true ;;
            -o|--report) need_value "$1" "${2:-}"; REPORT_FILE=$2; shift ;;
            --jsonl) need_value "$1" "${2:-}"; JSONL_TARGET=$2; shift ;;
            --no-color) USE_COLOR=false; NO_COLOR=1 ;;
            --quiet) SHOW_DASHBOARD=false ;;
            --plugins) need_value "$1" "${2:-}"
                # Accept both --plugins "a b" and --plugins a b.
                PLUGIN_LIST=$2; shift
                while (( $# > 1 )) && [[ ${2} != -* ]]; do
                    PLUGIN_LIST+=" $2"
                    shift
                done ;;
            --plugin-dir) need_value "$1" "${2:-}"; WATTPULSE_PLUGIN_DIR=$2; shift ;;
            --no-plugins) PLUGINS_DISABLED=true ;;
            --list-plugins) LIST_PLUGINS=true ;;
            --doctor) DOCTOR=true ;;
            --selftest) SELFTEST=true ;;
            --) shift; break ;;
            -*) usage_error "unknown option: $1" ;;
            *) usage_error "unexpected argument: $1" ;;
        esac
        shift
    done
}

# ---------------------------------------------------------------------------
# Configuration file. The file is shell, sourced in the current shell, so the
# documented keys are the same names as the environment variables.
#
# Precedence, lowest first: built in defaults, this file, the environment, the
# command line. Settings that already existed in the environment when the file
# was read are restored afterwards, so a file cannot silently lower the priority
# of an export in a systemd unit.
# ---------------------------------------------------------------------------
load_config() {
    local candidate
    if [[ -n $CONFIG_FILE ]]; then
        [[ -r $CONFIG_FILE ]] || die "config file not readable: $CONFIG_FILE"
        candidate=$CONFIG_FILE
    else
        for candidate in "${WATTPULSE_CONFIG:-}" "./wattpulse.conf" "$SELF_DIR/wattpulse.conf" "$HOME/.config/wattpulse/config"; do
            [[ -n $candidate ]] || continue
            if [[ -r $candidate ]]; then break; fi
            candidate=""
        done
    fi
    [[ -n $candidate ]] || return 0

    # shellcheck disable=SC1090
    . "$candidate" || die "config file failed to load: $candidate"

    # Anything the caller exported outranks the file.
    local name
    for name in "${!WATTPULSE_ENV[@]}"; do
        printf -v "$name" '%s' "${WATTPULSE_ENV[$name]}"
    done
    CONFIG_LOADED=$candidate
    return 0
}

validate_config() {
    is_uint "$WATTPULSE_INTERVAL" || die "WATTPULSE_INTERVAL must be a whole number"
    [[ $WATTPULSE_SAG_WARN_PCT =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "WATTPULSE_SAG_WARN_PCT must be a number"
    [[ $WATTPULSE_SAG_INFO_PCT =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "WATTPULSE_SAG_INFO_PCT must be a number"
    [[ $WATTPULSE_FLOOR_RATIO =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "WATTPULSE_FLOOR_RATIO must be a number"
    (( $(ratio_pct "$WATTPULSE_FLOOR_RATIO") > 0 && $(ratio_pct "$WATTPULSE_FLOOR_RATIO") <= 100 )) \
        || die "WATTPULSE_FLOOR_RATIO must be greater than 0 and at most 1"
    [[ $WATTPULSE_HEALTH_WARN_PCT =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "WATTPULSE_HEALTH_WARN_PCT must be a number"
    if [[ -n $WATTPULSE_NOMINAL_V ]] && ! [[ $WATTPULSE_NOMINAL_V =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        die "WATTPULSE_NOMINAL_V must be a number"
    fi
    if [[ -n $PLUGIN_LIST ]] && [[ $PLUGIN_LIST == *,* ]]; then
        PLUGIN_LIST=${PLUGIN_LIST//,/ }
    fi
    if [[ -n $JSONL_TARGET && $JSONL_TARGET != "-" && ! -e $JSONL_TARGET ]]; then
        :
    fi
    return 0
}

# ---------------------------------------------------------------------------
# --doctor
# ---------------------------------------------------------------------------
doctor() {
    local tool name script events status
    banner
    printf '\n%s\n' "$WATTPULSE_PROGNAME doctor, v${WATTPULSE_VERSION}"
    printf '  %-16s %s\n' "script:" "$SELF_DIR/wattpulse.sh"
    printf '  %-16s %s\n' "config:" "${CONFIG_LOADED:-none loaded}"
    printf '  %-16s %s\n' "shell:" "$BASH_VERSION"
    printf '  %-16s %s\n' "kernel:" "$(uname -sr)"
    printf '  %-16s %s\n' "os:" "$( . /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-unknown}")"
    printf '  %-16s %s\n' "terminal:" "$( [[ -t 1 ]] && echo interactive || echo "not a tty, log output" )"
    printf '  %-16s %s\n' "interval:" "${WATTPULSE_INTERVAL}s"

    printf '\n  power supplies in %s:\n' "$WATTPULSE_SYSFS_ROOT"
    if [[ -d $WATTPULSE_SYSFS_ROOT ]]; then
        local any=false
        while IFS= read -r name; do
            [[ -n $name ]] || continue
            any=true
            printf '    %-28s type=%-8s' "$name" "$( ps_get "$name" type && printf '%s' "$PS_VAL" || printf unknown )"
            local attrs=() attr
            for attr in voltage_now current_now capacity power_now online voltage_min voltage_max energy_full_design charge_full_design status; do
                ps_has "$name" "$attr" && attrs+=("$attr")
            done
            printf ' attrs=%s\n' "${attrs[*]:-none}"
        done < <(list_supplies)
        $any || printf '    (none)\n'
    else
        printf '    directory missing (set WATTPULSE_SYSFS_ROOT to override)\n'
    fi

    printf '\n  readers:\n'
    printf '    %-28s %s\n' "sysfs selected:" "${BAT_SUPPLY:-no}"
    printf '    %-28s %s\n' "upower selected:" "${UPOWER_BAT:-no}"
    printf '    %-28s %s\n' "mains detected:" "$( (( AC_PRESENT )) && echo yes || echo "no online flag" )"
    if (( ${NOMINAL_V_UV:-0} > 0 )); then
        printf '    %-28s %s (source %s)\n' "nominal voltage:" "$(vformat "$NOMINAL_V_UV")" "${NOMINAL_SOURCE:-derived}"
        printf '    %-28s %s (ratio %s)\n' "critical floor:" "$(vformat "$(floor_volt)")" "$WATTPULSE_FLOOR_RATIO"
    else
        printf '    %-28s unknown\n' "nominal voltage:"
    fi

    printf '\n  tools:\n'
    for tool in journalctl stress-ng curl jq mosquitto_pub timeout pkill tput gsettings xset python3; do
        if have "$tool"; then
            printf '    %-28s %s\n' "$tool" "$(command -v "$tool")"
        else
            printf '    %-28s %s\n' "$tool" "not installed"
        fi
    done
    printf '    %-28s %s\n' "bc" "not required by v${WATTPULSE_VERSION} (integer maths is used instead)"

    printf '\n  journal watch:\n'
    printf '    %-28s %s\n' "enabled:" "$WATCH_JOURNAL"
    printf '    %-28s %s\n' "filter:" "$WATTPULSE_JOURNAL_FILTER"
    printf '    %-28s %s\n' "event log:" "$WATTPULSE_EVENT_LOG"
    printf '    %-28s %s\n' "sink log:" "$WATTPULSE_PLUGIN_LOG"

    printf '\n  thresholds:\n'
    printf '    %-28s sag warn %s%%   info %s%%\n' "sag:" "$WATTPULSE_SAG_WARN_PCT" "$WATTPULSE_SAG_INFO_PCT"
    printf '    %-28s floor ratio %s   health warn %s%%\n' "capacity:" "$WATTPULSE_FLOOR_RATIO" "$WATTPULSE_HEALTH_WARN_PCT"

    printf '\n  sinks found in %s:\n' "$(plugin_dirs | tr '\n' ' ')"
    local found=false
    while IFS=$'\t' read -r name script; do
        [[ -n $name ]] || continue
        found=true
        events=$(timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --describe 2>/dev/null | head -n 1)
        status="configured"
        if ! timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --check >/dev/null 2>&1; then
            status="not configured (set its environment variables)"
        fi
        printf '    %-16s %s\n' "$name" "$script"
        printf '    %-16s events: %s\n' "" "${events:-unknown}"
        printf '    %-16s %s\n' "" "$status"
    done < <(available_plugins)
    $found || printf '    (none)\n'

    printf '\n  active for this run: %s\n' "${PLUGIN_LIST:-none}"
    return 0
}

list_plugins() {
    local name script events status
    printf '%s\n' "Available WattPulse sinks (activate with --plugins \"name ...\"):"
    local found=false
    while IFS=$'\t' read -r name script; do
        [[ -n $name ]] || continue
        found=true
        events=$(timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --describe 2>/dev/null | head -n 1)
        status="ready"
        timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --check >/dev/null 2>&1 || status="needs configuration"
        printf '  %-16s %-58s %s\n' "$name" "${events:-unknown}" "$status"
    done < <(available_plugins)
    $found || printf '  (no sinks found in %s)\n' "$(plugin_dirs | tr '\n' ' ')"
    return 0
}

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

    IDLE_MAX_V_UV=12600000; LOAD_MIN_V_UV=10710000; MIN_V_UV=10710000; MAX_V_UV=12600000
    SAMPLE_COUNT=5; EVENT_KINDS[connection]=0; PS_HEALTH_PCT=""
    assert_eq "loaded sag 15%" "$(sag_loaded_pct)" "15.00"
    compute_verdict
    assert_eq "verdict brownout on 15 pct sag" "$VERDICT" "BROWNOUT"
    assert_eq "verdict exit code" "$VERDICT_EXIT" "$EXIT_FAULT"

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
