# Writing a WattPulse sink

A sink is any executable that WattPulse can call with an event and a JSON payload. The bundled
sinks in `plugins/` are ordinary scripts and double as worked examples, so the fastest way to write
one is to copy the closest of them and change the last ten lines.

## Bundled sinks

Enable them with `--plugins` or `WATTPULSE_PLUGINS`, and prove each one with `--test-sink NAME`.

| Sink | Required | Optional (default) |
| :--- | :--- | :--- |
| `command` | `WATTPULSE_COMMAND` | |
| `discord` | `WATTPULSE_DISCORD_WEBHOOK` | `WATTPULSE_DISCORD_USERNAME` (WattPulse) |
| `healthchecks` | `WATTPULSE_HEALTHCHECKS_URL` | `WATTPULSE_HEALTHCHECKS_START` (set 0 to skip the start ping) |
| `homeassistant` | `WATTPULSE_HOMEASSISTANT_URL`, `WATTPULSE_HOMEASSISTANT_TOKEN` | `WATTPULSE_HOMEASSISTANT_ENTITY` (`sensor.wattpulse`) |
| `influxdb` | `WATTPULSE_INFLUXDB_URL`, `WATTPULSE_INFLUXDB_TOKEN` | `WATTPULSE_INFLUXDB_ORG`, `WATTPULSE_INFLUXDB_BUCKET`, `WATTPULSE_INFLUXDB_MEASUREMENT` (all `wattpulse`) |
| `mqtt` | `WATTPULSE_MQTT_HOST` | `WATTPULSE_MQTT_PORT` (1883), `WATTPULSE_MQTT_TOPIC`, `WATTPULSE_MQTT_USER`, `WATTPULSE_MQTT_PASS`, `WATTPULSE_MQTT_RETAIN` (1), `WATTPULSE_MQTT_DISCOVER` (1), `WATTPULSE_MQTT_PREFIX` (`homeassistant`), `WATTPULSE_MQTT_EXPIRE_AFTER` (unset) |
| `ntfy` | `WATTPULSE_NTFY_TOPIC` | `WATTPULSE_NTFY_SERVER` (`https://ntfy.sh`), `WATTPULSE_NTFY_TOKEN`, `WATTPULSE_NTFY_PRIORITY` (4 for faults, 3 otherwise) |
| `pushgateway` | `WATTPULSE_PUSHGATEWAY_URL` | `WATTPULSE_PUSHGATEWAY_JOB` (`wattpulse`), `WATTPULSE_PUSHGATEWAY_AUTH` |
| `slack` | `WATTPULSE_SLACK_WEBHOOK` | |
| `uptime-kuma` | `WATTPULSE_UPTIMEKUMA_URL` | `WATTPULSE_UPTIMEKUMA_PING` (1) |
| `webhook` | `WATTPULSE_WEBHOOK_URL` | `WATTPULSE_WEBHOOK_AUTH`, `WATTPULSE_WEBHOOK_HEADERS` (one `Name: value` per line) |

All but `healthchecks` also take a `..._SAMPLES=1` setting, such as `WATTPULSE_NTFY_SAMPLES`, to receive
every sample and not only events.

`command` receives `WATTPULSE_EVENT`, `WATTPULSE_PAYLOAD` (a path to the JSON), `WATTPULSE_VERDICT`,
`WATTPULSE_HOST` and `WATTPULSE_VOLTAGE_V` in its environment.

## The contract

```
sink <event> <payload-path>     the payload JSON is on stdin and at <payload-path>
sink --describe                 print the space separated events it wants
sink --check                    exit 0 when configured, 78 when it is not
```

- `--describe` is called once per session. Its first line is read as a list of event names, or `*`
  for every event. A sink that never prints anything is treated as wanting `session_start` and
  `session_end`.
- The payload path and stdin hold the same bytes. Read whichever is convenient; stdin is friendlier
  for pipes.
