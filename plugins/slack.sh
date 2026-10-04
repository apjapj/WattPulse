#!/usr/bin/env bash
# WattPulse sink: Slack incoming webhook.
#
# Environment:
#   WATTPULSE_SLACK_WEBHOOK required, the https://hooks.slack.com/services/... URL
#   WATTPULSE_SLACK_SAMPLES set to 1 to post every sample
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/../lib/common.sh"

case "${1:-}" in
    --describe)
        if [[ -n ${WATTPULSE_SLACK_SAMPLES:-} ]]; then
            printf 'session_start sample threshold_breach fault recovered session_end\n'
        else
            printf 'session_start threshold_breach fault recovered session_end\n'
        fi
        exit 0
        ;;
    --check) wp_require WATTPULSE_SLACK_WEBHOOK ;;
esac

wp_require WATTPULSE_SLACK_WEBHOOK

payload=${2:?payload path missing}
event=${1:-unknown}
verdict=$(wp_field "$payload" verdict)

icon=':white_check_mark:'
colour=good
case "$verdict" in
    BROWNOUT) icon=':rotating_light:'; colour=danger ;;
    INTERMITTENT) icon=':warning:'; colour=warning ;;
esac

body=$(printf '{"text":"%s %s","attachments":[{"color":"%s","text":"%s"}]}' \
    "$icon" "$(wp_json_escape "$(wp_severity_title "$event")")" \
    "$colour" "$(wp_json_escape "$(wp_summary_line "$payload")")")

tmp=$(mktemp "${TMPDIR:-/tmp}/wattpulse-slack.XXXXXX") || wp_die "cannot create a temporary file"
trap 'rm -f "$tmp"' EXIT
printf '%s' "$body" > "$tmp"

wp_post_json "$WATTPULSE_SLACK_WEBHOOK" "$tmp"
