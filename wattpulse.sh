#!/bin/bash

# NAME: WattPulse
# VERSION: 4.11.0
# DESCRIPTION: Linux power diagnostic: load-isolated voltage sag, battery wear and
#              charge rate, throttle attribution, a verdict with a cause and an
#              exit code, and sinks for Prometheus, InfluxDB, MQTT and more.

# shellcheck disable=SC2034
# The modules are sourced in a loop, so shellcheck cannot follow them and cannot
# see that a variable assigned here is read over there. Every SC2034 in this file
# is therefore a false positive of the same kind the modules already declare.

set -uo pipefail

readonly WATTPULSE_VERSION="4.11.0"
readonly WATTPULSE_PROGNAME="WattPulse"

# Where the tool and its libraries live. A checkout keeps lib/ beside the script;
# an install puts the script in bin and the libraries under share, so both layouts
# are tried rather than assuming the checkout case.
SELF_PATH=$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
SELF_DIR=$(cd -- "$(dirname -- "$SELF_PATH")" && pwd -P)
LIB_ROOT=""
for _wp_candidate in "$SELF_DIR" "$SELF_DIR/.." "$SELF_DIR/../share/wattpulse" \
                     "$SELF_DIR/../share" "$SELF_DIR/../lib/wattpulse" \
                     /usr/local/share/wattpulse /usr/share/wattpulse; do
    if [[ -r "$_wp_candidate/lib/core/measure.sh" ]]; then
        LIB_ROOT=$(cd -- "$_wp_candidate" && pwd -P)
        break
    fi
done
unset _wp_candidate
if [[ -z $LIB_ROOT ]]; then
    printf 'wattpulse: cannot find the wattpulse libraries.\n' >&2
    printf 'Looked for lib/core/measure.sh next to %s and under share/wattpulse.\n' "$SELF_DIR" >&2
    printf 'Run the tool from a checkout, or reinstall with "make install".\n' >&2
    exit 3
fi

# ---------------------------------------------------------------------------
# Modules. The tool is split by concern, and the directories name the concern:
#
#   core/     configuration, runtime state, measurement and the verdict
#   readers/  one file per source of truth, behind one contract
#   events/   journal capture, and the payload it produces
#   sinks/    where a payload goes: plugin sinks, the textfile collector, JSONL
#   ui/       the live dashboard, the session summary, child process lifecycle
#   cli/      usage text and argument parsing
#   modes/    one file per thing the tool can do instead of monitor
#
# The order is not alphabetical by accident. Configuration and state come first
# because everything else reads them, then the helpers, then the modules that
# read what the helpers computed. Every module shares one set of globals.
#
# lib/common.sh stays at the top of lib/ rather than in a directory because it is
# also the sink SDK: the plugins source it, so its path is part of the contract
# with third party sinks and cannot move.
# ---------------------------------------------------------------------------
# Where the readers live, which for an installed tool is beside these modules.
WATTPULSE_READER_DIR="${WATTPULSE_READER_DIR:-$LIB_ROOT/lib/readers}"

# shellcheck source=lib/common.sh
. "$LIB_ROOT/lib/common.sh"

# Sourced in a loop rather than through a helper function on purpose. A file
# sourced inside a function has its top level declarations become function local,
# which silently empties every array and global the modules share.
for _wp_module in \
    lib/core/state.sh \
    lib/core/measure.sh \
    lib/cli/help.sh \
    lib/cli/args.sh \
    lib/events/journal.sh \
    lib/events/payload.sh \
    lib/sinks/plugins.sh \
    lib/sinks/dispatch.sh \
    lib/sinks/writers.sh \
    lib/ui/dashboard.sh \
    lib/ui/process.sh \
    lib/ui/summary.sh \
    lib/modes/history.sh \
    lib/modes/compare.sh \
    lib/modes/explain.sh \
    lib/modes/cost.sh \
    lib/modes/doctor.sh \
    lib/modes/plugins-mode.sh \
    lib/modes/test-sink.sh \
    lib/modes/selftest.sh \
    lib/readers/_contract.sh
