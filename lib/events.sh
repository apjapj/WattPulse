#!/usr/bin/env bash
# WattPulse: Journal watcher, payload assembly and plugin sink dispatch.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.

# ---------------------------------------------------------------------------
# Journal watcher. A single journalctl follower feeds a FIFO that the dashboard
# loop drains non-blocking, so events land in their own panel instead of racing
# the redraw. The previous version ran two identical followers, one of which
# printed straight over the dashboard and neither of which was ever killed.
# ---------------------------------------------------------------------------
JOURNAL_SUDO=""

# Resolve how journalctl is invoked. The default is sudo for a non root user,
# because reading the system journal normally needs it. WATTPULSE_JOURNAL_SUDO
# overrides that: set it empty on a system where your own user journal is already
# readable, which avoids a password prompt on every session.
journal_resolve_sudo() {
    if [[ ${WATTPULSE_JOURNAL_SUDO+set} ]]; then
        JOURNAL_SUDO=$WATTPULSE_JOURNAL_SUDO
    elif [[ $EUID -eq 0 ]]; then
        JOURNAL_SUDO=""
    else
        JOURNAL_SUDO="sudo"
    fi
    if [[ $JOURNAL_SUDO != sudo ]]; then
        return 0
    fi
    sudo -n true 2>/dev/null && return 0
    if ! sudo -v; then
        warn "no sudo for journalctl, event capture disabled (voltage analysis still runs)"
        return 1
    fi
    return 0
}

journal_watch_start() {
    [[ -n $FIFO_PATH ]] && return 0
    FIFO_PATH=$(mktemp -u "${TMPDIR:-/tmp}/wattpulse.fifo.XXXXXX") || return 1
    mkfifo "$FIFO_PATH" || { FIFO_PATH=""; return 1; }
    (
        exec 3>"$FIFO_PATH"
        ${JOURNAL_SUDO:+$JOURNAL_SUDO }journalctl -n 0 -f -o short-iso 2>/dev/null \
            | grep -i --line-buffered -E "$WATTPULSE_JOURNAL_FILTER" >&3
    ) &
    WATCH_PID=$!
    exec 4<"$FIFO_PATH"
    FIFO_FD=4
    return 0
}

journal_watch_stop() {
    kill_tree "$WATCH_PID"
    WATCH_PID=""
    if [[ -n $FIFO_FD ]]; then
        exec 4<&- 2>/dev/null || true
        FIFO_FD=""
    fi
    if [[ -n $FIFO_PATH ]]; then
        rm -f "$FIFO_PATH"
        FIFO_PATH=""
    fi
    return 0
}

journal_drain() {
    [[ -n $FIFO_FD ]] || return 0
    local line kind
    while IFS= read -r -t 0.05 -u "$FIFO_FD" line; do
        [[ -n $line ]] || continue
        EVENT_TOTAL=$(( EVENT_TOTAL + 1 ))
        kind=$(classify_event "$line")
        EVENT_KINDS[$kind]=$(( ${EVENT_KINDS[$kind]:-0} + 1 ))
        printf '%s\n' "$line" >> "$WATTPULSE_EVENT_LOG"
        EVENT_TAIL+=("$line")
        while (( ${#EVENT_TAIL[@]} > WATTPULSE_TAIL_LINES )); do
            EVENT_TAIL=("${EVENT_TAIL[@]:1}")
        done
        emit_fault_if_needed "$kind"
    done
    return 0
}

classify_event() {
    local l=${1,,}
    case "$l" in
        *under-voltage*|*under_voltage*|*voltage_low*|*brownout*) printf 'undervoltage' ;;
        *connect*|*plugged*|*unplug*|*cord*|*adapter*) printf 'connection' ;;
        *throttl*|*cpufreq*) printf 'throttling' ;;
        *thermal*|*overheat*|*temp_thresh*) printf 'thermal' ;;
        *acpi*) printf 'acpi' ;;
        *battery*) printf 'battery' ;;
        *voltage*|*power*|*current*) printf 'power' ;;
        *) printf 'other' ;;
    esac
}

