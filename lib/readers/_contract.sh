#!/usr/bin/env bash
# WattPulse: reader contract.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# Every reader answers one question: "what can this machine tell me about its
# power right now". A reader is two functions plus a name:
#
#   reader_<name>_detect   0 when this reader has something to say
#   reader_<name>_read     fills the reader variables and returns 0
#
# Readers are additive. Supporting a new device means dropping one file in this
# directory. Nothing else in the tool changes, because the loop below globs the
# directory and every reader writes the same variables.
#
# A reader fills two kinds of variable:
#
#   Primary, the rail itself: voltage, charge, current, power, capacity, mains
#   presence and the floor for that rail. The first reader to produce a voltage
#   wins, so a battery beats a UPS beats a wall adapter, and the values a later
#   reader sets are kept only for the fields the primary did not fill.
#
#   Context, everything else: throttle flags, other rails, UPS load and runtime,
#   adapter rating. Context is recorded with wp_ctx and merged so that a reader
#   that cannot see something this sample leaves the previous reader's value
#   alone instead of blanking it. Keys are namespaced by reader name, so two
#   readers cannot collide.
#
# shellcheck disable=SC2034
# These modules share one set of globals across files.

# ---------------------------------------------------------------------------
# State. Raw driver units: voltage in microvolts, current in microamps, power in
# milliwatts, percentages as whole numbers, capacity health in basis points.
# ---------------------------------------------------------------------------
PS_STATE=""          # charging, discharging, full, not charging, on battery
PS_VOLT_UV=0         # voltage now, 0 when unknown
PS_PERC=""           # charge percentage, empty when the hardware has none
PS_CURRENT_UA=0      # current now
PS_POWER_MW=""       # power now, empty when unknown
PS_HEALTH_PCT=""     # capacity against design, in basis points
PS_CYCLES=""         # cycle count where published
PS_ONLINE=""         # mains or USB-C PD present, "0" or "1"
PS_VOLT_FLOOR_UV=0   # critical floor for the rail
PS_NOMINAL_V_UV=0    # nominal rail
PS_SUPPLY_NAME=""    # what the primary reader measured, for display
PS_ENERGY_NOW_UWH="" # charge in the pack, micro watt or ampere hours
PS_ENERGY_FULL_UWH=""
PS_ENERGY_DESIGN_UWH=""
PS_ENERGY_UNIT=""    # uWh or uAh, as the driver publishes it
PS_PRIMARY_READER=""

# Owned by the sysfs reader, declared here so `set -u` is satisfied for every
# other module before a single reader has run.
BAT_SUPPLY=""
SUPPLY_KIND="battery"
SUPPLY_SUMMARY=""
NOMINAL_SOURCE=""
PS_VAL=""
declare -A PS_UEVENT=()

declare -A PS_CTX=()          # context recorded by the reader that just ran
declare -A PS_CTX_OUT=()      # context merged across every reader this sample

# ---------------------------------------------------------------------------
# wp_ctx <key> <value> : record context. The reader name is prefixed to the key,
# so a value can always be traced back to the reader that produced it, and two
# readers cannot collide. The separator is an underscore, which means the keys
# are also the payload field names, and look them up with wp_ctx_get <reader>_<key>.
# ---------------------------------------------------------------------------
wp_ctx() {
    local key=$1 value=$2
    [[ -n $value ]] || return 0
    PS_CTX["$CTX_PREFIX$key"]=$value
}

wp_ctx_reset() {
    PS_CTX=()
    # Underscore, not a dot: these keys become JSON field names, and a dot would
    # read as a nested object that is not there.
    CTX_PREFIX=${1:-}_
}

wp_ctx_flush() {
    local key
    for key in "${!PS_CTX[@]}"; do
        [[ -n ${PS_CTX_OUT[$key]:-} ]] || PS_CTX_OUT[$key]=${PS_CTX[$key]}
    done
    return 0
}

wp_ctx_get() { printf '%s' "${PS_CTX_OUT[$1]:-}"; }

CTX_PREFIX=""

# ---------------------------------------------------------------------------
# reader_reset: clear the primary variables. Every reader must be handed a clean
# slate, otherwise an attribute that stops being published keeps showing the
# previous sample's value and the dashboard reports a fault that has healed.
# ---------------------------------------------------------------------------
reader_reset() {
    PS_STATE=""; PS_VOLT_UV=0; PS_PERC=""; PS_CURRENT_UA=0; PS_POWER_MW=""
    PS_HEALTH_PCT=""; PS_CYCLES=""; PS_ONLINE=""; PS_VOLT_FLOOR_UV=0
    PS_NOMINAL_V_UV=0; PS_SUPPLY_NAME=""
}

# Snapshot of the primary rail, restored after every reader has run. Context
# such as "a UPS has taken over" deliberately lives outside this set: it is
# merged separately so a reader without a rail of its own can still contribute.
PRIM_V=0
PRIM_FLOOR=0
PRIM_NOM=0
PRIM_STATE=""
PRIM_PERC=""
PRIM_CURR=0
PRIM_POWER=""
PRIM_HEALTH=""
PRIM_CYCLES=""
PRIM_ONLINE=""
PRIM_NAME=""
reader_take_primary() {
    PRIM_V=$PS_VOLT_UV; PRIM_FLOOR=$PS_VOLT_FLOOR_UV; PRIM_NOM=$PS_NOMINAL_V_UV
    PRIM_STATE=$PS_STATE; PRIM_PERC=$PS_PERC; PRIM_CURR=$PS_CURRENT_UA
    PRIM_POWER=$PS_POWER_MW; PRIM_HEALTH=$PS_HEALTH_PCT; PRIM_CYCLES=$PS_CYCLES
    PRIM_ONLINE=$PS_ONLINE; PRIM_NAME=$PS_SUPPLY_NAME
}

