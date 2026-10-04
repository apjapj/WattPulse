#!/usr/bin/env bash
# WattPulse reader: Raspberry Pi throttle flags from vcgencmd.
#
# The Pi's own firmware keeps a sticky record of why the clock was reduced:
# under-voltage, frequency cap, thermal limit. The power supply class often does
# not publish a voltage at all on a Pi with a plain USB supply, in which case
# this is the only power signal available, and it is the one the Pi's own
# under-voltage warning uses.
#
# vcgencmd get_throttled prints a hex bitmask. The bits, from the firmware:
#
#   0  under-voltage, currently happening
#   1  frequency capped, currently happening
#   2  frequency capped, has happened since boot
#   3  under-voltage, has happened since boot
#   16 thermal limit active
#   17 thermal limit has happened since boot
#   18 throttled, currently happening
#   19 throttled, has happened since boot
#
# This is context, never the primary rail: the bits describe a symptom the
# firmware already measured, not a voltage to compare against a floor.
# shellcheck disable=SC2034
# A reader fills the PS_* variables for the framework to read after it returns.
# That indirection is the contract, and shellcheck cannot see it.

VCCONCMD_BIN="${VCCONCMD_BIN:-vcgencmd}"

reader_vcgencmd_detect() {
    if have "$VCCONCMD_BIN" || [[ -x /usr/bin/vcgencmd ]] || [[ -x /opt/vc/bin/vcgencmd ]]; then
        return 0
    fi
    return 1
}

vcgencmd_run() {
    local bin=""
    # A bare command name is resolved through PATH. Testing -x on a bare name
    # would look for a file of that name in the working directory and fail, which
    # is how a perfectly good vcgencmd on PATH ends up "not installed".
    if [[ $VCCONCMD_BIN == */* ]]; then
        [[ -x $VCCONCMD_BIN ]] && bin=$VCCONCMD_BIN
    else
        bin=$(command -v "$VCCONCMD_BIN" 2>/dev/null)
    fi
    [[ -n $bin ]] || bin=$(command -v vcgencmd 2>/dev/null)
    [[ -n $bin ]] || bin=/usr/bin/vcgencmd
    [[ -n $bin ]] || bin=/opt/vc/bin/vcgencmd
    [[ -x $bin ]] || return 1
    "$bin" "$@" 2>/dev/null
}

reader_vcgencmd_read() {
    local raw bits
    raw=$(vcgencmd_run get_throttled) || return 1
    raw=${raw#throttled=}
    raw=${raw#0x}
    [[ $raw =~ ^[0-9a-fA-F]+$ ]] || return 1

    # Force the documented width so bit tests are positional, not arithmetic on
    # a shorter string: a Pi 5 with no history prints a single digit.
    while (( ${#raw} < 5 )); do raw="0$raw"; done
    bits=$(( 16#$raw ))

    wp_ctx throttled_hex "$(printf '0x%05X' "$bits")"
    wp_ctx under_voltage_now    "$( (( bits & 1 ))       && echo 1 || echo 0 )"
    wp_ctx frequency_capped_now "$( (( bits & 2 ))       && echo 1 || echo 0 )"
    wp_ctx frequency_capped     "$( (( bits & 4 ))       && echo 1 || echo 0 )"
    wp_ctx under_voltage_seen   "$( (( bits & 8 ))       && echo 1 || echo 0 )"
    wp_ctx thermal_active_now   "$( (( bits & 65536 ))   && echo 1 || echo 0 )"
    wp_ctx thermal_seen         "$( (( bits & 131072 ))  && echo 1 || echo 0 )"
    wp_ctx throttled_now        "$( (( bits & 262144 ))  && echo 1 || echo 0 )"
    wp_ctx throttled_seen       "$( (( bits & 524288 ))  && echo 1 || echo 0 )"

    local reason=""
    (( bits & 1 ))       && reason="under-voltage"
    (( bits & 2 ))       && reason="${reason:+$reason + }frequency capped"
    (( bits & 65536 ))   && reason="${reason:+$reason + }thermal limit"
    (( bits & 262144 ))  && reason="${reason:+$reason + }throttled"
    wp_ctx throttle_reason_now "$reason"
    return 0
}

# vcgencmd only runs as root on some firmware builds. A Pi on a desk is read
# often enough that a sudo prompt every interval is unacceptable, so the reader
# degrades to silent rather than prompting.
vcgencmd_needs_root() {
    local raw
    raw=$(vcgencmd_run get_throttled) || return 0
    if [[ $raw == *"Error"* || $raw == *"error"* ]]; then
        return 0
    fi
    return 1
}