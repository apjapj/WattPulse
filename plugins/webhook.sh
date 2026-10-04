#!/usr/bin/env bash
# WattPulse sink: generic JSON webhook.
#
# Environment:
#   WATTPULSE_WEBHOOK_URL     required, receives the payload verbatim as JSON
#   WATTPULSE_WEBHOOK_AUTH    optional full Authorization header value
#   WATTPULSE_WEBHOOK_HEADERS optional extra headers, one "Name: value" per line
#   WATTPULSE_WEBHOOK_SAMPLES set to 1 to receive every sample as well
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/../lib/common.sh"

case "${1:-}" in
    --describe)
        if [[ -n ${WATTPULSE_WEBHOOK_SAMPLES:-} ]]; then
            printf 'session_start sample threshold_breach fault recovered session_end\n'
        else
            printf 'session_start threshold_breach fault recovered session_end\n'
        fi
        exit 0
        ;;
    --check) wp_require WATTPULSE_WEBHOOK_URL ;;
esac

wp_require WATTPULSE_WEBHOOK_URL

payload=${2:?payload path missing}
args=()
if [[ -n ${WATTPULSE_WEBHOOK_HEADERS:-} ]]; then
    while IFS= read -r line; do
        [[ -n $line ]] && args+=(-H "$line")
    done <<< "$WATTPULSE_WEBHOOK_HEADERS"
fi

wp_post_json "$WATTPULSE_WEBHOOK_URL" "$payload" "${WATTPULSE_WEBHOOK_AUTH:-}" "${args[@]}"
