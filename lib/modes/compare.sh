#!/usr/bin/env bash
# WattPulse: Labelled comparison, the safe answer to "is the dock the problem".
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# Labelled groups, the safe answer to "is the dock the problem".
#
# The tempting test is to unplug the dock and measure, which means switching a
# plug. This does the same comparison from measurements already taken: label the
# sessions with --tag and compare the groups. Nothing is switched, nothing is
# cycled, and the comparison uses days of data rather than one lucky minute.
# ---------------------------------------------------------------------------
# How many loaded sessions a label needs before a comparison is allowed to conclude
# anything. Below this the spread is not measurable either, so the rule below would
# be comparing a gap against nothing.
COMPARE_MIN_SESSIONS=3

report_compare() {
    local file=$1 spec=$2 days=${3:-90}
    if [[ ! -r $file ]]; then
        printf 'No history yet at %s\n\n' "$file"
        return 0
    fi

    local host; host=$(hostname_s)
    local cutoff; cutoff=$(date -d "-$days days" +%F 2>/dev/null || date +%F)
    # Whether this file records loaded samples. A file written before that column
    # existed cannot tell a measured loaded sag from the fallback, so its rows are
    # used as they are rather than being thrown away or silently mixed.
    local has_load_col=false
    (( $(history_column_index "$file" samples_load) > 0 )) && has_load_col=true

    local -a wanted=()
    read -r -a wanted <<< "${spec//,/ }"

    local -A rows_n=() med=() lo=() hi=() n=() skipped=() all_med=() all_lo=()
    local -A all_hi=() all_n=() cap=() span=()
    local -a tags=()
    local tag
    for tag in "${wanted[@]}"; do
        [[ -n $tag ]] || continue
        local -a gv=() gs=() gall=() gh=() gd=()
        local seen=0 skip=0
        while IFS=, read -r d h sup v sag hp cy pw ad vd cause ch fb gtag gload; do
            [[ $d == date || -z ${d:-} ]] && continue
            [[ $h == "$host" ]] || continue
            [[ $gtag == "$tag" ]] || continue
            [[ -n $cutoff && $d < $cutoff ]] && continue
            gd+=("$d"); gv+=("$v"); gh+=("$hp"); gall+=("$sag")
            seen=$(( seen + 1 ))
            # Only rows that actually measured a loaded sag go into the loaded
            # figures. A row with no load test carries the overall sag instead, which
            # is a different quantity, and averaging the two gives a number that
            # describes neither.
            if [[ $has_load_col == false || ${gload:-0} -gt 0 ]]; then
                gs+=("$sag")
            else
                skip=$(( skip + 1 ))
            fi
        done < "$file"
        (( seen == 0 )) && continue

        tags+=("$tag")
        rows_n[$tag]=$seen
        skipped[$tag]=$skip
        n[$tag]=${#gs[@]}
        all_n[$tag]=${#gall[@]}
        cap[$tag]="n/a"
        med[$tag]=""; lo[$tag]=""; hi[$tag]=""
        all_med[$tag]=""; all_lo[$tag]=""; all_hi[$tag]=""
        span[$tag]="${gd[0]} to ${gd[${#gd[@]}-1]}"

        local -a real_h=()
        local hp
        for hp in "${gh[@]}"; do [[ $hp == null ]] || real_h+=("$hp"); done
        if (( ${#real_h[@]} > 0 )); then
            cap[$tag]=$(median_of "${real_h[@]}")
        fi

        local sp
        if (( ${#gs[@]} > 0 )); then
            med[$tag]=$(median_tenths "${gs[@]}")
            if sp=$(spread_tenths "${gs[@]}"); then
                read -r lo[$tag] hi[$tag] <<< "$sp"
            fi
        fi
        if (( ${#gall[@]} > 0 )); then
            all_med[$tag]=$(median_tenths "${gall[@]}")
            if sp=$(spread_tenths "${gall[@]}"); then
                read -r all_lo[$tag] all_hi[$tag] <<< "$sp"
            fi
        fi
    done

    if (( ${#tags[@]} == 0 )); then
        printf 'No rows matched %s for %s in the last %s days.\n' "$spec" "$host" "$days"
        printf 'Label a session with --tag NAME and rerun.\n'
        return 0
    fi

    # Loaded sag is the figure that shows a dock, so it is preferred. When no label
    # recorded a load test at all the comparison still runs on the overall sag, and
    # says so, because refusing to compare at all would be unhelpful to somebody
    # comparing two setups with plain one shot readings.
    # Which set of figures to use, decided per label rather than globally.
    #
    # Loaded sag is the figure that shows a dock, so it is preferred. When no label
    # recorded a load test at all, every label falls back to overall sag and the
    # output says so, because refusing to compare at all would be unhelpful to
    # somebody comparing two setups with plain one shot readings.
    #
    # When only some labels have load tests the comparison is refused instead. One
    # group measured under load and the other measured at idle are not two points on
    # one scale, and subtracting them produces a confident number about nothing.
    local loaded_count=0 all_count=0
    local t
    for t in "${tags[@]}"; do
        [[ -n ${med[$t]} ]] && loaded_count=$(( loaded_count + 1 ))
        all_count=$(( all_count + 1 ))
    done

    # Copied into locals rather than reached through a nameref that points at
    # another nameref: bash does not resolve a chain of those reliably, and the
    # failure is an unbound variable under `set -u` rather than a clear error.
    local -A use_med=() use_lo=() use_hi=() use_n=()
    local using_loaded=true
    if (( loaded_count == 0 )); then
        using_loaded=false
    elif (( loaded_count < all_count )); then
        printf '  Not comparing: %d of %d labels recorded a load test, so the two\n' \
            "$loaded_count" "$all_count"
        printf '  groups are not measuring the same thing. Labelled sessions need --stress\n'
        printf '  on both sides for this to mean anything.\n\n'
        for t in "${tags[@]}"; do
            if [[ -z ${med[$t]} ]]; then
                printf '    %s has no loaded session in the window (%d row(s), none with a load test)\n' \
                    "$t" "${rows_n[$t]}"
            fi
        done
        printf '\n'
        return 0
    fi
    for t in "${tags[@]}"; do
        if $using_loaded; then
            use_med[$t]=${med[$t]}; use_lo[$t]=${lo[$t]}; use_hi[$t]=${hi[$t]}; use_n[$t]=${n[$t]}
        else
            use_med[$t]=${all_med[$t]}; use_lo[$t]=${all_lo[$t]}
            use_hi[$t]=${all_hi[$t]}; use_n[$t]=${all_n[$t]}
        fi
    done

    printf '%s\n' "${C_BOLD}Labelled comparison on $host${C_RESET}"
    printf '  %-18s %5s %6s %10s %17s %9s\n' \
        "tag" "rows" "loaded" "med sag" "sag range" "med cap"
    local skipped_total=0
    for t in "${tags[@]}"; do
        local range_text="-" med_text="-"
        if [[ -n ${use_med[$t]} ]]; then
            med_text="$(tenths_pct "${use_med[$t]}")%"
            range_text="$(tenths_pct "${use_lo[$t]}")-$(tenths_pct "${use_hi[$t]}")%"
        fi
        printf '  %-18s %5d %6d %10s %17s %8s%%\n' \
            "$t" "${rows_n[$t]}" "${use_n[$t]}" "$med_text" "$range_text" "${cap[$t]}"
        skipped_total=$(( skipped_total + ${skipped[$t]:-0} ))
    done

    printf '\n'
    if ! $using_loaded; then
        printf '  No label recorded a load test, so these are overall sag figures rather\n'
        printf '  than loaded ones. They still compare, but a dock shows up more clearly\n'
        printf '  under load: label sessions you run with --stress.\n\n'
    elif (( skipped_total > 0 )); then
        printf '  %d row(s) carried no load test and were left out of the sag figures,\n' "$skipped_total"
        printf '  because in those rows the column holds the overall sag instead.\n\n'
    fi

    report_compare_verdict tags use_med use_lo use_hi use_n
    return 0
}

# ---------------------------------------------------------------------------
# The verdict, computed rather than asserted.
#
# This used to end with a fixed line saying that a gap of a couple of percent
# between two tags is a real difference rather than noise. That was printed
# whatever the data was: one session per tag, a gap of two percent, and the tool
# said so just as confidently as it would for two months of sessions. A comparison
# that cannot say "I do not know yet" is not a comparison, it is a story.
#
# So the gap is measured against the movement inside the groups themselves, and the
# sample size is stated before anything is concluded. Load sag is the column that
# matters here, because that is the number a dock moves.
# ---------------------------------------------------------------------------
report_compare_verdict() { # report_compare_verdict <tags> <med> <lo> <hi> <n>, by nameref
    local -n v_tags=$1 v_med=$2 v_lo=$3 v_hi=$4 v_n=$5

    local -a usable=()
    local t
    for t in "${v_tags[@]}"; do
        if [[ -n ${v_med[$t]:-} ]]; then usable+=("$t"); fi
    done

    if (( ${#usable[@]} == 0 )); then
        printf '  Nothing to compare: no label has a sag figure in this window.\n'
        return 0
    fi

    if (( ${#usable[@]} < 2 )); then
        local only=${usable[0]}
        printf '  Only %s has sessions to compare against (%d of them).\n' \
            "$only" "${v_n[$only]}"
        printf '  Label a second setup and rerun: wattpulse --history --tag NAME\n'
        return 0
    fi

    local a=${usable[0]} b=${usable[1]}
    # Read out before doing arithmetic on them. Inside $(( )) bash expands a bare
    # subscript as the *value* of that variable rather than as a string key, so
    # v_med[a] there silently looks up the wrong entry and, under `set -u`, fails.
    local ma=${v_med[$a]} mb=${v_med[$b]}
    local la=${v_lo[$a]} ha=${v_hi[$a]} lb=${v_lo[$b]} hb=${v_hi[$b]}
    local na=${v_n[$a]:-0} nb=${v_n[$b]:-0}
    local delta=$(( ma - mb ))
    (( delta < 0 )) && delta=$(( -delta ))
    local spread_a=$(( ha - la )) spread_b=$(( hb - lb ))
    local spread=$spread_a
    (( spread_b > spread )) && spread=$spread_b
    local thin=$na
    (( nb < thin )) && thin=$nb

    printf '  %s minus %s: %s points of sag\n' \
        "$a" "$b" "$(tenths_pct "$delta")"
    printf '  Each group moves by itself: %s spans %s, %s spans %s\n' \
        "$a" "$(tenths_pct "$spread_a")" "$b" "$(tenths_pct "$spread_b")"
    printf '\n'

    if (( thin < COMPARE_MIN_SESSIONS )); then
        printf '  Verdict: not yet. The thinnest group has %d session(s), and a single\n' "$thin"
        printf '  measurement cannot be told apart from ordinary variation on a given day.\n'
        printf '  Keep labelling for a few more days and run this again.\n'
        return 0
    fi

    if (( delta > spread )); then
        printf '  Verdict: probably real. The gap is wider than the movement inside either\n'
        printf '  group on its own, which is what a genuine difference in what is feeding\n'
        printf '  the machine looks like.\n'
        return 0
    fi

    printf '  Verdict: not shown to be real. The gap is no wider than the movement inside a\n'
    printf '  group by itself, so ordinary variation accounts for it. More sessions before\n'
    printf '  believing this, and check both labels were measured the same way.\n'
    return 0
}


# report_tags: what labels exist, so --compare can be spelled without guessing.
report_tags() {
    local file=$1
    [[ -r $file ]] || return 1
    local col
    col=$(history_column_index "$file" tag)
    (( col > 0 )) || { printf 'no tag column in %s\n' "$file"; return 1; }
    local host; host=$(hostname_s)
    tail -n +2 "$file" | awk -F, -v host="$host" -v c="$col" '$2 == host { print $c }' \
        | sort | uniq -c | sort -rn
}