- A sink is killed after `WATTPULSE_PLUGIN_TIMEOUT` seconds (5 by default) so a hung endpoint cannot
  stall the dashboard.
- Sink stderr, and the output of a misconfigured or failing sink, is appended to
  `WATTPULSE_PLUGIN_LOG` (`/tmp/wattpulse_plugins.log`).

### Events

| Event | When it fires |
| :--- | :--- |
| `session_start` | Once, before the first sample |
| `sample` | Every interval, but only if a sink subscribes to it |
| `threshold_breach` | The voltage crossed the critical floor, or a verdict cause began: `sag`, `adapter_undersized`, `ripple`, `charge_stalled`, `pd_flapping` or `mains_unstable`. The cause is in `verdict_cause` and `last_event` |
| `fault` | A power state change was logged with stable voltage |
| `recovered` | The floor was regained, or the cause that alerted has cleared |
| `session_end` | Once, during teardown, after the summary |

A `threshold_breach` is rate limited per cause by `WATTPULSE_ALERT_COOLDOWN` (900 seconds by default), so
one fault never silences a different one. `capacity` does not alert: a worn pack is a purchase decision
rather than an emergency. `sample` is
opt-in because it is the only high frequency event, and a sink that wants it should usually be
configurable: `--samples` style settings such as `WATTPULSE_NTFY_SAMPLES=1` are how the bundled sinks
expose that choice.

### Exit codes

| Code | Meaning | WattPulse counts it as |
| :--- | :--- | :--- |
| 0 | Delivered | nothing |
| 69 | Missing dependency (`EX_UNAVAILABLE`) | skipped |
| 78 | Not configured (`EX_CONFIG`) | skipped |
| other | Failed | an error, reported in the summary |

Exiting 78 is the polite way to say "I have nothing configured, that is not a failure". A sink
enabled without its credentials then produces one explanatory line in the sink log instead of a
false alarm.

## Payload

The payload is deliberately flat, so a sink can read a field with `sed` and needs no JSON parser at
all. Numeric fields are real JSON numbers, `health_pct` and `cycles` are `null` when the driver does
not publish them.

```
schema            "wattpulse/4"
event             sample | session_start | threshold_breach | fault | recovered | session_end
ts                UTC timestamp, ISO 8601
epoch             UTC timestamp, seconds since the epoch
host              hostname
version           WattPulse version
verdict           HEALTHY | INTERMITTENT | BROWNOUT | UNKNOWN
verdict_exit      0, 1, 2 or 3
verdict_reason    one sentence of plain text
verdict_cause     floor | capacity | sag | ripple | adapter_undersized |
                  charge_stalled | pd_flapping | undervoltage_flag |
                  mains_unstable | connection
duration_s        seconds since the session started
supply            sysfs supply name, or the upower device
source            the reader that supplied the rail: sysfs | upower | nut | hwmon | ...
state             discharging, charging, full, not charging, unknown
on_ac             true | false
voltage_v         latest reading
voltage_min_v     lowest seen this session
voltage_max_v     highest seen this session
voltage_nominal_v nominal rail, and where it came from
voltage_floor_v   critical floor in force
floor_breach      true while below the floor
charge_pct        latest charge, null on a mains only machine
charge_min_pct    lowest charge seen
charge_max_pct    highest charge seen
current_a         latest current
power_w           voltage times current, or power_now
health_pct        full charge as a percentage of design capacity
cycles            cycle count where published
sag_pct           overall drop relative to the session maximum
sag_loaded_pct    drop from the idle rail to the lowest under load reading; null
                  when the session took no sample under load, never a fallback
sag_idle_pct      drop across idle samples only; null when there were none
ripple_mv         standard deviation of the rail, millivolts
ripple_pct        the same as a percentage of the mean voltage
charge_rate_pct_hour  percent per hour; 0.0 is a measurement, null is "not yet known"
minutes_to_full   minutes until full while charging, otherwise null
charge_stalled    true when charging on mains under load and not moving
charge_rate_cross_run  true when the rate was measured across two runs
capacity_lost_wh  watt hours lost against design capacity
capacity_cost     that loss priced at WATTPULSE_CAPACITY_COST_MILLI_PER_WH
throttle_reason   why the clock is held down, or empty
load_avg          the machine's one minute load average
load_under_test   the load average during the test
load_cpus         workers the load test ran
load_cpus_total   cores the machine has
load_cpus_reserved  cores deliberately left alone
load_avg_before   load average read just before the test
load_running_max  highest runnable count seen during the test
load_contaminated true when the machine was already busy before the test
load_sustained    true when the load held for the whole test
floor_breach_since  when the floor breach began
last_event        the cause label of the latest alert
samples           total readings
samples_idle      readings taken without a load test
samples_load      readings taken while the load test ran
stressed          true while the load test is running
events_total      kernel events captured
ev_*              counts per event category
adapter_w         adapter rating in watts where the driver publishes it
on_battery        true while a UPS is carrying the load
reader context    every key the readers contributed, prefixed by reader name:
                  nut_ups_on_battery, nut_ups_runtime_s,
                  vcgencmd_under_voltage_now, vcgencmd_under_voltage_seen,
                  vcgencmd_throttle_reason_now,
                  hwmon_rail_in0_uv, hwmon_rail_label,
                  cpufreq_cpu_governor, cpufreq_cpu_ceiling_khz and so on
```

