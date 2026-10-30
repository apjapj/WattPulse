#!/usr/bin/env bash
# WattPulse: --cost: what it costs to run a device, from a label or a reading.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# cost: watts * hours * days * price, with an optional adapter efficiency so the
# figure can be the wall draw rather than the device-side draw.
#
# The whole mode is arithmetic and a little formatting. It reads the rail only
# when --watts was not given, so it works on a machine with no readable power at
# all, which is the case when the number came off a sticker in a shop.
# ---------------------------------------------------------------------------
cost_mode() {
    local mw source price_milli hours_c days eff_bp=0
    local wall_mw mwh_year kwh_year kwh_month kwh_day
    local money_milli_year money_year money_month money_day
    local cur="" price

    if [[ -n $COST_WATTS ]]; then
        split_decimal "$COST_WATTS"
        mw=$(( D_WHOLE * 1000 + D_FRAC / 1000 ))
        source="from --watts (a label rating is a maximum, not a draw)"
    else
        read_power >/dev/null 2>&1 && record_sample
        if [[ ${PS_POWER_MW:-} =~ ^[0-9]+$ ]] && (( PS_POWER_MW > 0 )); then
            mw=$PS_POWER_MW
            source="measured now (one reading, not an average)"
        else
            die "no --watts given and this machine publishes no power reading"
        fi
    fi

    # Hours per day in hundredths, the unit cost_mwh_year expects.
    hours_c=$(pct_bp "$COST_HOURS")
    days=$COST_YEAR_DAYS

    if [[ -n $COST_PRICE ]]; then
        split_decimal "$COST_PRICE"
        price_milli=$(( D_WHOLE * 1000 + D_FRAC / 1000 ))
    else
        price_milli=${WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH:-0}
    fi
    (( price_milli > 0 )) \
        || die "no electricity price: use --price P or set WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH"

    wall_mw=$mw
    if [[ -n $COST_EFFICIENCY ]]; then
        eff_bp=$(pct_bp "$COST_EFFICIENCY")
        wall_mw=$(cost_wall_mw "$mw" "$eff_bp")
    fi

    mwh_year=$(cost_mwh_year "$wall_mw" "$hours_c" "$days")
    kwh_year=$(cost_kwh_year "$wall_mw" "$hours_c" "$days")
    kwh_month=$(jdec $(( mwh_year / 12 )) 1000000 2)
    kwh_day=$(jdec $(( mwh_year / days )) 1000000 2)

    money_milli_year=$(cost_money_milli_year "$wall_mw" "$hours_c" "$days" "$price_milli")
    money_year=$(jdec "$money_milli_year" 1000 2)
    money_month=$(jdec $(( money_milli_year / 12 )) 1000 2)
    money_day=$(jdec $(( money_milli_year / days )) 1000 2)

    price=$(jdec "$price_milli" 1000 3)
    [[ -n ${WATTPULSE_CURRENCY:-} ]] && cur=" $WATTPULSE_CURRENCY"

    if $COST_JSON; then
        printf '{"draw_w":%s,"wall_w":%s,"efficiency_pct":%s,"hours_per_day":%s,' \
            "$(jdec "$mw" 1000 2)" "$(jdec "$wall_mw" 1000 2)" \
            "$( [[ $eff_bp -gt 0 ]] && jdec "$eff_bp" 100 2 || printf 'null' )" \
            "$(jdec "$hours_c" 100 2)"
        printf '"days_per_year":%s,"price_per_kwh":%s,"currency":"%s",' \
            "$days" "$price" "$(json_escape "$WATTPULSE_CURRENCY")"
        printf '"kwh_day":%s,"kwh_month":%s,"kwh_year":%s,' "$kwh_day" "$kwh_month" "$kwh_year"
        printf '"cost_day":%s,"cost_month":%s,"cost_year":%s,"source":"%s"}\n' \
            "$money_day" "$money_month" "$money_year" "$(json_escape "$source")"
        return 0
    fi

    printf 'WattPulse running cost\n\n'
    printf '  draw          %s W   %s\n' "$(jdec "$mw" 1000 1)" "$source"
    printf '  schedule      %s h/day, %s days/year\n' "$COST_HOURS" "$days"
    if (( eff_bp > 0 )); then
        printf '  efficiency    %s%%   wall draw %s W\n' \
            "$(jdec "$eff_bp" 100 1)" "$(jdec "$wall_mw" 1000 1)"
        printf '  note          energy and cost use the wall draw\n'
    else
        printf '  note          device-side figures; add --efficiency to include adapter losses\n'
    fi
    printf '  price         %s%s per kWh\n' "$price" "$cur"
    printf '  energy        %s kWh/year   %s kWh/month   %s kWh/day\n' \
        "$kwh_year" "$kwh_month" "$kwh_day"
    printf '  cost          %s%s per year   %s%s per month   %s%s per day\n' \
        "$money_year" "$cur" "$money_month" "$cur" "$money_day" "$cur"
    return 0
}
