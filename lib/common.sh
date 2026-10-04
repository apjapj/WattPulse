#!/usr/bin/env bash
# Shared helpers for WattPulse sinks. Source this file, do not execute it.
#
# Sink contract (see docs/PLUGINS.md for the full description):
#   sink <event> <payload-path>   the payload JSON is also on stdin
#   sink --describe               print the space separated events it wants
#   sink --check                  exit 0 when configured, 78 when not
#
# Exit codes follow sysexits.h so the caller can tell a misconfigured sink
# apart from a sink that actually failed:
#   0 success, 69 missing dependency, 70 internal error, 78 not configured

wp_die() { printf 'wattpulse sink %s: %s\n' "${0##*/}" "$*" >&2; exit 70; }

wp_need_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" &>/dev/null || {
            printf 'wattpulse sink %s: %s is not installed\n' "${0##*/}" "$cmd" >&2
            exit 69
        }
    done
}

wp_require() { # wp_require VAR... : exit 78 when any variable is unset or empty
    local var missing=()
    for var in "$@"; do
        [[ -n ${!var:-} ]] || missing+=("$var")
    done
    if (( ${#missing[@]} > 0 )); then
        printf 'wattpulse sink %s: not configured, set %s\n' "${0##*/}" "${missing[*]}" >&2
        exit 78
    fi
}

wp_field() { # wp_field <payload-file> <key> : read one flat JSON value
    local file=$1 key=$2 value
    [[ -r $file ]] || { printf ''; return 1; }
    value=$(tr ',' '\n' < "$file" | grep -m1 -F "\"$key\":" \
        | sed -e 's/^[^:]*:[[:space:]]*//' -e 's/^"//' -e 's/"$//')
    printf '%s' "$value"
}

wp_number_or_zero() {
    local v=${1:-}
    [[ $v =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || { printf '0'; return; }
    printf '%s' "$v"
}

# One line of human text for chat style sinks.
wp_summary_line() {
    local file=$1
    local host state voltage sag verdict verdict_exit health
    host=$(wp_field "$file" host)
    state=$(wp_field "$file" state)
    voltage=$(wp_field "$file" voltage_v)
    sag=$(wp_field "$file" sag_loaded_pct)
    verdict=$(wp_field "$file" verdict)
    verdict_exit=$(wp_field "$file" verdict_exit)
    health=$(wp_field "$file" health_pct)
    printf 'host %s: %sV, state %s, load sag %s%%, verdict %s (exit %s)' \
        "${host:-unknown}" "${voltage:-n/a}" "${state:-unknown}" "${sag:-0}" \
        "${verdict:-UNKNOWN}" "${verdict_exit:-3}"
    [[ $health == null || -z $health ]] || printf ', capacity %s%% of design' "$health"
}

wp_tags_from_verdict() {
    case "${1:-}" in
        BROWNOUT) printf 'warning' ;;
        INTERMITTENT) printf 'rotating_light' ;;
        HEALTHY) printf 'white_check_mark' ;;
        *) printf 'grey_question' ;;
    esac
}

wp_severity_title() {
    case "${1:-}" in
        session_start) printf 'WattPulse session started' ;;
        session_end) printf 'WattPulse session finished' ;;
        threshold_breach) printf 'WattPulse: critical floor breached' ;;
        fault) printf 'WattPulse: power fault detected' ;;
        recovered) printf 'WattPulse: voltage recovered' ;;
        *) printf 'WattPulse update' ;;
    esac
}

# curl arguments from WATTPULSE_CURL_OPTS, one option per line, for proxies,
# self signed certificates and similar.
wp_curl_opts() {
    [[ -n ${WATTPULSE_CURL_OPTS:-} ]] || return 0
    printf '%s\n' "$WATTPULSE_CURL_OPTS" | while IFS= read -r opt; do
        [[ -n $opt ]] && printf '%s\0' "$opt"
    done
}

# wp_post_json <url> <payload-file> [authorization-header] [extra curl args...]
wp_post_json() {
    local url=$1 payload=$2 auth=${3:-}
    shift 2
    (( $# > 0 )) && shift
    wp_need_cmd curl
    local args=(-sS --fail-with-body --max-time "${WATTPULSE_HTTP_TIMEOUT:-10}"
        -H 'Content-Type: application/json' -X POST --data-binary "@$payload")
    [[ -n $auth ]] && args+=(-H "Authorization: $auth")
    local extra
    while IFS= read -r -d '' extra; do
        args+=("$extra")
    done < <(wp_curl_opts)
    (( $# > 0 )) && args+=("$@")
    curl "${args[@]}" "$url"
}

# wp_get <url> [extra curl args...]
wp_get() {
    local url=$1; shift
    wp_need_cmd curl
    curl -sS --fail --max-time "${WATTPULSE_HTTP_TIMEOUT:-10}" "$@" "$url"
}

wp_json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/ }
    printf '%s' "$s"
}

# Alerts go out for these, the high frequency sample does not, unless a sink
# asks for it explicitly.
wp_is_alert() {
    case "$1" in
        session_start|session_end|threshold_breach|fault|recovered) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Prometheus exposition text for one payload, shared by the pushgateway sink and
# by --metrics. Labels carry the identity, so a dashboard can break a graph down
# by host without a recording rule.
# ---------------------------------------------------------------------------
wp_exposition() { # wp_exposition <payload> <event> [job] [instance]
    local payload=$1 event=$2 job=${3:-wattpulse} instance
    instance=$(wp_field "$payload" host)
    local samples key value verdict
    samples=$(wp_field "$payload" samples)
    verdict=$(wp_field "$payload" verdict)

    local out="wattpulse_info{job=\"$job\",host=\"$instance\",verdict=\"$verdict\"} 1"
    # session_start arrives before the first reading, so writing zeros here would
    # draw a flat line at zero on every dashboard.
    if [[ $samples =~ ^[0-9]+$ ]] && (( samples > 0 )); then
        for key in voltage_v voltage_min_v voltage_max_v voltage_nominal_v voltage_floor_v \
                   sag_pct sag_loaded_pct sag_idle_pct charge_pct current_a power_w \
                   health_pct events_total samples; do
            value=$(wp_field "$payload" "$key")
            [[ $value =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || continue
            out+=$'\n'"wattpulse_$key{job=\"$job\",host=\"$instance\"} $value"
        done
        value=$(wp_field "$payload" floor_breach)
        [[ $value == true ]] && out+=$'\n'"wattpulse_floor_breach{job=\"$job\",host=\"$instance\"} 1"
    fi
    out+=$'\n'"wattpulse_event_info{job=\"$job\",host=\"$instance\",event=\"$event\"} 1"
    printf '%s' "$out"
}
