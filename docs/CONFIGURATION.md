# Configuration

Every setting is a plain environment variable. The config file is shell and is sourced by the tool,
so the keys in the file and the names in the environment are the same strings. This document is the
reference; [wattpulse.conf.example](../wattpulse.conf.example) is the same content in copyable form
with the sink credentials included.

## Where settings come from

Lowest priority first:

1. built in defaults
2. the config file
3. the environment
4. the command line

The config file is looked for in this order, and the first one that exists wins:

1. `--config FILE`, if given
2. `$WATTPULSE_CONFIG`
3. `./wattpulse.conf`
4. the `wattpulse.conf` next to `wattpulse.sh`
5. `~/.config/wattpulse/config`

The environment outranks the file. The tool snapshots the environment before it applies any default,
so a value exported by a systemd unit or a shell profile is never overwritten by the file. Values
from the command line outrank both.

Keep credentials in the file or the environment, never on the command line: every process on the
machine can read the command line of every other one. Give the file mode 0600.

## Sampling

| Key | Default | Notes |
| :--- | :--- | :--- |
| `WATTPULSE_INTERVAL` | `2` | Seconds between readings. 1 to 3600 |
| `WATTPULSE_SYSFS_ROOT` | `/sys/class/power_supply` | Where supplies are discovered. Point it at a fixture tree to test |
| `WATTPULSE_TAIL_LINES` | `8` | Events kept on the dashboard, also capped by terminal height |
| `WATTPULSE_READER_ORDER` | directory order | Force the reader order, for example `nut sysfs` |
| `WATTPULSE_HWMON_ROOT` | `/sys/class/hwmon` | Where rails are discovered |
| `WATTPULSE_CPUFREQ_ROOT` | `/sys/devices/system/cpu` | Where the cpufreq reader looks for clock ceilings and throttle counters |
| `WATTPULSE_POWERCAP_ROOT` | `/sys/class/powercap` | Where the cpufreq reader looks for RAPL package power |
| `WATTPULSE_UPS` | first UPS found | Name of the UPS the `nut` reader should query |
| `WATTPULSE_READER_DIR` | `lib/readers` | Directory readers are loaded from. For testing a reader of your own |

## Thresholds

| Key | Default | Notes |
| :--- | :--- | :--- |
| `WATTPULSE_SAG_WARN_PCT` | `15.0` | Load sag at or above this is a brownout |
| `WATTPULSE_SAG_INFO_PCT` | `5.0` | Sag below this is considered stable |
| `WATTPULSE_FLOOR_RATIO` | `0.90` | Critical floor as a fraction of nominal, so the default floor sits 10% below nominal |
| `WATTPULSE_NOMINAL_V` | auto | Force the nominal voltage in volts. Empty means ask the driver |
| `WATTPULSE_HEALTH_WARN_PCT` | `80` | Capacity below this percentage of design is a fault |
| `WATTPULSE_FLOOR_HYSTERESIS` | `2` | Consecutive samples needed to change the floor state. The first sample of a session always counts, so `--once` still calls a machine below its limit a fault |
| `WATTPULSE_ALERT_COOLDOWN` | `900` | Seconds before the same alert may fire again |
| `WATTPULSE_RIPPLE_WARN_PCT` | `3.0` | Rail noise, as a percentage of the mean voltage, treated as a fault |
| `WATTPULSE_RIPPLE_MIN_SAMPLES` | `4` | Readings needed before the noise rule can fire, so a single sample cannot judge it |
| `WATTPULSE_HISTORY` | `~/.local/state/wattpulse/history.csv` | Where the health history is kept, written only with `--history` |
| `WATTPULSE_LOAD_CPUS` | `0` (auto) | Worker threads the load test uses. 0 leaves one core free on a machine with more than one, because the box is being diagnosed and is probably running the thing you are worried about |

`WATTPULSE_SAG_INFO_PCT` is reported to dashboards and included in the dashboard, but it does not
change the verdict. The verdict uses `WATTPULSE_SAG_WARN_PCT` and the capacity and floor rules.

