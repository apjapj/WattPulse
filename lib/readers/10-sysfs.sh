#!/usr/bin/env bash
# WattPulse reader: the power supply class in sysfs.
#
# This is the primary reader on almost every Linux machine. It costs one read()
# per attribute, has no D-Bus round trip, and needs no helper daemon. Any
# attribute missing from a file is looked up in the supply's uevent, which is how
# drivers that expose nothing else still publish their values.

# shellcheck disable=SC2034
# These functions fill PS_* variables that the framework reads after they return,
# which is the whole point of the reader contract and invisible to shellcheck.
# AC_PRESENT is consumed by --doctor.

# USB-C PD renegotiation tracking state. The epsilon keeps ordinary settling of
# the rail from counting as a negotiation: 20 mV is below what a renegotiation
# steps by and above the noise a settled rail shows.
PD_SUPPLY=""
PD_LAST_VOLT_UV=""
PD_CHANGES=0
PD_VOLT_EPSILON_UV=20000

ps_cache_uevents() {
    local dir name line key val
    for dir in "$WATTPULSE_SYSFS_ROOT"/*; do
        [[ -d $dir ]] || continue
        name=${dir##*/}
        [[ -r $dir/uevent ]] || continue
        while IFS= read -r line; do
            [[ $line == *=* ]] || continue
            key=${line%%=*}
            val=${line#*=}
            [[ -n ${PS_UEVENT["$name|$key"]+set} ]] || PS_UEVENT["$name|$key"]=$val
        done < "$dir/uevent"
    done
}

ps_get() { # supply attribute -> PS_VAL (raw driver units)
    local file="$WATTPULSE_SYSFS_ROOT/$1/$2"
    PS_VAL=""
    if [[ -r $file ]]; then
        read -r PS_VAL < "$file" || PS_VAL=""
        [[ -n $PS_VAL ]] && return 0
    fi
    PS_VAL=${PS_UEVENT["$1|POWER_SUPPLY_${2^^}"]-}
    [[ -n $PS_VAL ]]
}

ps_has() {
    local file="$WATTPULSE_SYSFS_ROOT/$1/$2"
    if [[ -r $file ]] || [[ -n ${PS_UEVENT["$1|POWER_SUPPLY_$2"]+set} ]]; then
        return 0
    fi
    return 1
}

list_supplies() {
    local dir
    for dir in "$WATTPULSE_SYSFS_ROOT"/*; do
        [[ -d $dir ]] && printf '%s\n' "${dir##*/}"
    done
}

