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
report_compare() {
    local file=$1 spec=$2 days=${3:-90}
    if [[ ! -r $file ]]; then
        printf 'No history yet at %s\n\n' "$file"
        return 0
    fi

    local host; host=$(hostname_s)
    local cutoff; cutoff=$(date -d "-$days days" +%F 2>/dev/null || date +%F)

    local -a wanted=()
    read -r -a wanted <<< "${spec//,/ }"

    printf '%s\n' "${C_BOLD}Labelled comparison on $host${C_RESET}"
    printf '  %-18s %5s %10s %10s %10s %10s\n' "tag" "rows" "med V" "med sag" "med cap" "span"
    local tag i rows=0
    for tag in "${wanted[@]}"; do
        [[ -n $tag ]] || continue
        local -a gv=() gs=() gh=() gd=()
        while IFS=, read -r d h sup v sag hp cy pw ad vd cause ch fb gtag; do
            [[ $d == date || -z ${d:-} ]] && continue
            [[ $h == "$host" ]] || continue
            [[ $gtag == "$tag" ]] || continue
            [[ -n $cutoff && $d < $cutoff ]] && continue
            gd+=("$d"); gv+=("$v"); gs+=("$sag"); gh+=("$hp")
        done < "$file"
        if (( ${#gv[@]} == 0 )); then
            printf '  %-18s %5s %s\n' "$tag" "0" "no rows with this tag in the window"
            continue
        fi
        local -a real_h=()
        for hp in "${gh[@]}"; do [[ $hp == null ]] || real_h+=("$hp"); done
        printf '  %-18s %5d %10s %9s%% %9s%% %10s\n' \
            "$tag" "${#gv[@]}" "$(median_of "${gv[@]}")" "$(median_of "${gs[@]}")" \
            "$( (( ${#real_h[@]} > 0 )) && median_of "${real_h[@]}" || printf 'n/a')" \
            "${gd[0]} to ${gd[${#gd[@]}-1]}"
        rows=$(( rows + ${#gv[@]} ))
    done

    if (( rows == 0 )); then
        printf '\n  No rows matched. Label a session with --tag NAME and rerun.\n'
        return 0
    fi

    printf '\n  Compare the med sag column first: that is the number a dock moves.\n'
    printf '  A gap of a couple of percent between two tags on the same machine is a\n'
    printf '  real difference in what is feeding it, not measurement noise.\n'
    return 0
}

# report_tags: what labels exist, so --compare can be spelled without guessing.
report_tags() {
    local file=$1
    [[ -r $file ]] || return 1
    local header
    header=$(head -1 "$file")
    [[ $header == *,tag ]] || { printf 'no tag column in %s\n' "$file"; return 1; }
    local host; host=$(hostname_s)
    tail -n +2 "$file" | awk -F, -v host="$host" '$2 == host { print $14 }' \
        | sort | uniq -c | sort -rn
}