## Battery, and what the pack is doing

A charge percentage says how full a pack is. It does not say whether the pack is filling, whether the
charger can keep up with the machine, or what the wear has cost. Those are separate questions with
separate fixes, so they are separate settings.

| Key | Default | Notes |
| :--- | :--- | :--- |
| `WATTPULSE_CHARGE_STALL_SAMPLES` | `3` | Consecutive samples with the charge state not moving before a stall is called. Only judged under load, because an idle machine trickles by design |
| `WATTPULSE_CHARGE_STATE` | `~/.local/state/wattpulse/charge.state` | One line remembering the last charge reading, so a later `--once` can publish a rate. Empty turns it off |
| `WATTPULSE_CHARGE_RATE_MAX_AGE` | `14400` | How old that remembered reading may be, in seconds. Four hours by default: a rate measured across an unplug or across a night is not a charge rate |

### Measuring a charge rate from `--once`

A rate is a delta between two readings, and `--once` is one reading, so without this the
figure is permanently absent in the mode used for a quick check:

```bash
wattpulse --once --track-charge     # remembers this reading, no rate yet
wattpulse --once --track-charge     # publishes the rate between the two
```

`--history` implies `--track-charge`, since that consent is already given and the file
belongs beside the history file. Nothing is written otherwise, for the same reason history
is opt in.

Three rules keep the remembered reading honest. A reading belonging to a different supply
is ignored, because a rate between two packs is meaningless. A reading older than
`WATTPULSE_CHARGE_RATE_MAX_AGE` is ignored, because the gap includes whatever the machine
was doing in between. And a rate measured across two runs never raises a stall, for the same
reason: the payload reports `charge_rate_cross_run` so anything averaging these rates can
tell which kind it is looking at.

Two more settings belong to the same group:

| Key | Default | Notes |
| :--- | :--- | :--- |
| `WATTPULSE_CAPACITY_COST_MILLI_PER_WH` | `350` | Price of a replacement watt hour, in thousandths, so the default is 0.35 per watt hour. Set it to 0 to stop putting a money figure on the wear |
| `WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH` | empty | Electricity price in thousandths per kWh, so `300` means 0.300. Used by `--cost`; there is no default because a wrong tariff is worse than none |
| `WATTPULSE_CURRENCY` | empty | Label appended to `--cost` figures, for example `EUR` or `PLN`. The number itself is not locale formatted |
| `WATTPULSE_PD_FLAP_MAX` | `4` | Voltage renegotiations on a USB source before the link is called unstable |

The replacement cost and the electricity price are separate on purpose: one prices the wear in the
pack, the other prices the energy used. A number typed into the wrong key is wrong by orders of
magnitude, so neither has a shared default.

The charge rate is read from `energy_now`, or `charge_now` on drivers that publish microamp hours,
because it is an absolute amount and the reported percentage is too coarse to time anything with. A
rate of zero is a measurement, not a missing one: `charge_rate_pct_hour` is `null` until two
readings exist to compare, and `0.0` afterwards, because a rate of zero with a good adapter is the
number that identifies a pack at the end of its life.

A stall is only called when all three hold: the pack is charging, the machine is on mains, and a load
test is running. Outside a load test a slow charge is normal and saying otherwise would cry wolf on
every laptop at 20 percent battery.

Nominal voltage is resolved in this order, and the choice is reported as `voltage_nominal_v` with a
source in `--doctor`:

1. `WATTPULSE_NOMINAL_V`
2. the selected supply's `voltage_max_design`, `voltage_max`, then `voltage_min_design`
3. the first other supply's `voltage_max`, then `voltage_now`
4. nothing, in which case the floor rule is disabled and only relative sag applies

Known nominal values: 12.6V for a 15 inch MacBook Pro, 11.9V for a 13 inch MacBook Pro, 8.5V for a
MacBook Air, 5.0V for a Raspberry Pi on USB-C.

## The load behind a sag figure

