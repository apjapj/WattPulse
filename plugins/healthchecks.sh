#!/usr/bin/env bash
# WattPulse sink: Healthchecks.io cron style pings.
#
# Environment:
#   WATTPULSE_HEALTHCHECKS_URL required, the full ping base URL including the
#                             UUID, for example https://hc-ping.com/UUID
#   WATTPULSE_HEALTHCHECKS_START set to 0 to skip the session_start ping
#
# session_start pings /start, session_end pings the base URL (success) or /fail
# when the verdict is a fault, so a machine that browns out on every run shows
# as a failing check with the right uptime history.
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/../lib/common.sh"

case "${1:-}" in
    --describe) printf 'session_start threshold_breach fault recovered session_end\n'; exit 0 ;;
    --check) wp_require WATTPULSE_HEALTHCHECKS_URL ;;
esac

wp_require WATTPULSE_HEALTHCHECKS_URL

payload=${2:?payload path missing}
event=${1:-unknown}
base=${WATTPULSE_HEALTHCHECKS_URL%/}
verdict=$(wp_field "$payload" verdict)

case "$event" in
    session_start)
        [[ ${WATTPULSE_HEALTHCHECKS_START:-1} == 0 ]] && exit 0
        url="$base/start"
        ;;
    threshold_breach|fault)
        url="$base/fail"
        ;;
    session_end)
        case "$verdict" in
            HEALTHY) url="$base" ;;
            *) url="$base/fail" ;;
        esac
        ;;
    recovered) url="$base" ;;
    *) exit 0 ;;
esac

reason=$(wp_json_escape "$(wp_summary_line "$payload")")
wp_get "$url" --data-urlencode "msg=$reason" -o /dev/null
