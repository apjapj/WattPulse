#!/usr/bin/env bash
# WattPulse reader: upower.
#
# The fallback for drivers that expose nothing useful in sysfs, most notably the
# Apple SMC backend used on T2 Macs running Linux. It costs one D-Bus round trip
# per sample, which is why it runs after sysfs rather than instead of it.
#
# Parsing is anchored. Matching bare substrings is what made the v3 reader report
# "state-history" as the power state.
# shellcheck disable=SC2034
# A reader fills the PS_* variables for the framework to read after it returns.
# That indirection is the contract, and shellcheck cannot see it.

UPOWER_BAT=""

reader_upower_detect() {
    have upower || return 1
    [[ -n $UPOWER_BAT ]] && return 1
    UPOWER_BAT=$(upower -e 2>/dev/null | grep -m1 -i battery) || return 1
    [[ -n $UPOWER_BAT ]]
}

reader_upower_read() {
    local data line
    data=$(upower -i "$UPOWER_BAT" 2>/dev/null) || return 1

    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*state:[[:space:]]*//p' | head -n 1)
    PS_STATE=${line,,}
    PS_SUPPLY_NAME=$UPOWER_BAT

    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*voltage:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -n 1)
    [[ -n $line ]] && PS_VOLT_UV=$(uv_from_volts "$line")

    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*percentage:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -n 1)
    [[ -n $line ]] && PS_PERC=${line%%.*}

    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*energy-rate:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -n 1)
    [[ -n $line ]] && PS_POWER_MW=$(jnum_mw "$line")

    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*voltage-design:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -n 1)
    if [[ -n $line ]]; then
        PS_NOMINAL_V_UV=$(uv_from_volts "$line")
        NOMINAL_SOURCE="upower:voltage-design"
    fi

    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*energy-full:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -n 1)
    local full=${line%%.*}
    line=$(printf '%s\n' "$data" | sed -n 's/^[[:space:]]*energy-full-design:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -n 1)
    local design=${line%%.*}
    if [[ $full =~ ^[0-9]+$ && $design =~ ^[0-9]+$ ]] && (( design > 0 )); then
        PS_HEALTH_PCT=$(( full * 10000 / design ))
    fi

    [[ $PS_VOLT_UV -gt 0 ]]
}