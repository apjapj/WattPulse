#!/usr/bin/env bash
# WattPulse sink: run any command, for everything the built in sinks miss.
#
# Environment:
#   WATTPULSE_COMMAND required, command to run
#   WATTPULSE_COMMAND_SAMPLES set to 1 to run it on every sample too
#
# The command receives WATTPULSE_EVENT, WATTPULSE_PAYLOAD (path to the JSON),
# WATTPULSE_VERDICT, WATTPULSE_HOST and WATTPULSE_VOLTAGE_V in its environment
# and the payload on stdin, so a one line telegram, mail or systemd hook is
# enough:
#
#   WATTPULSE_COMMAND='notify-send "WattPulse $WATTPULSE_VERDICT"'
#   WATTPULSE_COMMAND='curl -fsS -X POST -d @- "$TELEGRAM_URL/sendMessage"'
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/../lib/common.sh"

case "${1:-}" in
    --describe)
        if [[ -n ${WATTPULSE_COMMAND_SAMPLES:-} ]]; then
            printf 'session_start sample threshold_breach fault recovered session_end\n'
        else
            printf 'session_start threshold_breach fault recovered session_end\n'
        fi
        exit 0
        ;;
    --check) wp_require WATTPULSE_COMMAND ;;
esac

wp_require WATTPULSE_COMMAND

payload=${2:?payload path missing}
event=${1:-unknown}

export WATTPULSE_EVENT="$event"
export WATTPULSE_PAYLOAD="$payload"
WATTPULSE_VERDICT=$(wp_field "$payload" verdict)
WATTPULSE_HOST=$(wp_field "$payload" host)
WATTPULSE_VOLTAGE_V=$(wp_field "$payload" voltage_v)
WATTPULSE_SAG_PCT=$(wp_field "$payload" sag_loaded_pct)
WATTPULSE_HEALTH_PCT=$(wp_field "$payload" health_pct)
export WATTPULSE_VERDICT WATTPULSE_HOST WATTPULSE_VOLTAGE_V WATTPULSE_SAG_PCT WATTPULSE_HEALTH_PCT

# The command is expanded by the user's own shell on purpose, so $WATTPULSE_*
# placeholders in WATTPULSE_COMMAND work.
bash -c "$WATTPULSE_COMMAND" < "$payload"