init_event_kinds() {
    local k
    for k in undervoltage throttling thermal acpi connection battery power other; do
        EVENT_KINDS[$k]=0
    done
}
# ---------------------------------------------------------------------------
# Payload assembly. Keys are flat scalars so sinks can read them with sed.
# ---------------------------------------------------------------------------
declare -a KV=()
kv() { KV+=("\"$1\":$2"); }
kvs() { KV+=("\"$1\":\"$(json_escape "$2")\""); }
kvb() { KV+=("\"$1\":$2"); }



bp_or_null() {
    [[ ${1:-} =~ ^-?[0-9]+$ ]] || { printf 'null'; return; }
    bp_str "$1"
}

PAYLOAD_FILE=""
build_payload() {
    local event=$1 started=${2:-$START_TIME} now elapsed
    compute_verdict
    KV=()
    now=$(date +%s)
    elapsed=$(( now - started ))

    kv schema "\"wattpulse/4\""
    kvs event "$event"
    kvs ts "$(now_iso)"
    kv epoch "$now"
    kvs host "$(hostname_s)"
    kvs version "$WATTPULSE_VERSION"
    kvs verdict "$VERDICT"
    kv verdict_exit "$VERDICT_EXIT"
    kvs verdict_reason "$VERDICT_REASON"
    kvs verdict_cause "$VERDICT_CAUSE"
    kv duration_s "$elapsed"

    kvs supply "${BAT_SUPPLY:-${UPOWER_BAT:-}}"
    kvs source "$( [[ -n $BAT_SUPPLY ]] && printf 'sysfs' || printf 'upower' )"
    kvs state "$PS_STATE"
    kvb on_ac "$( [[ ${PS_ONLINE:-0} == 1 ]] && printf 'true' || printf 'false' )"

    kv voltage_v      "$(jdec "$LAST_VOLT_UV" 1000000 3)"
    kv voltage_min_v  "$(jdec "$MIN_V_UV" 1000000 3)"
    kv voltage_max_v  "$(jdec "$MAX_V_UV" 1000000 3)"
    kv voltage_nominal_v "$(jdec "${NOMINAL_V_UV:-0}" 1000000 3)"
    kv voltage_floor_v "$(jdec "$(floor_volt)" 1000000 3)"
    kvb floor_breach "$FLOOR_BREACH"
    kvs floor_breach_since "$FLOOR_BREACH_SINCE"
    kvs last_event "${FLOOR_LABEL:-}"

    if $HAVE_PCT; then
        kv charge_pct "$LAST_PERC"
        kv charge_min_pct "$MIN_PERC"
        kv charge_max_pct "$MAX_PERC"
    else
        kv charge_pct null
        kv charge_min_pct null
        kv charge_max_pct null
    fi
    kv current_a "$(jdec "$LAST_CURRENT_UA" 1000000 3)"
    kv power_w "$(jdec "${PS_POWER_MW:-}" 1000 3)"
    kv health_pct "$(bp_or_null "${PS_HEALTH_PCT:-}")"
    kv cycles "$(jint "${PS_CYCLES:-}")"

    kv sag_pct "$(bp_str "$(sag_bp "$MAX_V_UV" "$MIN_V_UV")")"
    kv sag_loaded_pct "$(sag_loaded_pct)"
    kv sag_idle_pct "$(sag_idle_pct)"
    kv samples "$SAMPLE_COUNT"
    kv samples_idle "$SAMPLE_COUNT_IDLE"
    kv samples_load "$SAMPLE_COUNT_LOAD"
    kvb stressed "$( [[ -n $STRESS_PID ]] && printf 'true' || printf 'false' )"

    kv events_total "$EVENT_TOTAL"
    kv ev_undervoltage "${EVENT_KINDS[undervoltage]:-0}"
    kv ev_connection "${EVENT_KINDS[connection]:-0}"
    kv ev_acpi "${EVENT_KINDS[acpi]:-0}"
    kv ev_throttling "${EVENT_KINDS[throttling]:-0}"
    kv ev_thermal "${EVENT_KINDS[thermal]:-0}"
    kv ev_power "${EVENT_KINDS[power]:-0}"
    kv ev_battery "${EVENT_KINDS[battery]:-0}"
    kv ev_other "${EVENT_KINDS[other]:-0}"

    local IFS=,
    printf '{%s}' "${KV[*]}"
}