do
    if [[ ! -r "$LIB_ROOT/$_wp_module" ]]; then
        printf 'wattpulse: missing module %s\n' "$_wp_module" >&2
        printf 'The library is incomplete. Reinstall it, or run from a checkout.\n' >&2
        exit 3
    fi
    # shellcheck disable=SC1090
    . "$LIB_ROOT/$_wp_module"
done
unset _wp_module

# Readers load in name order, which is why they are numbered, and the contract
# has to be in place before the first one is read.
for _wp_reader in "$WATTPULSE_READER_DIR"/*.sh; do
    [[ -r $_wp_reader ]] || continue
    # shellcheck disable=SC1090
    . "$_wp_reader"
done
unset _wp_reader

reader_load

# ---------------------------------------------------------------------------
# Entry point.
# ---------------------------------------------------------------------------
plugins_want() {
    local want=$1 i
    for (( i = 0; i < ${#ACTIVE_PLUGINS[@]}; i++ )); do
        [[ -n ${PLUGIN_SCRIPTS[i]} ]] || continue
        plugin_subscribes "${ACTIVE_PLUGINS[i]}" "${PLUGIN_EVENTS[i]}" "$want" && return 0
    done
    return 1
}

acquire_journal_privileges() {
    $WATCH_JOURNAL || return 0
    $RUN_ONCE && return 0
    if ! have journalctl; then
        warn "journalctl is not installed, event capture disabled"
        WATCH_JOURNAL=false
        return 0
    fi
    journal_resolve_sudo || WATCH_JOURNAL=false
    return 0
}

main_loop() {
    local now warned=false
    while :; do
        if read_power; then
            record_sample
        elif ! $warned; then
            warn "no power supply reading available, samples will be empty"
            warned=true
        fi
        journal_drain

        if [[ -n $JSONL_TARGET ]]; then
            write_jsonl
        fi
        if [[ -n $METRICS_FILE ]]; then
            write_metrics "$METRICS_FILE"
        fi
        if [[ -n $HISTORY_FILE ]]; then
            history_append
        fi
        if plugins_want sample; then
            emit_payload sample
        fi

        if $RUN_ONCE; then
            # One reading, machine readable: print the payload unless the caller
            # already asked for --jsonl or --report.
            if [[ -z $JSONL_TARGET && -z $REPORT_FILE ]]; then
                build_payload sample "$START_TIME"
                printf '\n'
            fi
            break
        fi

        render_dashboard
        if [[ -n $LOG_FILE ]]; then
            { sample_line; printf '\n'; } >> "$LOG_FILE"
        fi

        if (( RUN_DURATION > 0 )); then
            now=$(date +%s)
            (( now - START_TIME >= RUN_DURATION )) && break
        fi
        if [[ -n $STRESS_PID ]]; then
            now=$(date +%s)
            if (( now >= STRESS_DEADLINE )); then
                stop_stress
                msg "load test finished, continuing to monitor at idle"
            fi
        fi
        sleep "$WATTPULSE_INTERVAL"
    done
    return 0
}

main() {
    parse_args "$@"
    load_config
    # --history is resolved after the config file is read: capturing it during
    # argument parsing used the built-in path and ignored WATTPULSE_HISTORY set
    # in the file, which is documented as a configuration key.
    if $HISTORY_REQUESTED; then
        HISTORY_FILE=$WATTPULSE_HISTORY
    fi
    $PLUGINS_DISABLED && PLUGIN_LIST=""
    if [[ -z $PLUGIN_LIST && -n $WATTPULSE_PLUGINS ]]; then
        PLUGIN_LIST=$WATTPULSE_PLUGINS
    fi
    init_colors
    validate_config

    : > "$WATTPULSE_PLUGIN_LOG" 2>/dev/null || true

    reader_detect
    init_event_kinds

    if $LIST_PLUGINS; then
        INFO_MODE=true
        list_plugins
        exit 0
    fi
    # [[ -n ]] rather than $TEST_SINK: expanding an empty variable as a command
    # runs the null command, which succeeds, so "if $TEST_SINK" is always true.
    if [[ -n $TEST_SINK ]]; then
        INFO_MODE=true
        test_sink "$TEST_SINK"
        exit $?
    fi
    if $DOCTOR; then
        INFO_MODE=true
        doctor
        exit 0
    fi
    if $SELFTEST; then
        INFO_MODE=true
        selftest
        exit $?
    fi
    if $LIST_TAGS; then
        INFO_MODE=true
        printf 'Labels in %s, most used first:\n\n' "$WATTPULSE_HISTORY"
        report_tags "$WATTPULSE_HISTORY"
        exit 0
    fi
    if $REPORT_HISTORY; then
        INFO_MODE=true
        if [[ -n $COMPARE_TAGS ]]; then
            report_compare "${WATTPULSE_HISTORY}" "$COMPARE_TAGS" "$HISTORY_DAYS"
        else
            report "${WATTPULSE_HISTORY}" "$HISTORY_DAYS"
        fi
        exit 0
    fi
    if $EXPLAIN_ONLY; then
        INFO_MODE=true
        suspend_idle_settings
        read_power >/dev/null 2>&1 && record_sample
        compute_verdict
        explain
        exit "$EXPLAIN_EXIT"
    fi
    if $COST_MODE; then
        INFO_MODE=true
        cost_mode
        exit $?
    fi

    START_TIME=$(date +%s)
    if $SAVE_LOG; then
        LOG_FILE=${LOG_FILE:-"wattpulse_$(date +%Y%m%d_%H%M%S).log"}
        if ! : > "$LOG_FILE" 2>/dev/null; then
            warn "cannot write log file $LOG_FILE, continuing without it"
            LOG_FILE=""
        fi
    fi
    if ! : > "$WATTPULSE_EVENT_LOG" 2>/dev/null; then
        warn "cannot write event log $WATTPULSE_EVENT_LOG"
        WATTPULSE_EVENT_LOG=/dev/null
    fi

    # Detected is not the same as able to measure. A reader that only adds context
    # cannot make an unmeasurable machine measurable, and saying otherwise would
    # leave a desktop with no battery in it looking healthy.
    local standalone=0 reader
    for reader in "${ACTIVE_READERS[@]}"; do
        if reader_can_stand_alone "$reader"; then
            standalone=1
            break
        fi
    done
    if (( standalone == 0 )); then
        warn "no reader found usable hardware, nothing can be measured"
        (( ${#ACTIVE_READERS[@]} > 0 )) && \
            warn "readers found, but none of them measure a rail: ${ACTIVE_READERS[*]}"
        warn "run --doctor to see what this kernel exposes"
    elif [[ -z $BAT_SUPPLY && -n $UPOWER_BAT ]]; then
        msg "no battery present, reading $UPOWER_BAT through upower"
    fi
    if $RUN_STRESS && $RUN_ONCE; then
        warn "--once ignores --stress: a single reading cannot show load sag"
    fi

    plugins_load
    acquire_journal_privileges

    if [[ -t 1 ]] && $SHOW_DASHBOARD && ! $RUN_ONCE; then
        tput smcup 2>/dev/null
        tput civis 2>/dev/null
    fi

    if ! $RUN_ONCE; then
        suspend_idle_settings
        if $WATCH_JOURNAL; then
            journal_watch_start || warn "journal watch could not start, continuing with voltage analysis only"
        fi
        if $RUN_STRESS; then
            local stress_secs=$STRESS_SECS
            (( RUN_DURATION > 0 && STRESS_SECS > RUN_DURATION )) && stress_secs=$RUN_DURATION
            # The idle rail the loaded sag is measured against. Taken before the
            # load starts, because a sample taken after it is a loaded sample and
            # there would be no baseline left to subtract from it.
            read_power >/dev/null 2>&1 && record_sample
            start_stress "$stress_secs" || true
        fi
    fi

    emit_payload session_start
    main_loop
    finish 0
}

main "$@"
