#!/usr/bin/env bash
# WattPulse: --doctor and --probe: what this machine exposes, for a person and for a fleet.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# --doctor
# ---------------------------------------------------------------------------
# doctor_json: the same report as --doctor, as JSON.
#
# This is the fleet view. Point it at a directory of results, or run it over SSH
# on each machine and paste the output together, and you can see across a fleet
# which machines only report upower, which have no nominal voltage, and which are
# the only ones reading hwmon.
doctor_json() {
    local json name reader events status
    KV=()
    kv schema '"wattpulse/4"'
    kv kind '"probe"'
    kvs ts "$(now_iso)"
    kvs host "$(hostname_s)"
    kvs version "$WATTPULSE_VERSION"
    kvs kernel "$(uname -sr)"
    kvs os "$( . /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-unknown}")"
    kvs config "${CONFIG_LOADED:-}"

    local -a avail=() active=()
    for name in "${WP_READERS[@]}"; do
        avail+=("$name")
        declare -F "reader_${name}_detect" >/dev/null || continue
        reader_"$name"_detect && active+=("$name")
    done
    kvs readers "$(printf '%s' "${avail[*]:-none}")"
    kvs readers_active "$(printf '%s' "${active[*]:-none}")"

    read_power >/dev/null 2>&1 && record_sample
    kvs supply "${PS_SUPPLY_NAME:-}"
    kvs reader "${PS_PRIMARY_READER:-}"
    kvs source_kind "$( [[ -n $BAT_SUPPLY ]] && printf sysfs || { [[ -n $UPOWER_BAT ]] && printf upower || printf none; } )"
    kv voltage_v "$(jdec "$PS_VOLT_UV" 1000000 3)"
    kv voltage_nominal_v "$(jdec "${NOMINAL_V_UV:-0}" 1000000 3)"
    kv voltage_floor_v "$(jdec "$(floor_volt)" 1000000 3)"
    kvs nominal_source "${NOMINAL_SOURCE:-unknown}"
    kv health_pct "$( [[ -n ${PS_HEALTH_PCT:-} ]] && bp_str "$PS_HEALTH_PCT" || printf null )"
    kv charge_pct "$( $HAVE_PCT && printf '%d' "$LAST_PERC" || printf null )"
    kvb on_mains "$( [[ ${PS_ONLINE:-0} == 1 ]] && echo true || echo false )"
    kv adapter_w "$(jint "${ADAPTER_RATED_W:-}")"
    kv sag_pct "$(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")"
    compute_verdict
    kvs verdict "$VERDICT"
    kvs verdict_cause "${VERDICT_CAUSE:-none}"

    # A firmware or UPS signal is the headline on hardware that publishes no rail.
    local ctx key
    if (( ${#PS_CTX_OUT[@]} > 0 )); then
        while IFS= read -r key; do
            [[ -n $key ]] && kvc "$key" "${PS_CTX_OUT[$key]}"
        done < <(printf '%s\n' "${!PS_CTX_OUT[@]}" | sort)
    fi

    local -a sinks=()
    while IFS=$'\t' read -r name script; do
        [[ -n $name ]] || continue
        status=ready
        timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --check >/dev/null 2>&1 || status=unconfigured
        sinks+=("$name=$status")
    done < <(available_plugins)
    kvs sinks "$(printf '%s' "${sinks[*]:-none}")"

    local -a tools=()
    for tool in journalctl stress-ng curl jq mosquitto_pub upsc apcaccess vcgencmd node_exporter; do
        have "$tool" && tools+=("$tool")
    done
    kvs tools "$(printf '%s' "${tools[*]:-none}")"

    local IFS=,
    printf '{%s}\n' "${KV[*]}"
}

doctor() {
    if $DOCTOR_JSON; then
        doctor_json
        return 0
    fi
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

    printf '\n  readers (directory %s):\n' "$WATTPULSE_READER_DIR"
    # Read once before reporting, so the selected supply, the mains flag and the
    # nominal rail describe this machine rather than whatever the last reader
    # left behind. The old order printed "sysfs selected: no" on hardware the
    # report then read successfully a few lines later.
    read_power >/dev/null 2>&1 && record_sample
    printf '    %-28s %s\n' "available:" "${WP_READERS[*]:-none}"
    printf '    %-28s %s\n' "active:" "${ACTIVE_READERS[*]:-none detected this hardware}"
    local r detected
    for r in "${WP_READERS[@]}"; do
        declare -F "reader_${r}_detect" >/dev/null || continue
        detected=no
        reader_"$r"_detect && detected=yes
        printf '    %-12s %s\n' "$r" "$detected"
    done
    printf '    %-28s %s\n' "sysfs selected:" "${BAT_SUPPLY:-no}"
    printf '    %-28s %s\n' "upower selected:" "${UPOWER_BAT:-no}"
    printf '    %-28s %s\n' "mains detected:" "$( (( AC_PRESENT )) && echo yes || echo "no online flag" )"
    printf '    %-28s %s\n' "reader order:" "${WATTPULSE_READER_ORDER:-directory order}"
    if (( ${NOMINAL_V_UV:-0} > 0 )); then
        printf '    %-28s %s (source %s)\n' "nominal voltage:" "$(vformat "$NOMINAL_V_UV")" "${NOMINAL_SOURCE:-derived}"
        printf '    %-28s %s (ratio %s)\n' "critical floor:" "$(vformat "$(floor_volt)")" "$WATTPULSE_FLOOR_RATIO"
    else
        printf '    %-28s unknown\n' "nominal voltage:"
    fi
    printf '    %-28s %s sample(s) to change state\n' "floor hysteresis:" "$WATTPULSE_FLOOR_HYSTERESIS"
    printf '    %-28s %s\n' "alert cooldown:" "${WATTPULSE_ALERT_COOLDOWN}s"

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

    # One sample, so "what did it actually read" is answered rather than left to
    # inference. A failure here is not a doctor failure: the report is the point.
    # The read itself happened above, before the selection lines were printed.
    if (( SAMPLE_COUNT > 0 )); then
        printf '\n  last reading:\n'
        printf '    %-28s %s\n' "supply:" "${PS_SUPPLY_NAME:-unknown}"
        printf '    %-28s %s\n' "voltage:" "$(vformat "$PS_VOLT_UV") (floor $(vformat "$PS_VOLT_FLOOR_UV"))"
        printf '    %-28s %s\n' "state:" "${PS_STATE:-unknown} mains=${PS_ONLINE:-unknown}"
        if [[ -n $ADAPTER_RATED_W ]]; then
            printf '    %-28s rated %s W, %s\n' "adapter:" "$ADAPTER_RATED_W" "$ADAPTER_ADEQUATE"
        else
            printf '    %-28s not published by the driver\n' "adapter:"
        fi
        if (( ${#PS_CTX_OUT[@]} > 0 )); then
            local ckey
            printf '    %-28s\n' "reader context:"
            for ckey in $(printf '%s\n' "${!PS_CTX_OUT[@]}" | sort); do
                printf '      %-26s %s\n' "$ckey" "${PS_CTX_OUT[$ckey]}"
            done
        fi
    fi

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