# ---------------------------------------------------------------------------
# Plugin sinks. A sink is an executable named after its event list, called as
#   sink <event> <payload-path>      with the payload also on stdin
#   sink --describe                  prints the events it wants
# Search order: --plugin-dir, then ./plugins, then ~/.config/wattpulse/plugins.
# ---------------------------------------------------------------------------
plugin_dirs() {
    [[ -n $WATTPULSE_PLUGIN_DIR ]] && printf '%s\n' "$WATTPULSE_PLUGIN_DIR"
    printf '%s\n' "$SELF_DIR/plugins" "$HOME/.config/wattpulse/plugins"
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

dispatch() {
    local event=$1 payload=$2
    local i name script rc
    for (( i = 0; i < ${#ACTIVE_PLUGINS[@]}; i++ )); do
        script=${PLUGIN_SCRIPTS[i]}
        [[ -n $script ]] || continue
        plugin_subscribes "${ACTIVE_PLUGINS[i]}" "${PLUGIN_EVENTS[i]}" "$event" || continue
        # 1>> not >> so the log is only ever appended to, never truncated, even
        # in the impossible case that it is the payload being read on stdin.
        timeout "$WATTPULSE_PLUGIN_TIMEOUT" "$script" "$event" "$payload" \
            < "$payload" 1>>"$WATTPULSE_PLUGIN_LOG" 2>&1
        rc=$?
        # 69 (missing dependency) and 78 (not configured) mean the sink had
        # nothing to do, which is not a delivery failure. The status is captured
        # before any test, because $? inside "if ! cmd" is the status of the
        # negation, not of the command.
        case $rc in
            0) ;;
            69|78) PLUGIN_SKIPPED=$(( PLUGIN_SKIPPED + 1 )) ;;
            *)
                PLUGIN_ERRORS=$(( PLUGIN_ERRORS + 1 ))
                # A killed or silent sink leaves nothing in its own stderr, so
                # say which one failed: 124 is timeout's "took too long".
                if (( rc == 124 )); then
                    printf 'wattpulse: sink %s timed out after %ss on event %s\n' \
                        "${ACTIVE_PLUGINS[i]}" "$WATTPULSE_PLUGIN_TIMEOUT" "$event" \
                        >> "$WATTPULSE_PLUGIN_LOG"
                else
                    printf 'wattpulse: sink %s failed on event %s with status %s\n' \
                        "${ACTIVE_PLUGINS[i]}" "$event" "$rc" >> "$WATTPULSE_PLUGIN_LOG"
                fi
                ;;
        esac
    done
    return 0
}

emit_payload() {
    local event=$1 started=${2:-$START_TIME}
    [[ ${#ACTIVE_PLUGINS[@]} -gt 0 ]] || return 0
    local dir
    dir=$(mktemp -d "${TMPDIR:-/tmp}/wattpulse.XXXXXX") || return 0
    PAYLOAD_FILE="$dir/payload.json"
    build_payload "$event" "$started" > "$PAYLOAD_FILE"
    dispatch "$event" "$PAYLOAD_FILE"
    rm -rf "$dir"
    PAYLOAD_FILE=""
}

emit_fault_if_needed() {
    local kind=${1:-}
    $FAULT_EMITTED && return 0
    case "$kind" in
        connection|undervoltage) ;;
        *) return 0 ;;
    esac
    FAULT_EMITTED=true
    VERDICT="INTERMITTENT"
    VERDICT_EXIT=$EXIT_INTERMITTENT
    VERDICT_REASON="power state changed without a voltage drop: connector, cable or handshake fault"
    emit_payload fault
    return 0
}

emit_threshold() {
    local label=${1:-threshold}
    FLOOR_LABEL=$label
    emit_payload threshold_breach
}

FLOOR_LABEL=""
emit_recovered() {
    emit_payload recovered
}

# One JSON object per sample, for collectors that tail a file (Vector,
# Telegraf, a filebeat input) or for `--jsonl -` into another process.
write_jsonl() {
    local line
    line=$(build_payload sample "$START_TIME")
    if [[ $JSONL_TARGET == "-" ]]; then
        printf '%s\n' "$line"
    else
        printf '%s\n' "$line" >> "$JSONL_TARGET" 2>/dev/null \
            || warn "cannot append to $JSONL_TARGET"
    fi
}