reader_restore_primary() {
    PS_VOLT_UV=$PRIM_V; PS_VOLT_FLOOR_UV=$PRIM_FLOOR; PS_NOMINAL_V_UV=$PRIM_NOM
    PS_STATE=$PRIM_STATE; PS_PERC=$PRIM_PERC; PS_CURRENT_UA=$PRIM_CURR
    PS_POWER_MW=$PRIM_POWER; PS_HEALTH_PCT=$PRIM_HEALTH; PS_CYCLES=$PRIM_CYCLES
    PS_ONLINE=$PRIM_ONLINE; PS_SUPPLY_NAME=$PRIM_NAME
}

# ---------------------------------------------------------------------------
# reader_load: source every reader in the directory, in name order.
# ---------------------------------------------------------------------------
declare -a WP_READERS=()
declare -a ACTIVE_READERS=()
reader_load() {
    local f base name
    WP_READERS=()
    for f in "$WATTPULSE_READER_DIR"/*.sh; do
        [[ -r $f ]] || continue
        base=${f##*/}
        base=${base%.sh}
        # Files are numbered so the load order is deterministic: 10-sysfs.sh
        # defines reader_sysfs_detect and reader_sysfs_read.
        name=${base#[0-9]*-}
        name=${name#reader_}
        # shellcheck disable=SC1090
        . "$f" || warn "reader failed to load: $f"
        WP_READERS+=("$name")
    done
    (( ${#WP_READERS[@]} > 0 )) || warn "no readers found in $WATTPULSE_READER_DIR"
    return 0
}

# ---------------------------------------------------------------------------
# reader_detect: which readers apply here. WATTPULSE_READER_ORDER may name them
# explicitly, which is how a user forces the UPS reader ahead of the battery on
# a machine where both exist.
# ---------------------------------------------------------------------------
reader_detect() {
    local name
    ACTIVE_READERS=()
    if [[ -n ${WATTPULSE_READER_ORDER:-} ]]; then
        local -a wanted=()
        read -r -a wanted <<< "${WATTPULSE_READER_ORDER//,/ }"
        for name in "${wanted[@]}"; do
            [[ -n $name ]] || continue
            if declare -F "reader_${name}_detect" >/dev/null; then
                reader_"$name"_detect && ACTIVE_READERS+=("$name")
            else
                warn "unknown reader in WATTPULSE_READER_ORDER: $name"
            fi
        done
        return 0
    fi
    for name in "${WP_READERS[@]}"; do
        declare -F "reader_${name}_detect" >/dev/null || continue
        reader_"$name"_detect && ACTIVE_READERS+=("$name")
    done
    return 0
}

# ---------------------------------------------------------------------------
# reader_can_stand_alone: true unless the reader declares itself context only.
# A context only reader adds to a measurement made by somebody else, so on its own
# it is not evidence that the machine can be measured at all.
# ---------------------------------------------------------------------------
reader_can_stand_alone() {
    declare -F "reader_${1}_context_only" >/dev/null || return 0
    ! reader_"$1"_context_only
}

# ---------------------------------------------------------------------------
# reader_read_all: run every active reader. The first one to produce a voltage
# becomes the primary rail and its reading is kept. Later readers still run,
# because the cheap ones see things the primary cannot: throttle flags on a Pi,
# other rails on a desktop, whether a UPS has taken over from a failing adapter.
# ---------------------------------------------------------------------------
reader_read_all() {
    local name produced=0
    PS_CTX_OUT=()
    PS_PRIMARY_READER=""
    for name in "${ACTIVE_READERS[@]}"; do
        declare -F "reader_${name}_read" >/dev/null || continue
        wp_ctx_reset "$name"
        reader_reset
        reader_"$name"_read || continue
        # A reader that only adds context cannot, on its own, make a machine
        # measurable. cpufreq publishes clocks and throttle state on a desktop
        # with no battery in it at all, and counting that as hardware found turns
        # "there is nothing here to measure" into a healthy report, which is the
        # one thing a diagnostic must never do.
        if declare -F "reader_${name}_context_only" >/dev/null \
           && reader_"$name"_context_only; then
            [[ -n $PS_PRIMARY_READER ]] && produced=1
        else
            produced=1
        fi
        wp_ctx_flush
        if [[ -z $PS_PRIMARY_READER && $PS_VOLT_UV -gt 0 ]]; then
            PS_PRIMARY_READER=$name
            reader_take_primary
        fi
    done
    # A reader that produces context but no rail still counts. A Pi on a plain
    # USB supply publishes no voltage at all, and its throttle flags are then the
    # only power evidence there is; refusing to sample would report that machine
    # as having nothing to measure.
    (( produced )) || return 1
    if [[ -n $PS_PRIMARY_READER ]]; then
        reader_restore_primary
        PS_SUPPLY_NAME=${PS_SUPPLY_NAME:-$PS_PRIMARY_READER}
    else
        PS_SUPPLY_NAME="no rail, context only"
    fi
    return 0
}