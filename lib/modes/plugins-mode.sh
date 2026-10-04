#!/usr/bin/env bash
# WattPulse: --list-plugins: the sinks that exist and whether they are configured.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

list_plugins() {
    local name script events status
    printf '%s\n' "Available WattPulse sinks (activate with --plugins \"name ...\"):"
    local found=false
    while IFS=$'\t' read -r name script; do
        [[ -n $name ]] || continue
        found=true
        events=$(timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --describe 2>/dev/null | head -n 1)
        status="ready"
        timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" --check >/dev/null 2>&1 || status="needs configuration"
        printf '  %-16s %-58s %s\n' "$name" "${events:-unknown}" "$status"
    done < <(available_plugins)
    $found || printf '  (no sinks found in %s)\n' "$(plugin_dirs | tr '\n' ' ')"
    return 0
}