## Where sinks are searched

1. `--plugin-dir DIR`, if given
2. `plugins/` next to `wattpulse.sh`
3. `~/.config/wattpulse/plugins`

An earlier match wins. A file may be named `name` or `name.sh`, and must be executable. Because
`--plugin-dir` is searched first, you can shadow a bundled sink with your own version without
touching the repository.

## Shared helpers

Source `lib/common.sh` to get the common parts. It is a library, not a sink.

### Values that change the shape of a message

Three helpers, for the three places a value ends up in the *structure* of a message
rather than in its content. `wp_json_escape` is for a JSON string body; these are
for everything else, and using the wrong one is a silent corruption rather than a
visible error:

| Helper | For | Replaces |
| :--- | :--- | :--- |
| `wp_tag_value` | An InfluxDB line protocol tag | control characters, space, `,`, `=`, `#`, `+` |
| `wp_topic_segment` | One level of an MQTT topic | the above, plus `/` |
| `wp_url_segment` | One component of a URL path | the above, plus `%`, `?`, `#`, `/` |

A newline is the case that matters most. In an InfluxDB tag value it splits one
record into two, both of which are then written, and nothing reports a problem.
`tests/sinks/run-sink-tests.sh` runs every sink against a payload whose hostname
carries all of these and checks the result, which is why the helper exists rather
than three substitutions written per sink.

| Helper | Purpose |
| :--- | :--- |
| `wp_require VAR...` | Exit 78 naming every unset variable |
| `wp_need_cmd CMD...` | Exit 69 when a command is not installed |
| `wp_field FILE KEY` | Read one flat JSON value, no jq needed |
| `wp_summary_line FILE` | One line of human text for chat sinks |
| `wp_severity_title EVENT` | Title text for an event |
| `wp_tags_from_verdict VERDICT` | Emoji tag for ntfy and friends |
| `wp_post_json URL FILE [AUTH] [curl args...]` | POST the payload as JSON |
| `wp_get URL [curl args...]` | GET, for ping style sinks |
| `wp_json_escape STRING` | Escape a string for a JSON body |

`WATTPULSE_CURL_OPTS` is applied to every request, one option per line, for proxies and self signed
certificates.

## A minimal sink

