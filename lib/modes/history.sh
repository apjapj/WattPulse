#!/usr/bin/env bash
# WattPulse: History mode: one row a day, the trend report, and the labelled comparison.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# History.
#
# One row per day per machine. The point is not a pretty graph, it is answering
# "is this adapter worse than it was last month": capacitors fail slowly, a rail
# drifts a few percent over months, and by the time it browns out the damage is
# long done. A single reading cannot show a trend; a row a day can.
#
# Written only when --history is asked for, never as a side effect of monitoring,
# because writing into a user's home directory unasked is not a diagnostic's job.
# ---------------------------------------------------------------------------
# tag and samples_load are appended rather than inserted, so a file written before
# either existed still parses: the reader counts the header columns rather than
# assuming a position.
#
# samples_load exists because this column falls back to the overall sag when a
# session took no load sample (see history_append). The live payload publishes
# null in the same case, but the file keeps a number so a comparison still has
# something to read for rows written before that change, and the row records how
# many loaded samples it came from so a comparison never averages a fallback as
# if it were a measurement.
HISTORY_HEADER="date,host,supply,voltage_v,sag_loaded_pct,health_pct,cycles,power_w,adapter_w,verdict,verdict_cause,charge_pct,floor_breach,tag,samples_load"

# A tag goes into a CSV, so anything that could break the row is replaced. A comma
# here would shift every later field into the wrong column, which is the same
# failure mode this tool exists to catch in hardware.
#
# Everything outside a conservative allow list becomes one underscore, so the
# result is predictable: a tag typed on a phone keyboard comes out the same on a
# desktop, and no input can invent a column or a quote.
history_sanitise_tag() {
    local t=$1 out="" i ch
    for (( i = 0; i < ${#t}; i++ )); do
        ch=${t:i:1}
        case $ch in
            [A-Za-z0-9._+-]) out+=$ch ;;
            *) out+="_" ;;
        esac
    done
    printf '%s' "${out:0:32}"
}

history_append() {
    [[ -n $HISTORY_FILE ]] || return 0
    [[ $HISTORY_FILE == /dev/null ]] && return 0

    local dir=${HISTORY_FILE%/*}
    if [[ -n $dir && $dir != "$HISTORY_FILE" && ! -d $dir ]]; then
        mkdir -p "$dir" 2>/dev/null || { warn "cannot create $dir, history disabled"; HISTORY_FILE=""; return 1; }
    fi

    # One row per day per tag. A machine that runs hourly for a month should not
    # produce 720 rows that all say the same thing, and the tag is part of the key
    # precisely so that a dock and undock comparison can be made on the same day.
    local today host tag
    today=$(date +%F)
    host=$(hostname_s)
    tag=$(history_sanitise_tag "$HISTORY_TAG")
    if [[ -r $HISTORY_FILE ]]; then
        if [[ $(cut -d, -f1,2,14 < "$HISTORY_FILE" | grep -c "^$today,$host,$tag\$") -gt 0 ]]; then
            return 0
        fi
    else
        printf '%s\n' "$HISTORY_HEADER" > "$HISTORY_FILE" 2>/dev/null \
            || { warn "cannot write $HISTORY_FILE, history disabled"; HISTORY_FILE=""; return 1; }
    fi

    # The CSV keeps a numeric value on purpose. It is the only column the
    # comparison feature can read an overall sag from, and samples_load says
    # which rows really measured one, so a no-load row is marked rather than
    # blank. The live payload does the opposite: it publishes null, because a
    # consumer there has no samples_load check in front of it.
    local sag_loaded_col
    sag_loaded_col=$(sag_loaded_pct)
    [[ -n $sag_loaded_col ]] || sag_loaded_col=$(sag_total_pct)

    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$today" "$host" "${PS_SUPPLY_NAME:-unknown}" \
        "$(jdec "$LAST_VOLT_UV" 1000000 3)" \
        "$sag_loaded_col" \
        "$( [[ -n ${PS_HEALTH_PCT:-} ]] && bp_str "$PS_HEALTH_PCT" || printf 'null')" \
        "$( [[ -n ${PS_CYCLES:-} ]] && printf '%s' "${PS_CYCLES}" || printf 'null')" \
        "$( [[ -n ${PS_POWER_MW:-} ]] && jdec "$PS_POWER_MW" 1000 3 || printf 'null')" \
        "$( [[ -n ${ADAPTER_RATED_W:-} ]] && printf '%s' "${ADAPTER_RATED_W}" || printf 'null')" \
        "$VERDICT" "${VERDICT_CAUSE:-none}" \
        "$( $HAVE_PCT && printf '%s' "$LAST_PERC" || printf 'null')" \
        "$FLOOR_BREACH" "$tag" "$SAMPLE_COUNT_LOAD" >> "$HISTORY_FILE" 2>/dev/null \
        || warn "cannot append to $HISTORY_FILE"
    return 0
}

# history_column_index <file> <column name> : its 1 based position, or 0 if absent.
# Columns are appended, never inserted, so the position of an old column is stable
# but the position of a new one is not. Looking the name up is what keeps a reader
# working across every version of the file.
history_column_index() {
    local header
    header=$(head -1 "$1" 2>/dev/null) || return 1
    local -a names=()
    local IFS=,
    read -r -a names <<< "$header"
    local i
    for i in "${!names[@]}"; do
        if [[ ${names[$i]} == "$2" ]]; then
            printf '%d' "$(( i + 1 ))"
            return 0
        fi
    done
    printf '0'
    return 0
}

# history_column <file> <column number, 1 based>
history_column() {
    [[ -r $1 ]] || return 1
    tail -n +2 "$1" | cut -d, -f"$2" 2>/dev/null
}

# sparkline <values...> : eight block characters, so a trend is readable in a
# terminal without any dependency. Rescales to the window, because the absolute
# numbers are in the table beside it.
sparkline() {
    local -a vals=("$@")
    (( ${#vals[@]} > 0 )) || { printf ''; return 0; }
    local blocks='▁▂▃▄▅▆▇█'
    # Scaled to thousandths, not truncated to whole numbers: a supply drifting
    # from 12.58V to 12.22V is invisible if every reading collapses to "12".
    local -a ints=()
    local v min max i out=''
    for v in "${vals[@]}"; do
        [[ $v =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || v=0
        split_decimal "$v"
        ints+=( $(( D_WHOLE * 1000 + D_FRAC / 1000 )) )
    done
    min=${ints[0]}
    max=${ints[0]}
    for v in "${ints[@]}"; do
        (( v < min )) && min=$v
        (( v > max )) && max=$v
    done
    for v in "${ints[@]}"; do
        i=0
        (( max > min )) && i=$(( (v - min) * 7 / (max - min) ))
        out+=${blocks:i:1}
    done
    printf '%s' "$out"
}

# ---------------------------------------------------------------------------
# report: what the history says, including drift against the first window.
#
# Drift is reported as a percentage change in median loaded voltage, because that
# is the number that moves first on a supply that is dying. A month of history is
# what makes it visible at all.
# ---------------------------------------------------------------------------
# median_tenths: median as an integer number of tenths, so callers that need to
# do arithmetic do not have to parse a decimal string.
median_tenths() {
    local -a sorted=()
    local v
    for v in "$@"; do
        [[ $v =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || continue
        split_decimal "$v"
        # Tenths of a unit: enough resolution for a rail and for a percentage.
        sorted+=( $(( D_WHOLE * 10 + D_FRAC / 100000 )) )
    done
    (( ${#sorted[@]} == 0 )) && return 1
    printf '%s\n' "${sorted[@]}" | sort -n \
        | awk '{a[NR]=$1} END {print (NR%2) ? a[(NR+1)/2] : int((a[NR/2]+a[NR/2+1])/2)}'
}

median_of() {
    local m
    m=$(median_tenths "$@") || return 1
    [[ $m =~ ^[0-9]+$ ]] || return 1
    printf '%d.%d' "$(( m / 10 ))" "$(( m % 10 ))"
}

# spread_tenths <values...> : "min max" in tenths, or fail when there is no number.
#
# A median on its own is not a comparison. Two groups can have medians a few points
# apart while each group moves further than that on its own from day to day, in
# which case the gap is weather rather than a dock. The spread inside a group is the
# honest scale to measure a gap between groups against, and it costs one sort.
spread_tenths() {
    local -a sorted=()
    local v
    for v in "$@"; do
        [[ $v =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || continue
        split_decimal "$v"
        sorted+=( $(( D_WHOLE * 10 + D_FRAC / 100000 )) )
    done
    (( ${#sorted[@]} == 0 )) && return 1
    printf '%s\n' "${sorted[@]}" | sort -n \
        | awk 'NR == 1 { lo = $1 } { hi = $1 } END { printf "%d %d\n", lo, hi }'
}

# tenths_pct <tenths> : a percentage with one decimal, for reading rather than maths.
# Negative handled explicitly because bash truncates toward zero, so -35 tenths is
# -3.5 and not the "-3.-5" that a plain remainder would print.
tenths_pct() {
    local t=$1 whole=$(( $1 / 10 )) frac=$(( $1 % 10 )) sign=""
    (( t < 0 )) && sign="-"
    (( whole < 0 )) && whole=$(( -whole ))
    (( frac < 0 )) && frac=$(( -frac ))
    printf '%s%d.%d' "$sign" "$whole" "$frac"
}

report() {
    local file=${1:-$WATTPULSE_HISTORY} days=${2:-90}
    if [[ ! -r $file ]]; then
        printf 'No history yet at %s\n' "$file"
        printf 'Run a session with --history to start one, for example:\n'
        printf '  %s -s -t 120 --history\n\n' "${0##*/}"
        return 0
    fi

    local host; host=$(hostname_s)
    local cutoff; cutoff=$(date -d "-$days days" +%F 2>/dev/null || date +%F)

    # A file written before the tag column has one field fewer, and hard coding
    # the position would shift every column after it.
    local header tag_col
    header=$(head -1 "$file")
    # Found by name rather than assumed, because columns have been appended over the
    # life of the format and a file written today is not the shape of a file written
    # last year. 0 means the column is not there at all.
    tag_col=$(history_column_index "$file" tag)

    local -a volts=() healths=() sags=() dates=() tags=()
    local line tag=""
    # Field order must match HISTORY_HEADER exactly, supply included.
    while IFS=, read -r d h sup v sag hp cy pw ad vd cause ch fb tag; do
        [[ $d == date || -z ${d:-} ]] && continue
        [[ $h != "$host" ]] && continue
        [[ -n $cutoff && $d < $cutoff ]] && continue
        dates+=("$d"); volts+=("$v")
        sags+=("$sag"); healths+=("$hp")
        if (( tag_col > 0 )); then tags+=("$tag"); else tags+=(""); fi
    done < "$file"

    printf '%s\n' "$HISTORY_HEADER"
    local i
    for (( i = 0; i < ${#dates[@]}; i++ )); do
        printf '%s\n' "$(sed -n "$(( i + 2 ))p" "$file")"
    done

    if (( ${#volts[@]} == 0 )); then
        printf '\nNo rows for this host in the last %s days.\n' "$days"
        return 0
    fi

    printf '\nHealth trend, %s over %s days (%s samples):\n' "$host" "$days" "${#volts[@]}"
    printf '  loaded voltage  %s   %sV\n' "$(sparkline "${volts[@]}")" "$(median_of "${volts[@]}")"
    printf '  loaded sag      %s   median %s%%\n' "$(sparkline "${sags[@]}")" "$(median_of "${sags[@]}")"
    local real_health=()
    for i in "${healths[@]}"; do [[ $i == null ]] || real_health+=("$i"); done
    if (( ${#real_health[@]} > 0 )); then
        printf '  capacity        %s   median %s%%\n' "$(sparkline "${real_health[@]}")" "$(median_of "${real_health[@]}")"
    fi

    # Drift: the newest third against the oldest third, so one odd day cannot
    # decide the answer.
    local n=${#volts[@]}
    local third=$(( n / 3 ))
    if (( n >= 6 && third >= 1 )); then
        local -a old=("${volts[@]:0:third}") new=("${volts[@]: -third}")
        local old_med new_med delta
        old_med=$(median_tenths "${old[@]}")
        new_med=$(median_tenths "${new[@]}")
        if [[ $old_med =~ ^-?[0-9]+$ && $new_med =~ ^-?[0-9]+$ ]] && (( old_med > 0 )); then
            # Both medians are tenths of a volt, so the ratio is the same.
            delta=$(( (new_med - old_med) * 10000 / old_med ))
            printf '\n  drift: %sV -> %sV median loaded voltage, %s%%\n' \
                "$(median_of "${old[@]}")" "$(median_of "${new[@]}")" "$(bp_str "$delta")"
            if (( delta <= -300 )); then
                printf '  That is a real decline. A supply rarely recovers, so treat the\n'
                printf '  adapter or cells as consumable rather than looking for a fault.\n'
            elif (( delta <= -100 )); then
                printf '  A slow decline worth watching. Nothing to replace yet.\n'
            else
                printf '  Stable.\n'
            fi
        fi
    else
        printf '\n  Need at least 6 rows to measure drift; %s so far.\n' "${#volts[@]}"
    fi
    return 0
}
