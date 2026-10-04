#!/usr/bin/env bash
# WattPulse reader: motherboard rails through hwmon.
#
# Many desktop and server boards expose their own rails through hwmon as in0, in1
# and so on. On a machine with no battery this is the only voltage that can be
# watched, and it spots a dying PSU well before it browns the machine out: the
# 12 V rail drifts or dips while everything else looks fine.
#
# This is not a substitute for a multimeter. It is a trend line for free, from
# sensors the board already has.
#
# The convention, from the hwmon sysfs ABI:
#   inN_input    the reading, in millivolts
#   inN_label    what the rail is, when the driver says
#   inN_max      the warning threshold the driver publishes
#   inN_crit     the critical threshold, where present
# shellcheck disable=SC2034
# A reader fills the PS_* variables for the framework to read after it returns.
# That indirection is the contract, and shellcheck cannot see it.

HWMON_ROOT="${WATTPULSE_HWMON_ROOT:-/sys/class/hwmon}"

reader_hwmon_detect() {
    [[ -d $HWMON_ROOT ]] || return 1
    local d
    for d in "$HWMON_ROOT"/*; do
        [[ -d $d ]] || continue
        hwmon_has_rails "$d" && return 0
    done
    return 1
}

hwmon_has_rails() {
    local dir=$1 f
    for f in "$dir"/in[0-9]*_input; do
        [[ -r $f ]] && return 0
    done
    return 1
}

hwmon_read_file() { # hwmon_read_file <path> -> PS_VAL
    PS_VAL=""
    [[ -r $1 ]] || return 1
    read -r PS_VAL < "$1" || return 1
    [[ -n $PS_VAL ]]
}

reader_hwmon_read() {
    local dir chip label key
    local reading="" vmax="" vcrit="" base="" ceiling="" uv=""
    local found=0 rail=0 rail_max=0 rail_name=""

    for dir in "$HWMON_ROOT"/*; do
        [[ -d $dir ]] || continue
        hwmon_has_rails "$dir" || continue
        if hwmon_read_file "$dir/name"; then
            chip=$PS_VAL
        else
            chip=${dir##*/}
        fi

        for base in "$dir"/in[0-9]*_input; do
            [[ -r $base ]] || continue
            hwmon_read_file "$base" || continue
            [[ $PS_VAL =~ ^[0-9]+$ ]] || continue
            (( PS_VAL > 0 )) || continue
            # Captured now: the threshold lookups below reuse PS_VAL.
            reading=$PS_VAL
            base=${base%_input}

            label=""
            hwmon_read_file "${base}_label" && label=$PS_VAL
            vmax=""; vcrit=""
            hwmon_read_file "${base}_max" && vmax=$PS_VAL
            hwmon_read_file "${base}_crit" && vcrit=$PS_VAL
            [[ $vmax =~ ^[0-9]+$ ]] || vmax=""
            [[ $vcrit =~ ^[0-9]+$ ]] || vcrit=""

            # hwmon publishes millivolts, every other reader microvolts.
            uv=$(( reading * 1000 ))
            found=1

            key=${label:-${base##*/}}
            wp_ctx "rail_${key}_uv" "$uv"
            wp_ctx "rail_${key}_max_uv" "${vmax:+$(( vmax * 1000 ))}"
            wp_ctx "rail_${key}_crit_uv" "${vcrit:+$(( vcrit * 1000 ))}"

            # The primary rail is the one with the highest published ceiling: on a
            # PC that is the 12 V rail, on a Pi carrier or a NAS it is 5 V. Naming
            # it beats picking whichever in0 happened to be listed first.
            ceiling=${vmax:-0}
            (( ceiling < ${vcrit:-0} )) && ceiling=$vcrit
            if (( ceiling > rail_max )); then
                rail_max=$ceiling
                rail=$uv
                rail_name=$key
                PS_NOMINAL_V_UV=$(( ceiling * 1000 ))
                NOMINAL_SOURCE="hwmon:$chip/$key"
                [[ -n $vcrit ]] && PS_VOLT_FLOOR_UV=$(( vcrit * 1000 ))
                PS_SUPPLY_NAME="hwmon $chip $key"
            fi
        done
    done

    (( found )) || return 1
    PS_VOLT_UV=$rail
    (( rail > 0 )) || return 1
    wp_ctx rail_label "$rail_name"
    wp_ctx rail_nominal_uv "$(( rail_max * 1000 ))"
    wp_ctx rail_source "hwmon"
    return 0
}
