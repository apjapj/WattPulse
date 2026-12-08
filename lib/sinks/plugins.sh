#!/usr/bin/env bash
# WattPulse: Plugin sinks: discovery, loading and readiness.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# Plugin sinks. A sink is an executable named after its event list, called as
#   sink <event> <payload-path>      with the payload also on stdin
#   sink --describe                  prints the events it wants
# Search order: --plugin-dir, then ./plugins, then ~/.config/wattpulse/plugins.
# ---------------------------------------------------------------------------
plugin_dirs() {
    [[ -n $WATTPULSE_PLUGIN_DIR ]] && printf '%s\n' "$WATTPULSE_PLUGIN_DIR"
    printf '%s\n' "$LIB_ROOT/plugins"
    [[ -n ${HOME:-} ]] && printf '%s\n' "$HOME/.config/wattpulse/plugins"
    return 0
}

resolve_plugin() {
    local name=$1 dir
    while IFS= read -r dir; do
        [[ -d $dir ]] || continue
        if [[ -x "$dir/$name" ]]; then printf '%s\n' "$dir/$name"; return 0; fi
        if [[ -x "$dir/$name.sh" ]]; then printf '%s\n' "$dir/$name.sh"; return 0; fi
    done < <(plugin_dirs)
    return 1
}

available_plugins() {
    local dir f base
    while IFS= read -r dir; do
        [[ -d $dir ]] || continue
        for f in "$dir"/*; do
            [[ -f $f && -x $f ]] || continue
            base=${f##*/}
            base=${base%.sh}
            printf '%s\t%s\n' "$base" "$f"
        done
    done < <(plugin_dirs)
}

plugin_subscribes() {
    local name=$1 events=$2 want=$3
    [[ $events == '*' ]] && return 0
    case " $events " in *" $want "*) return 0 ;; esac
    return 1
}

plugins_load() {
    local name script events i
    ACTIVE_PLUGINS=(); PLUGIN_SCRIPTS=(); PLUGIN_EVENTS=(); PLUGIN_STATUS=()
    [[ -n $PLUGIN_LIST ]] || return 0
    local -a wanted=()
    read -r -a wanted <<< "${PLUGIN_LIST//,/ }"
    for name in "${wanted[@]}"; do
        [[ -n $name ]] || continue
        if script=$(resolve_plugin "$name"); then
            events=$(timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --describe 2>>"$WATTPULSE_PLUGIN_LOG" | head -n 1)
            [[ -n $events ]] || events="session_start session_end"
            ACTIVE_PLUGINS+=("$name")
            PLUGIN_SCRIPTS+=("$script")
            PLUGIN_EVENTS+=("$events")
            PLUGIN_STATUS+=("active")
            msg "plugin loaded: $name ($script) [$events]"
        else
            ACTIVE_PLUGINS+=("$name")
            PLUGIN_SCRIPTS+=("")
            PLUGIN_EVENTS+=("")
            PLUGIN_STATUS+=("missing")
            warn "plugin not found: $name (searched $(plugin_dirs | tr '\n' ' '))"
        fi
    done
}