A sag number is only as good as the load it was taken at, so the tool records what
the test applied next to what the machine was doing. These are different things and
conflating them is how a busy box gets mistaken for a bad supply.

Without a sample taken under load there is no loaded sag to report:
`sag_loaded_pct` is `null` in the payload, the Prometheus metric is omitted, the
displays say `n/a`, and the verdict does not judge sag at all. A load test takes one
idle reading before the load starts, which is the rail the loaded figure is measured
against.

| Field | Meaning |
| :--- | :--- |
| `load_cpus` | Workers the load test was asked to run |
| `load_cpus_total` | Cores the machine has |
| `load_cpus_reserved` | Cores deliberately left alone |
| `load_running_max` | Highest runnable process count seen during the test, from `/proc/stat` |
| `load_avg_before` | The machine's one minute load average, read just before the test started |
| `load_contaminated` | Whether the machine was already busy before the test began |

Three deliberate choices:

- **A core is left free by default.** A test that occupies every core competes with
  the work the machine was already doing, and the sag figure becomes a measurement of
  the test as much as of the supply. Set `WATTPULSE_LOAD_CPUS` to override, including
  to use every core on purpose.
- **The one minute average is not trusted alone.** It takes about a minute to respond,
  so a thirty second test barely moves it. `load_running_max` has no lag, and the
  average is kept for what it is good at: showing what the machine was doing before the
  test started.
- **Contamination is reported, not treated as a fault.** Work that was already running
  does not invalidate the session, but the sag figure does carry that demand on the
  supply. `load_contaminated` says so, the summary says so, and
  `WattPulseLoadContaminated` fires. It is informational on purpose: the right response
  is to repeat the measurement, not to go looking for a fault.

## Journal events

| Key | Default |
| :--- | :--- |
| `WATTPULSE_JOURNAL_FILTER` | `battery\|acpi\|power\|under-voltage\|voltage\|backlight\|thermal\|throttl\|over-current\|overheat` |
| `WATTPULSE_EVENT_LOG` | `/tmp/wattpulse_events.log` |
| `WATTPULSE_JOURNAL_SUDO` | `sudo` for a non root user | Set it empty when your own user journal is readable without elevation |

Reading the system journal normally needs elevation, so WattPulse runs `sudo -v` once at the start of
a session when it is not already root. On a system where your own user journal is readable without it,
set `WATTPULSE_JOURNAL_SUDO=` (empty) to skip the password prompt entirely. If elevation is not
available, event capture is disabled with a warning and the voltage analysis still runs.

The filter is a grep extended regular expression applied to `journalctl -f`. WattPulse follows the
journal as a single process and writes matching lines to `WATTPULSE_EVENT_LOG`, which is truncated at
the start of every session. Pass `--no-journal` to skip the journal entirely, for example on a machine
where `sudo` is not available. Voltage analysis does not depend on the journal.