```bash
#!/usr/bin/env bash
# WattPulse sink: post a one line summary to a chat webhook.
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/../lib/common.sh"

case "${1:-}" in
    --describe) printf 'session_start threshold_breach fault recovered session_end\n'; exit 0 ;;
    --check) wp_require MY_CHAT_URL ;;
esac

wp_require MY_CHAT_URL
payload=${2:?payload path missing}

body=$(printf '{"text":"%s"}' "$(wp_json_escape "$(wp_summary_line "$payload")")")
tmp=$(mktemp) || wp_die "cannot create a temporary file"
trap 'rm -f "$tmp"' EXIT
printf '%s' "$body" > "$tmp"

wp_post_json "$MY_CHAT_URL" "$tmp"
```

Test it without hardware:

```bash
mkdir -p /tmp/sinks
cp mysink /tmp/sinks/ && chmod +x /tmp/sinks/mysink
MY_CHAT_URL=https://example.invalid/hook \
  ./wattpulse.sh --once --plugin-dir /tmp/sinks --plugins mysink
```

## Home Assistant over MQTT

The `mqtt` sink publishes discovery configuration by default, so each host appears
as one device with a sensor per measurement and no YAML. Set
`WATTPULSE_MQTT_DISCOVER=0` for a plain MQTT setup.

What it publishes, per host:

| Entity | Type | Field |
| :--- | :--- | :--- |
| Supply voltage | sensor, V | `state_voltage` |
| Sag | sensor, % | `state_sag` |
| Sag under load | sensor, % | `state_sag_loaded`, sent only after a load test sample |
| Battery capacity | sensor, % | `state_health` |
| Charge cycles | sensor | `state_cycles` |
| Power draw | sensor, W | `state_power` |
| Charge | sensor, % | `state_charge` |
| Power events | sensor | `state_events` |
| Adapter rating | sensor, W | `state_adapter`, only when the driver publishes it |
| Power problem | binary sensor | `state_problem` |
| Verdict | enum sensor | `state`, one of healthy, brownout, intermittent, unknown |
| Last event | sensor | `state_reason` |

Topics:

```
<topic>/state         one JSON object with every value, retained
<topic>/verdict       one word, the verdict, for a shell script or ESPHome
<topic>/event         the event name
<topic>/payload       the full payload, as one line of JSON
<topic>/availability  online
```

Availability does not detect a stopped machine. The sink registers an `offline`
last will, but `mosquitto_pub` disconnects cleanly after each message, and a will is
only delivered on an unclean disconnect, so a machine that stops reporting keeps
its last value and stays `online`. A frozen sensor reads as healthy, which is the
failure mode that matters, so watch for missing updates instead. How is in
[HOMEASSISTANT.md](HOMEASSISTANT.md#a-machine-that-stopped-reporting).

Use cases, setup, automations and the ready made Home Assistant content (a Lovelace
card, a notification blueprint and an energy dashboard template) are in
[HOMEASSISTANT.md](HOMEASSISTANT.md).

## Verifying a sink

```bash
./wattpulse.sh --test-sink mqtt
```

Runs the sink's `--check`, prints what it subscribes to, then sends a synthetic
`threshold_breach` fault through it and reports delivery. Worth doing once per sink
at setup, and again after changing an endpoint or a credential, because a sink
that has never delivered is a sink that has never worked.

## Running it as a service

WattPulse is a foreground tool and exits with a verdict. For a long lived push into a time series
database, or a periodic under-load check, use the shipped systemd units rather than writing one from
scratch:

- `wattpulse.service` samples continuously, writes JSONL and the Prometheus text file, and pushes to the
  `influxdb` sink named on its command line.
- `wattpulse-metrics.service` writes only the Prometheus text file, with no journal and no history.
- `wattpulse-check.timer` runs the under-load diagnosis weekly, which is the only way to get a loaded
  sag from a quiet background host.

The full guide, including install commands, privileges, log rotation, a custom unit and failure modes,
is in [SERVICE.md](SERVICE.md). The short version is in the
[README](../README.md#running-it-in-the-background).

Keep credentials in `/etc/wattpulse.conf` with mode 0600, which the units read through
`WATTPULSE_CONFIG`, and not in the unit file, which is world readable.