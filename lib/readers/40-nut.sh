#!/usr/bin/env bash
# WattPulse reader: UPS via NUT (upsc) or apcupsd (apcaccess).
#
# A flapping mains line is the home lab version of a failing adapter: the load
# transfers to the batteries for a moment, the machine browns out, and the kernel
# logs nothing useful because nothing was unplugged. A UPS is the only place that
# knows the input voltage and the runtime, so this reader reads it and reports
# "on battery" as context the verdict can use.
#
# upsc output is "key: value" pairs, so it parses without a dependency.
#
# shellcheck disable=SC2034
# A reader fills the PS_* variables for the framework to read after it returns.
# That indirection is the contract, and shellcheck cannot see it.

UPSC_BIN="${UPSC_BIN:-upsc}"

reader_nut_detect() {
    have "$UPSC_BIN" && return 0
    have apcaccess && return 0
    return 1
}

# The first UPS NUT knows about, or $WATTPULSE_UPS when set. Naming a specific
# UPS matters on a host with several, for example a NAS with a runtime for the
# disks and one for the whole rack.
# shellcheck disable=SC2034
# A reader fills the PS_* variables for the framework to read after it returns.
# That indirection is the contract, and shellcheck cannot see it.
nut_ups_name() {
    if [[ -n ${WATTPULSE_UPS:-} ]]; then
        printf '%s' "$WATTPULSE_UPS"
        return 0
    fi
    have "$UPSC_BIN" || return 1
    "$UPSC_BIN" -l 2>/dev/null | head -n 1
}

nut_value() { # nut_value <data> <key>
    printf '%s\n' "$1" | sed -n "s/^$2: *//p" | head -n 1
}

reader_nut_read() {
    local ups data line
    ups=$(nut_ups_name) || return 1
    [[ -n $ups ]] || return 1

    data=$("$UPSC_BIN" "$ups" 2>/dev/null)
    if [[ -n $data ]]; then
        line=$(nut_value "$data" "input.voltage")
        if [[ $line =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            PS_VOLT_UV=$(uv_from_volts "$line")
        fi
        # upsc reports input voltage in volts on a 120 V unit and in an integer
        # number of volts on some builds, so a value under 10 with a 230 V unit
        # is really 230.
        line=$(nut_value "$data" "ups.type")
        if [[ -n $line ]]; then
            wp_ctx ups_type "$line"
        fi
        line=$(nut_value "$data" "battery.runtime")
        [[ $line =~ ^[0-9]+$ ]] && wp_ctx ups_runtime_s "$line"
        line=$(nut_value "$data" "ups.load")
        [[ $line =~ ^[0-9]+$ ]] && wp_ctx ups_load_pct "$line"
        line=$(nut_value "$data" "ups.efficiency")
        [[ $line =~ ^[0-9]+$ ]] && wp_ctx ups_efficiency_pct "$line"
        line=$(nut_value "$data" "input.transfer.reason")
        wp_ctx ups_transfer_reason "$line"
        line=$(nut_value "$data" "battery.voltage")
        if [[ $line =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            wp_ctx ups_battery_v "$(jdec "$(uv_from_volts "$line")" 1000000 1)"
        fi
        wp_ctx ups_name "$ups"
        wp_ctx ups_source "nut:$ups"

        # On battery is the fact that matters: the mains is not what it claims.
        # NUT reports status as a space separated flag list (OB DISCHRG, OL CHRG,
        # ...), so the OB flag is matched as a word. A substring test read any
        # driver specific text containing "ol" as on line, which is the same
        # mistake the apcaccess path below already avoids.
        line=$(nut_value "$data" "ups.status")
        local -a words=()
        read -r -a words <<< "${line,,}"
        local w on_battery=0
        for w in "${words[@]}"; do
            [[ $w == ob ]] && on_battery=1
        done
        if (( on_battery )); then
            wp_ctx ups_on_battery 1
            PS_ONLINE=0
        else
            wp_ctx ups_on_battery 0
        fi
        wp_ctx ups_status "$line"
        [[ $PS_VOLT_UV -gt 0 ]] && return 0
        return 0
    fi

    have apcaccess || return 1
    data=$(apcaccess status 2>/dev/null) || return 1
    line=$(nut_value "$data" "LINEV")
    if [[ $line =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        PS_VOLT_UV=$(uv_from_volts "$line")
    fi
    line=$(nut_value "$data" "LOADPCT")
    [[ $line =~ ^[0-9]+$ ]] && wp_ctx ups_load_pct "$line"
    line=$(nut_value "$data" "TIMELEFT")
    [[ $line =~ ^[0-9]+$ ]] && wp_ctx ups_runtime_s "$line"
    line=$(nut_value "$data" "BATTV")
    [[ $line =~ ^[0-9]+(\.[0-9]+)?$ ]] && wp_ctx ups_battery_v "$line"
    line=$(nut_value "$data" "STATUS")
    # OB is the NUT status for on battery, OL for on line. The word list is
    # matched exactly rather than by substring, because "OL" appears inside other
    # status text and would read as on line.
    local -a words=()
    read -r -a words <<< "$line"
    local w on_battery=0
    for w in "${words[@]}"; do
        [[ $w == OB ]] && on_battery=1
    done
    if (( on_battery )); then
        wp_ctx ups_on_battery 1
        PS_ONLINE=0
    else
        wp_ctx ups_on_battery 0
    fi
    wp_ctx ups_status "$line"
    wp_ctx ups_source "apcaccess"
    [[ $PS_VOLT_UV -gt 0 ]]
}