A `threshold_breach` is rate limited per cause by `WATTPULSE_ALERT_COOLDOWN` (900 seconds by default),
so a flapping cable cannot flood a notification channel, and a second cause is never silenced by the
first. See [What alerts, and what does not](#what-alerts-and-what-does-not).

Lines are grouped into categories by content: `undervoltage`, `connection`, `throttling`, `thermal`,
`acpi`, `battery`, `power` and `other`. The counts appear in the summary and in the payload as
`ev_*` fields. Only `connection` and `undervoltage` categories affect the verdict, because those are
the two that indicate the hardware rather than the operating system.

## Idle dimming

WattPulse suspends OS idle dimming for the duration of a session, because a screen dimming on its own
would otherwise be logged as a power event and poison the diagnosis. It restores every setting it
changed on every exit path.

| Setting | What happens |
| :--- | :--- |
| MATE | `org.mate.power-manager idle-dim-ac` is read, set to false, then restored |
| X11 | the screen saver timeout is read with `xset q`, disabled, then restored |

Pass `--no-dim` to leave the desktop settings alone, for example on a shared machine where the
screensaver should keep working while a session runs.

## Sinks

| Key | Default | Notes |
| :--- | :--- | :--- |
| `WATTPULSE_MQTT_DISCOVER` | `1` | Publish Home Assistant discovery config from the `mqtt` sink |
| `WATTPULSE_MQTT_PREFIX` | `homeassistant` | Discovery topic prefix |
| `WATTPULSE_MQTT_RETAIN` | `1` | Retain state messages |
| `WATTPULSE_MQTT_EXPIRE_AFTER` | unset | Seconds of silence after which Home Assistant marks the entities unavailable |
| `WATTPULSE_UPTIMEKUMA_PING` | `1` | Report the previous push's round trip as Kuma's `ping` |
| `WATTPULSE_PLUGINS` | empty | Space or comma separated sink names, same syntax as `--plugins` |
| `WATTPULSE_PLUGIN_DIR` | empty | Searched before the bundled `plugins/` directory |
| `WATTPULSE_PLUGIN_TIMEOUT` | `5` | Seconds before a sink is killed |
| `WATTPULSE_PLUGIN_LOG` | `/tmp/wattpulse_plugins.log` | Sink stderr and failures, truncated per session |
| `WATTPULSE_HTTP_TIMEOUT` | `10` | Timeout for sinks that speak HTTP |
| `WATTPULSE_CURL_OPTS` | empty | One curl option per line, applied to every HTTP sink |

Sink credentials are listed per sink in [PLUGINS.md](PLUGINS.md) and in
[wattpulse.conf.example](../wattpulse.conf.example).

### What alerts, and what does not

A verdict cause that changes sends a `threshold_breach` to every sink that
subscribes to it, and a `recovered` when it clears. The causes that alert are
`sag`, `adapter_undersized`, `ripple`, `charge_stalled`, `pd_flapping` and
`mains_unstable`.

`capacity` deliberately does not. A pack below the wear threshold is a purchase
decision, not something to be woken up for, and alerting on it every session is
how people learn to ignore alerts. The number is in the payload and on the
dashboard; the floor and under-voltage rules alert separately, with the
hysteresis they need, so they are not counted twice.

`WATTPULSE_ALERT_COOLDOWN` applies per cause. A flapping connector does not
suppress a stalled pack, because they are different faults with different fixes.

## Comparing two labelled setups

`wattpulse --history --tag NAME` labels a session, and `--report-history --compare A,B` reads
the two groups back:

```bash
wattpulse --stress --once --history --tag dock
wattpulse --stress --once --history --tag undock
wattpulse --report-history --compare dock,undock
```

Load sag is the figure that shows a dock, so it is what the verdict is built on, and the
output is arranged to make it hard to misread:

- **The spread inside each group** is printed next to the medians, because a median on its own
  is not a comparison.
- **A difference is only called real when the gap is wider than the movement inside a group.**
  Day to day variation on a single machine is routinely larger than the effect being looked
  for, and a gap inside that range is weather.
- **Fewer than three sessions in the thinnest group is reported as not enough to tell.** The
  spread is not measurable at that size either, so there would be nothing to compare against.
- **Only loaded sessions are compared when any label has them.** The history column
  carries the overall sag when a session took no load test, so the comparison reads
  the recorded `samples_load` and leaves those rows out. The live payload does the
  opposite and publishes `sag_loaded_pct` as null, because nothing there checks
  `samples_load` before using it.
- **If only some labels recorded a load test, no comparison is made.** One group measured
  under load and the other at idle are not two points on one scale.
- **When no label recorded a load test at all**, the comparison still runs on overall sag and
  says that is what it is doing.

Nothing is switched, unplugged or cycled to produce a comparison. The labels record what you
already did; the tool only reads them.

## Output

| Key | Default | Notes |
| :--- | :--- | :--- |
| `NO_COLOR` | unset | Disables colour when set to anything, including the empty string |
| `LOG_FILE` | generated | Name for the `-l` text log, `wattpulse_YYYYmmdd_HHMMSS.log` by default |

Colour is never used when stdout is not a terminal, so logs and CI output stay plain. When stdout is
not a terminal and the dashboard is enabled, each sample is written as one log line instead.

## Exit codes

| Code | Meaning |
| :--- | :--- |
| 0 | Healthy |
| 1 | Fault: brownout, critical floor breach, degraded capacity, undersized adapter, stalled charge, rail noise, or unstable mains |
| 2 | Intermittent connection or handshake, or a USB-C source that keeps renegotiating |
| 3 | Usage error, invalid configuration, or no data captured |

The code follows the verdict even after Ctrl-C. Note that this means a session interrupted by hand
still reports the fault it had found, which is what a scheduled check wants.

## Verifying an alert path

```bash
./wattpulse.sh --test-sink ntfy
```

This checks that the sink is configured, then sends a synthetic `threshold_breach`
fault through it and reports whether it was delivered. A monitoring tool that has
never delivered a message is a monitoring tool you find out about at the worst
possible moment, so this is worth running once per sink when you set it up.

## Prometheus

Point `--metrics` at the node_exporter textfile collector directory and WattPulse
becomes a scrape target with no listener of its own:

```bash
wattpulse --quiet -t 0 -i 15 \
  --metrics /var/lib/node_exporter/textfile_collector/wattpulse.prom \
  --no-history --no-journal
```

Ready made pieces, all in `packaging/node_exporter/`:

| File | Use |
| :--- | :--- |
| `node_exporter-wattpulse.service` | The exporter, reading the textfile directory |
| `prometheus-wattpulse.yml` | The `scrape_configs` block |
| `wattpulse-alerts.yml` | Alert rules, including the staleness one |

`packaging/grafana/wattpulse.json` is a dashboard for it, with a table of supplies
sorted worst first by load sag.

### What WattPulse writes, and why it is shaped this way

Every metric carries `# HELP` and `# TYPE`, the file is mode 0644, and the write is
atomic. Those three details are not decoration:

- **Without a `# TYPE` line Prometheus treats a metric as untyped**, and `rate()`
  and `increase()` do nothing useful with an untyped series. `wattpulse_events_total`
  is the one worth computing a rate over, and it is declared as a counter with the
  `_total` suffix the naming convention requires.
- **Mode 0644, not the 0600 that `mktemp` gives you.** node_exporter runs as its own
  user and skips a file it cannot read, without logging anything useful. The metrics
  simply disappear.
- **Written to a temporary name and renamed**, so a scrape never catches half a
  document. node_exporter rejects an entire file it cannot parse, so a partial write
  is the same failure as no file at all.
- **A metric with no help or type aborts the write.** A stale file is recoverable; a
  file that silently lost half its metrics is not.

### Staleness, which node_exporter does not do for you

Current node_exporter has no age limit on textfiles. The old `--collector.textfile.max-age`
flag is gone, and what replaced it is bookkeeping rather than expiry: the exporter
publishes `node_textfile_mtime_seconds{file=...}` for every file it reads and
`node_textfile_scrape_error` when one fails.

So if WattPulse stops, the file keeps its last contents and keeps being served. A
machine that stopped being monitored looks exactly like a machine that is healthy,
which is the one failure mode worth engineering against. The rule in
`wattpulse-alerts.yml` that matters:

```yaml
- alert: WattPulseNotReporting
  expr: (node_textfile_scrape_error{file=~".*wattpulse.*"} == 1)
     or (time() - node_textfile_mtime_seconds{file=~".*wattpulse.*"} > 300)
  for: 5m
```

The same job also publishes `wattpulse_write_age_seconds`, which is always 0 because
it is written at that moment. It is not the staleness signal: the file's mtime is.

## Validating a configuration

```bash
./wattpulse.sh --doctor
```

This reports which config file was loaded, which supplies and attributes were found, the resolved
nominal voltage and floor, which tools are installed, every sink with its event subscription and
whether it is configured. Nothing is changed and nothing is sampled.

```bash
./wattpulse.sh --selftest
```

This exercises the arithmetic, the JSON assembly and the verdict rules without touching hardware.
Both are safe to run on a production machine.