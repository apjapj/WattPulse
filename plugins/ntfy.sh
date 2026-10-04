#!/usr/bin/env bash
# WattPulse sink: ntfy.sh push notifications.
#
# Environment:
#   WATTPULSE_NTFY_TOPIC   required, topic to publish to
#   WATTPULSE_NTFY_SERVER  default https://ntfy.sh, point at your own server
#   WATTPULSE_NTFY_TOKEN   optional bearer token for a protected server
#   WATTPULSE_NTFY_PRIORITY default 4 (high) for faults, 3 otherwise
#   WATTPULSE_NTFY_SAMPLES set to 1 to notify on every sample, not just events
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/../lib/common.sh"

case "${1:-}" in
    --describe)
        if [[ -n ${WATTPULSE_NTFY_SAMPLES:-} ]]; then
            printf 'session_start sample threshold_breach fault recovered session_end\n'
        else
            printf 'session_start threshold_breach fault recovered session_end\n'
        fi
        exit 0
        ;;
    --check) wp_require WATTPULSE_NTFY_TOPIC ;;
esac

wp_require WATTPULSE_NTFY_TOPIC

payload=${2:?payload path missing}
event=${1:-unknown}
server=${WATTPULSE_NTFY_SERVER:-https://ntfy.sh}
server=${server%/}
verdict=$(wp_field "$payload" verdict)

priority=${WATTPULSE_NTFY_PRIORITY:-}
if [[ -z $priority ]]; then
    case "$verdict" in
        BROWNOUT|INTERMITTENT) priority=5 ;;
        *) priority=3 ;;
    esac
fi

body=$(printf '{"topic":"%s","title":"%s","message":"%s","tags":"%s","priority":%s}' \
    "$(wp_json_escape "$WATTPULSE_NTFY_TOPIC")" \
    "$(wp_json_escape "$(wp_severity_title "$event")")" \
    "$(wp_json_escape "$(wp_summary_line "$payload")")" \
    "$(wp_tags_from_verdict "$verdict")" \
    "$priority")

tmp=$(mktemp "${TMPDIR:-/tmp}/wattpulse-ntfy.XXXXXX") || wp_die "cannot create a temporary file"
trap 'rm -f "$tmp"' EXIT
printf '%s' "$body" > "$tmp"

auth=""
[[ -n ${WATTPULSE_NTFY_TOKEN:-} ]] && auth="Bearer $WATTPULSE_NTFY_TOKEN"
wp_post_json "$server" "$tmp" "$auth"
