#!/usr/bin/env bash
# WattPulse sink: Discord webhook.
#
# Environment:
#   WATTPULSE_DISCORD_WEBHOOK required, the https://discord.com/api/webhooks/... URL
#   WATTPULSE_DISCORD_SAMPLES set to 1 to post every sample
#   WATTPULSE_DISCORD_USERNAME default WattPulse
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/../lib/common.sh"

case "${1:-}" in
    --describe)
        if [[ -n ${WATTPULSE_DISCORD_SAMPLES:-} ]]; then
            printf 'session_start sample threshold_breach fault recovered session_end\n'
        else
            printf 'session_start threshold_breach fault recovered session_end\n'
        fi
        exit 0
        ;;
    --check) wp_require WATTPULSE_DISCORD_WEBHOOK ;;
esac

wp_require WATTPULSE_DISCORD_WEBHOOK

payload=${2:?payload path missing}
event=${1:-unknown}
verdict=$(wp_field "$payload" verdict)

# Decimal, not hex. Discord's API takes an integer, and 0x2ecc71 in a JSON body is
# not a number: the request is rejected with a parse error, so every Discord
# notification failed and the sink reported success.
colour=3066993
case "$verdict" in
    BROWNOUT) colour=15158332 ;;
    INTERMITTENT) colour=15965202 ;;
esac

body=$(printf '{"username":"%s","embeds":[{"title":"%s","description":"%s","color":%s}]}' \
    "$(wp_json_escape "${WATTPULSE_DISCORD_USERNAME:-WattPulse}")" \
    "$(wp_json_escape "$(wp_severity_title "$event")")" \
    "$(wp_json_escape "$(wp_summary_line "$payload")")" \
    "$colour")

tmp=$(mktemp "${TMPDIR:-/tmp}/wattpulse-discord.XXXXXX") || wp_die "cannot create a temporary file"
trap 'rm -f "$tmp"' EXIT
printf '%s' "$body" > "$tmp"

wp_post_json "$WATTPULSE_DISCORD_WEBHOOK" "$tmp"