reader_sysfs_detect() {
    [[ -d $WATTPULSE_SYSFS_ROOT ]] || return 1
    local any=false dir
    for dir in "$WATTPULSE_SYSFS_ROOT"/*; do
        [[ -d $dir ]] && any=true
    done
    $any
}

reader_sysfs_read() {
    # Split into one function per concern. The order below is the order things
    # depend on each other, and it has not changed: a rail is chosen, its
    # attributes are read, the numbers derived from them are derived, and the
    # context is recorded last. It was one 178 line function because reading a
    # supply genuinely is one job, and reading it here means each part can be
    # tested on its own.
    local ac_present="" name
    ps_cache_uevents
    sysfs_select_rail || return 1
    sysfs_pd_source
    sysfs_read_kind
    sysfs_read_energy
    sysfs_read_power
    sysfs_read_renegotiation
    sysfs_read_mains
    return 0
}

# Choose which supply to measure: a battery if there is one, otherwise the first
# supply that publishes a voltage.
sysfs_select_rail() {
    local name type fallback="" primary_type=""
    # Pick the rail to measure: a battery if there is one, otherwise the first
    # supply that publishes a voltage. That second case is a mains-only machine,
    # such as a Pi on USB-C, a desktop or a laptop with the battery removed, which
    # v3 reported as having no power supply at all.
    while IFS= read -r name; do
        [[ -n $name ]] || continue
        if ps_get "$name" type; then
            type=$PS_VAL
        else
            type="unknown"
        fi
        SUPPLY_SUMMARY+="  $name: $type"$'\n'
        case "${type,,}" in
            battery)
                if [[ -z $primary_type ]]; then
                    BAT_SUPPLY=$name
                    primary_type="Battery"
                    SUPPLY_KIND="battery"
                fi
                ;;
            usb|mono|wall|usb_c|usb_pd|unknown|mains)
                # "Mains detected" means the supply says it is online now, not
                # merely that it publishes an online attribute.
                if ps_get "$name" online && [[ $PS_VAL == 1 ]]; then
                    ac_present=1
                fi
                ;;
        esac
        if [[ $type != Battery && -z $fallback ]] && ps_has "$name" voltage_now; then
            fallback=$name
        fi
    done < <(list_supplies)

    AC_PRESENT=$ac_present
    if [[ -z $BAT_SUPPLY ]]; then
        BAT_SUPPLY=$fallback
        [[ -n $fallback ]] && SUPPLY_KIND="mains"
    fi
    return 0
}

# A USB-C PD source alongside a battery: that is the dock or the charger, and it is
# the rail that renegotiates.
sysfs_pd_source() {
    local name
    # A USB-C PD source alongside a battery: that is the dock or the charger, and
    # it is the rail that renegotiates.
    if [[ -n $BAT_SUPPLY && -z $PD_SUPPLY ]]; then
        while IFS= read -r name; do
            [[ -n $name && $name != "$BAT_SUPPLY" ]] || continue
            ps_get "$name" type || continue
            case "${PS_VAL,,}" in
                usb*) PD_SUPPLY=$name; break ;;
            esac
        done < <(list_supplies)
    fi
    return 0
}

# The supply kind, then the plain attributes every report needs.
sysfs_read_kind() {
    [[ -n $BAT_SUPPLY ]] || return 1
    if [[ $SUPPLY_KIND == mains ]]; then
        ps_get "$BAT_SUPPLY" type && SUPPLY_KIND=${PS_VAL,,}
    fi

    PS_SUPPLY_NAME=$BAT_SUPPLY

    ps_get "$BAT_SUPPLY" voltage_now && [[ $PS_VAL =~ ^[0-9]+$ ]] && PS_VOLT_UV=$PS_VAL
    ps_get "$BAT_SUPPLY" capacity && [[ $PS_VAL =~ ^[0-9]+$ ]] && PS_PERC=$PS_VAL
    ps_get "$BAT_SUPPLY" status && PS_STATE=${PS_VAL//_/ }
    ps_get "$BAT_SUPPLY" current_now && [[ $PS_VAL =~ ^[0-9]+$ ]] && PS_CURRENT_UA=$PS_VAL
    ps_get "$BAT_SUPPLY" cycle_count && [[ $PS_VAL =~ ^[0-9]+$ ]] && PS_CYCLES=$PS_VAL
    ps_get "$BAT_SUPPLY" voltage_min && [[ $PS_VAL =~ ^[0-9]+$ ]] && PS_VOLT_FLOOR_UV=$PS_VAL
    return 0
}

# Power, charge state, capacity against design, and a firmware charge limit.
sysfs_read_energy() {
    # Some drivers publish power directly instead of voltage and current.
    if [[ -z $PS_CURRENT_UA || $PS_CURRENT_UA -eq 0 ]]; then
        # power_now is microwatts in sysfs, while PS_POWER_MW is milliwatts.
        # The derived V*I path below divides by 1e9 for the same reason.
        ps_get "$BAT_SUPPLY" power_now && [[ $PS_VAL =~ ^[0-9]+$ ]] && PS_POWER_MW=$(( PS_VAL / 1000 ))
    fi

    # Charge state, as an absolute amount rather than a percentage, which is what
    # time to full and a charge rate need. microWh on most drivers, microAh on a
    # Pi, so both spellings are tried and the unit is recorded either way.
    local now_u="" full_u="" design_u="" now_c="" full_c="" design_c=""
    ps_get "$BAT_SUPPLY" energy_now && now_u=$PS_VAL
    ps_get "$BAT_SUPPLY" energy_full && full_u=$PS_VAL
    ps_get "$BAT_SUPPLY" energy_full_design && design_u=$PS_VAL
    ps_get "$BAT_SUPPLY" charge_now && now_c=$PS_VAL
    ps_get "$BAT_SUPPLY" charge_full && full_c=$PS_VAL
    ps_get "$BAT_SUPPLY" charge_full_design && design_c=$PS_VAL
    if [[ $now_u =~ ^[0-9]+$ && $full_u =~ ^[0-9]+$ ]]; then
        PS_ENERGY_NOW_UWH=$now_u
        PS_ENERGY_FULL_UWH=$full_u
        PS_ENERGY_UNIT="uWh"
    elif [[ $now_c =~ ^[0-9]+$ && $full_c =~ ^[0-9]+$ ]]; then
        PS_ENERGY_NOW_UWH=$now_c
        PS_ENERGY_FULL_UWH=$full_c
        PS_ENERGY_UNIT="uAh"
    fi
    if [[ $design_u =~ ^[0-9]+$ ]] && (( design_u > 0 )); then
        PS_ENERGY_DESIGN_UWH=$design_u
    elif [[ $design_c =~ ^[0-9]+$ ]] && (( design_c > 0 )); then
        PS_ENERGY_DESIGN_UWH=$design_c
    fi

    # Capacity against design capacity: the single most useful number for a
    # suspect battery, and the one that stops a worn pack being blamed on the
    # adapter.
    local full="" design=""
    [[ $full_u =~ ^[0-9]+$ ]] && full=$full_u
    [[ $design_u =~ ^[0-9]+$ ]] && design=$design_u
    if [[ ! $full =~ ^[0-9]+$ || ! $design =~ ^[0-9]+$ || "$design" -le 0 ]]; then
        full=""; design=""
        [[ $full_c =~ ^[0-9]+$ ]] && full=$full_c
        [[ $design_c =~ ^[0-9]+$ ]] && design=$design_c
    fi
    if [[ $full =~ ^[0-9]+$ && $design =~ ^[0-9]+$ ]] && (( design > 0 )); then
        PS_HEALTH_PCT=$(( full * 10000 / design ))
        wp_ctx energy_design_uwh "$design"
        wp_ctx energy_full_uwh "$full"
    fi

    # A charge limit set by firmware is worth reporting: it changes what the
    # battery's own numbers mean, and a docked laptop is often limited on
    # purpose. Reported only, never written.
    if ps_get "$BAT_SUPPLY" charge_control_end_threshold; then
        wp_ctx charge_control_end_threshold "$PS_VAL"
    fi
    if ps_get "$BAT_SUPPLY" energy_full_design; then
        wp_ctx design_energy_uwh "$PS_VAL"
    fi

    if [[ $PS_VOLT_UV -gt 0 && $PS_CURRENT_UA -gt 0 ]]; then
        # microvolt times microamp is 1e-12 W, so milliwatts divide by 1e9.
        PS_POWER_MW=$(( PS_VOLT_UV * PS_CURRENT_UA / 1000000000 ))
    fi
    return 0
}

# Power derived from voltage and current, and the adapter rating.
sysfs_read_power() {
    # Power, from voltage and current. Some drivers publish power_now directly
    # instead, and that one is read in the attributes pass because it is only worth
    # reading when there is no current to multiply by.
    if [[ ${PS_VOLT_UV:-0} -gt 0 && ${PS_CURRENT_UA:-0} -gt 0 ]]; then
        # microvolt times microamp is 1e-12 W, so milliwatts divide by 1e9.
        PS_POWER_MW=$(( PS_VOLT_UV * PS_CURRENT_UA / 1000000000 ))
    fi

    # Adapter rating, where the driver publishes it. current_max is frequently
    # zero on a desktop brick, so this is only a hint and never a verdict on its
    # own. Declared with a value: under `set -u` a bare `local x` leaves the
    # variable unset rather than empty, so the first reference would abort.
    local vmax="" cmax=""
    ps_get "$BAT_SUPPLY" voltage_max && vmax=$PS_VAL
    ps_get "$BAT_SUPPLY" current_max && cmax=$PS_VAL
    if [[ $vmax =~ ^[0-9]+$ && $cmax =~ ^[0-9]+$ ]] && (( vmax > 0 && cmax > 0 )); then
        # microvolt * microamp is 1e-12 W, so watts divide by 1e12.
        wp_ctx adapter_w "$(( vmax * cmax / 1000000000000 ))"
        wp_ctx adapter_rating_source "sysfs:voltage_max*current_max"
    fi
    return 0
}

# USB-C renegotiation: a dock that renegotiates every few minutes is a real and
# confusing fault, because nothing drops out, the voltage simply keeps moving.
# There is no uevent for the transition itself, so it is detected by watching the
# negotiated rail, which is what the negotiation changes.
sysfs_read_renegotiation() {
    # USB-C PD renegotiation. A dock that renegotiates every few minutes is a
    # real and confusing fault: nothing drops out, the voltage simply keeps
    # moving. There is no uevent for the transition itself, so the transition is
    # detected by watching the negotiated rail, which is what the negotiation
    # changes.
    if [[ -n $PD_SUPPLY && $PD_SUPPLY != "$BAT_SUPPLY" ]]; then
        local pd_v=""
        ps_get "$PD_SUPPLY" voltage_now && pd_v=$PS_VAL
        if [[ $pd_v =~ ^[0-9]+$ ]] && (( pd_v > 0 )); then
            if [[ -n $PD_LAST_VOLT_UV ]] && (( (pd_v - PD_LAST_VOLT_UV) > PD_VOLT_EPSILON_UV || (PD_LAST_VOLT_UV - pd_v) > PD_VOLT_EPSILON_UV )); then
                PD_CHANGES=$(( PD_CHANGES + 1 ))
                wp_ctx pd_last_change_at "$(now_iso)"
            fi
            PD_LAST_VOLT_UV=$pd_v
            wp_ctx pd_voltage_v "$(jdec "$pd_v" 1000000 2)"
            wp_ctx pd_voltage_changes "$PD_CHANGES"
        fi
    fi
    return 0
}

# Mains presence, and the two facts the adapter verdict needs.
sysfs_read_mains() {
    local name
    # Mains presence: any non-battery supply reporting online.
    while IFS= read -r name; do
        [[ -n $name && $name != "$BAT_SUPPLY" ]] || continue
        if ps_get "$name" online; then
            PS_ONLINE=$PS_VAL
        elif [[ -n ${PS_UEVENT["$name|POWER_SUPPLY_ONLINE"]+set} ]]; then
            PS_ONLINE=${PS_UEVENT["$name|POWER_SUPPLY_ONLINE"]}
        fi
        [[ -n $PS_ONLINE ]] && break
    done < <(list_supplies)

    # A battery that is discharging while mains is present, under load, is the
    # clearest sign of an undersized adapter. The verdict needs both halves, so
    # record the facts and let the rule decide.
    if [[ -n $PS_STATE && -n $PS_ONLINE ]]; then
        wp_ctx discharging_on_ac "$( [[ ${PS_STATE,,} == discharging && $PS_ONLINE == 1 ]] && echo 1 || echo 0 )"
    fi

    reader_sysfs_nominal || PS_NOMINAL_V_UV=0
    return 0
    return 0
}

# Nominal rail, and where it came from. Reported so a wrong choice is visible.
# Sets PS_NOMINAL_V_UV and NOMINAL_SOURCE rather than printing, because the
# source string has to survive: `PS_NOMINAL_V_UV=$(reader_sysfs_nominal)` would run
# the body in a subshell and lose every assignment made inside it.
reader_sysfs_nominal() {
    local v name
    NOMINAL_SOURCE=""
    PS_NOMINAL_V_UV=0
    if [[ -n $WATTPULSE_NOMINAL_V ]]; then
        PS_NOMINAL_V_UV=$(uv_from_volts "$WATTPULSE_NOMINAL_V") || { PS_NOMINAL_V_UV=0; return 1; }
        NOMINAL_SOURCE="config"
        return 0
    fi
    for v in voltage_max_design voltage_max voltage_min_design; do
        if ps_get "$BAT_SUPPLY" "$v" && [[ $PS_VAL =~ ^[0-9]+$ ]] && (( PS_VAL > 0 )); then
            PS_NOMINAL_V_UV=$PS_VAL
            NOMINAL_SOURCE="sysfs:$v"
            return 0
        fi
    done
    # A mains-only source publishes its own ceiling, which is the real rail.
    while IFS= read -r name; do
        [[ -n $name && $name != "$BAT_SUPPLY" ]] || continue
        for v in voltage_max voltage_now; do
            if ps_get "$name" "$v" && [[ $PS_VAL =~ ^[0-9]+$ ]] && (( PS_VAL > 1000000 )); then
                PS_NOMINAL_V_UV=$PS_VAL
                NOMINAL_SOURCE="sysfs:$name/$v"
                return 0
            fi
        done
    done < <(list_supplies)
    return 1
}