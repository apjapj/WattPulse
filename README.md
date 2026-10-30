```
__        __    _   _   ____        _
\ \      / /_ _| |_| |_|  _ \ _   _| |___  ___
 \ \ /\ / / _` | __| __| |_) | | | | / __|/ _ \
  \ V  V / (_| | |_| |_|  __/| |_| | \__ \  __/
   \_/\_/ \__,_|\__|\__|_|    \__,_|_|___/\___|
_____/\______/\/\_____/\_______/\/\/\___________/\_____
  trust your budget power supply   v4.11.0
```

WattPulse is a power diagnostic for Linux laptops, single board computers, desktops and UPS-backed
machines. It samples the supply, separates sag under load from sag at rest, reads the battery's wear,
charge rate and the CPU's throttle state, and ends every session with a verdict (`HEALTHY`,
`INTERMITTENT` or `BROWNOUT`), a cause, and an exit code a monitoring check can act on. It is pure bash
with no `bc`, and it reports to InfluxDB, Prometheus, Home Assistant, MQTT, ntfy, Slack, Discord and more.

Current version: **v4.11.0**

## Historical origins

WattPulse was born out of necessity rather than surplus. The software was created because its author, not
being a millionaire, frequently relied on used or budget power supplies sourced from secondary markets.

While these "bargain" adapters often work, they frequently exhibit erratic behavior: random screen
dimming, unexpected CPU throttling, or rhythmic power cycling. WattPulse provides the transparency needed
to trust your budget gear and make sure your "cheap" supply is not a liability to your logic board.

## What changed since 4.3

- **Verdict causes alert** (4.5). `sag`, `adapter_undersized`, `ripple`, `charge_stalled`,
  `pd_flapping` and `mains_unstable` send a `threshold_breach` when they begin and `recovered` when they
  clear, with a cooldown per cause so one fault cannot silence another. `capacity` deliberately does not
  alert: a worn pack is a purchase decision, not a page.
- **Four more alert rules, two more metrics and eight more Grafana panels** for the 4.3 measurements.
- **The load test leaves a core free** (4.7). It no longer competes with whatever the machine was already
  doing, and the payload reports `load_cpus`, `load_cpus_total`, `load_cpus_reserved`, `load_running_max`,
  `load_avg_before` and `load_contaminated`. `WATTPULSE_LOAD_CPUS` overrides it.
- **`--track-charge`** (4.8) lets `--once` publish a charge rate by remembering the last reading.
- **`--compare` says when it does not know** (4.6): it shows the spread inside each group and reports "not
  enough to tell" instead of a conclusion it has not earned.
- **Every sink is tested for real** (4.10), which found a Discord sink that could never have worked, and
  hostnames with delimiters in them are now escaped for InfluxDB tags, MQTT topics and URL paths.
- **The library is arranged by concern** (4.4, 4.9): `lib/core`, `readers`, `events`, `sinks`, `ui`,
  `cli`, `modes`, and the sysfs reader is seven named functions.

The full history is in [CHANGELOG.md](CHANGELOG.md).

## What 4.3 added

v4.2 made the Prometheus output correct and the sag number trustworthy. v4.3
answers the questions a sag number cannot: why the clocks moved, what the pack is
doing, what the wear costs, and whether the dock makes a difference.

- **Throttle attribution.** A cpufreq and thermal reader reports the clock
  ceiling the scaling driver is allowing, the hardware ceiling above it, the
  governor, the energy performance preference, the firmware's own turbo switch,
  and the core and package throttle counters with a delta per interval. A sag
  reading next to a capped clock says the throttling is the cause of it, and
  `no_turbo` being set says the cap was deliberate, which is not a fault.
- **USB-C renegotiation.** A USB source whose voltage moves by more than 20 mV is
  renegotiating, and a cable or charger end that cannot hold the link does it
  repeatedly. Counted, and named as `pd_flapping`.
- **Charge rate and time to full**, read from `energy_now` rather than from the
  reported percentage, which drivers update in whole percent and which is far too
  coarse to time anything with. A rate of zero is published as `0.0`, not as null,
  because a rate of zero with a good adapter is the finding.
  `--track-charge` remembers the last reading in a one line file, so a later `--once`
  can publish a rate. Without it the figure is always absent in exactly the mode used
  for a quick check. A reading from another pack or one that has gone stale is ignored,
  and a rate measured across two runs never claims a stall, because the gap between
  them includes whatever the machine was doing.
- **Charge stall detection.** On mains, charging, under load, and the charge state
  not moving for several samples is a pack that will not take a charge. Outside a
  load test nothing is claimed, because a slow charge on an idle laptop is normal.
- **What the wear costs.** Lost capacity in watt hours, and the money, from a
  configurable price per watt hour. A percentage is abstract; 24 Wh of an 87 Wh
  pack is a number someone budgets with.
- **Labelled A/B history.** `--tag` labels a session, `--compare A,B` puts the two
  sets of rows side by side, and `--list-tags` shows what labels exist. WattPulse
  never switches anything off to run an experiment: the labels record what you did,
  and the comparison reads them.

  The comparison is built to be able to say it does not know. It shows the spread
  inside each group, not just the medians, and only calls a difference real when
  the gap between the groups is wider than the movement within a group on its own.
  Two months of sessions can easily show a three point gap that is just weather, and
  a tool that reported it as a dock would cost somebody a cable they did not need to
  replace. One session per label is reported as not enough to tell, rather than as
  the answer.

## What v4.1 adds

v4 made the tool explain itself and clean up after itself. v4.1 widens what it can
read and gives it somewhere to report:

- **A reader layer.** Every source of truth is a file in `lib/readers/` with two
  functions. Supporting new hardware means dropping a file in; nothing else
  changes. Readers for sysfs, upower, Raspberry Pi `vcgencmd` throttle flags, NUT
  and apcupsd UPS state, and motherboard rails through hwmon.
- **Machines that publish no rail.** A Pi on a plain USB supply has no voltage to
  read, so the firmware's own under-voltage flag becomes the signal, and it is
  reported as a fault rather than as "nothing to measure".
- **A desktop without a battery.** hwmon rails, with the driver's own critical
  limit as the floor, which is what spots a PSU that is dying before it browns the
  machine out.
- **UPS support**, including "on battery" as a verdict cause: a flapping mains
  line is the home lab version of a bad adapter.
- **Charger adequacy**, the everyday laptop finding: on mains, under load, and
  still discharging means the adapter cannot supply what the machine asks for.
- **Prometheus without a server.** `--metrics` writes exposition text for the
  node_exporter textfile collector, with real `# HELP` and `# TYPE` lines so
  `rate()` works on the event counter. The Pushgateway is awkward for live gauges;
  this is the idiomatic alternative and needs no port. Unit, alert rules and a
  scrape config are in `packaging/node_exporter/`.
- **Rail noise, not just the average.** Ripple is the standard deviation of the
  readings, which is what a supply with drying capacitors shows while its average
  voltage still looks correct. A new verdict cause, `ripple`.
- **A sag number that says what load it was measured at.** A stress test that gets
  thermally throttled part way through applies less load at the end, so a rail that
  sagged early and recovered flatters itself. The load average is recorded with every
  reading, and the summary says when a load was not sustained.
- **What the load test applied, beside what the machine was doing.** These are
  different numbers and conflating them is how a busy box gets mistaken for a bad
  supply. The test leaves a core free rather than saturating the machine being
  diagnosed, publishes how many workers it asked for, reads an instantaneous runnable
  count because the one minute average barely moves during a thirty second test, and
  flags `load_contaminated` when the machine was already busy before the test began.
- **Home Assistant discovery over MQTT**, no YAML, one device per host. See
  [docs/HOMEASSISTANT.md](docs/HOMEASSISTANT.md) for use cases and automations.
- **History and drift.** One row a day, and a report that says "this adapter is
  2.4% worse than it was a month ago", which is the only way to see a capacitor
  dying slowly.
- **`--explain`**, **`--test-sink`**, **`--probe`** and packaging.

## What v4 added over v3

v3 could tell you that something looked wrong. v4 tells you what is wrong, says how sure it is, tells your
monitoring stack, and cleans up after itself on the way out.

- **Load isolated sag.** Idle samples and samples taken under load are tracked separately, so a rail that
  only collapses when the CPU is busy is no longer confused with one that is simply low.
- **Battery capacity.** Full charge measured against the design capacity, with a cycle count where the
  driver exposes one. Worn cells produce exactly the sag that a bad adapter would produce, so the tool no
  longer blames the adapter.
- **An absolute critical floor**, taken from `voltage_min` when the driver publishes one (USB-C PD sources
  do) and otherwise derived as a configurable ratio of nominal.
- **A verdict engine.** Every session ends with `HEALTHY`, `INTERMITTENT` or `BROWNOUT`, and an exit code
  that a monitoring check can act on.
- **Sinks for external systems.** InfluxDB, Prometheus Pushgateway, Home Assistant, MQTT, ntfy, Slack,
  Discord, Healthchecks.io, Uptime Kuma, a generic webhook, and any command you like.
- **Machine readable output.** One JSON reading with `--once`, a JSONL stream with `--jsonl`, a JSON report
  with `--report`, and plain log lines when stdout is not a terminal.
- **It stops what it starts.** The load test, the journal follower and the screen saver changes are all
  undone on every exit path, including `SIGHUP`, `SIGTERM` and errors.
- **No `bc`.** Sampling is pure bash integer arithmetic on micro-units, so a tick forks nothing and cannot
  silently turn a fault into a healthy verdict when a package is missing.
- **`--doctor` and `--selftest`** for first run checks and CI.

## Diagnostic model

The checks below run in a fixed order of severity, and the first that applies sets the verdict and its
cause. They are summarised here; the full list of causes is under [Exit codes](#exit-codes).

1. **Voltage sag.** The drop under load relative to the idle rail. Sag at or above
   `WATTPULSE_SAG_WARN_PCT` (15% by default) is a brownout: the adapter or the cells cannot hold their
   voltage under load. Only a session that took a sample under load can be judged this way; without one
   the figure is reported as not measured and no sag verdict is made.
2. **Connection events.** When sag stays low but the kernel logs power state changes while all OS idle
   dimming is suspended, the fault is physical: dirty or bent connector pins, a cracked cable, or a
   failing DC port.
3. **Capacity.** Measured full charge against design capacity below `WATTPULSE_HEALTH_WARN_PCT` (80%)
   points at the cells rather than the adapter.
4. **Critical floor.** Voltage under the absolute floor of the rail is a fault regardless of percentage,
   which is what the Raspberry Pi under-voltage detector reports.
5. **The charger and the pack.** An adapter that cannot keep up (still discharging on mains under load, or
   drawing more than it is rated for), a pack that will not take a charge, and a USB-C source that keeps
   renegotiating are each reported by name rather than as a generic brownout.
6. **Rail noise.** Ripple above `WATTPULSE_RIPPLE_WARN_PCT` of the mean voltage, which is what a supply with
   drying capacitors shows while its average still looks fine.

## Installation

Prerequisites: `bash` 4.4 or newer. `bc` is no longer needed. Optional pieces are used when present:
`upower` as a fallback reader, `stress-ng` for the load test, `curl` and `jq` for the sinks, `xset` and
`gsettings` for idle dimming, `mosquitto_pub` for MQTT, `upsc` or `apcaccess` for a UPS, and
`vcgencmd` on a Raspberry Pi.

Ubuntu, Linux Mint, Debian:

```bash
sudo apt update && sudo apt install upower stress-ng curl x11-xserver-utils
```

Fedora:

```bash
sudo dnf install upower stress-ng curl xorg-x11-server-utils
```

Then clone and run:

```bash
git clone https://github.com/apjapj/WattPulse.git
cd WattPulse
./wattpulse.sh --doctor
```

`make install` puts the tool, its libraries, the man page and the shell completion under `PREFIX` (default
`/usr/local`), and `make install-units` adds the systemd units. `make help` lists every target.

## Usage

Live dashboard:

```bash
./wattpulse.sh
```

Hands-off timed diagnostic with a load test (the "clean room" test):

```bash
./wattpulse.sh -s -t 60
```

One reading as JSON, for cron or a health check:

```bash
./wattpulse.sh --once
```

Headless, one JSON object per sample, forever, with sag pushed to InfluxDB:

```bash
./wattpulse.sh --quiet --jsonl /var/log/wattpulse.jsonl --plugins influxdb
```

### Sample output

The banner above is shown by `--help` and `--doctor`, and a compact version heads the live dashboard.
The outputs below were captured from the fixture trees in `tests/fixtures`, so you can reproduce each one
on any machine without hardware by setting `WATTPULSE_SYSFS_ROOT`.

A single reading (`--once`), here from a worn MacBook battery. The verdict is in the same object:

```bash
WATTPULSE_SYSFS_ROOT=tests/fixtures/macbook/power_supply ./wattpulse.sh --once | jq '{verdict, verdict_reason, voltage_v, health_pct, cycles}'
```

```json
{
  "verdict": "BROWNOUT",
  "verdict_reason": "battery capacity degraded to 71.92% of design",
  "voltage_v": 12.600,
  "health_pct": 71.92,
  "cycles": 412
}
```

The live dashboard on a healthy machine, redrawn every interval:

```
==========================================================================
             _/\/\_/\_ WattPulse v4.11.0  DIAGNOSTIC DASHBOARD
  STATUS:  [TIMED RUN 0s remaining]  elapsed 0:00:03  samples 4  every 1s
==========================================================================
SUPPLY:        BAT0 (sysfs)
POWER STATE:   Discharging  (on AC)
VOLTAGE:       12.60V   min 12.60V   max 12.60V
NOMINAL:       12.60V (sysfs:voltage_max_design)   critical floor 10.80V
CHARGE:        84%   min 84%   max 84%
CURRENT:       0.920A   draw 11.592W
HEALTH:        93.56% of design   cycles 412
SAG:           total 0.00%   idle 0.00%   under load n/a
SAMPLES:       idle 4   under load 0
--------------------------------------------------------------------------
  POWER EVENTS (0):  under-voltage 0   connection 0   acpi 0   throttling 0   thermal 0
  none yet (watching the journal for ACPI, power and thermal events)
==========================================================================
  [ ok ] HEALTHY: voltage held within 0.00% across 4 samples
==========================================================================
```

A Raspberry Pi whose rail sits under the 4.63V floor, headless (`--quiet`). Note the exit code:

```bash
./wattpulse.sh --quiet -t 2 -i 1; echo "exit=$?"
```

```
2026-10-04T15:57:00Z host=pi4 sample volt=4.60V charge=n/a sag_total=0.00% sag_loaded=n/a state=unknown verdict=BROWNOUT events=0
2026-10-04T15:57:01Z host=pi4 sample volt=4.60V charge=n/a sag_total=0.00% sag_loaded=n/a state=unknown verdict=BROWNOUT events=0

==========================================================================
                        SESSION SUMMARY & ANALYSIS
==========================================================================
  SESSION:         timed run, 2s
  SAMPLES:         2 (idle 2, under load 0)

  VOLTAGE:         min 4.60V      max 4.60V
  REFERENCE:       nominal 5.00V    critical floor 4.63V    (sysfs:voltage_max)
  CURRENT:         1.180A     draw 5.428W
  SAG:             total 0.00%   idle 0.00%   under load n/a

  --- ANALYSIS ---
  [!] DIAGNOSIS: BROWNOUT / CAPACITY ISSUE
      voltage fell below the critical floor of 4.63V
      The rail went below its own limit, which the firmware or the Pi
      under-voltage detector also considers a fault. Fix the supply or
      the cable before suspecting the board.

--------------------------------------------------------------------------
  POWER EVENTS: 0 total
==========================================================================
exit=1
```

### Recipes

Check a supply with a 60 second load test and keep the evidence. Exit code 1 or 2 means a fault:

```bash
./wattpulse.sh -s -t 60 -l -o report.json && echo "supply is fine"
jq '{verdict, sag_idle_pct, sag_loaded_pct, floor_breach}' report.json
```

A nightly cron check that pushes to ntfy at session start, on any fault or breach, and at session end
(the end message carries the verdict, so it doubles as a heartbeat):

```
0 3 * * *  /opt/WattPulse/wattpulse.sh --quiet -t 120 -s --plugins ntfy -c /etc/wattpulse.conf >/dev/null
```

Use it as a Nagios or Icinga style check, since the exit code is the verdict:

```bash
./wattpulse.sh --once >/dev/null; case $? in 0) echo OK;; 1) echo CRITICAL;; 2) echo WARNING;; *) echo UNKNOWN;; esac
```

Watch which sinks are ready before you rely on them:

```bash
./wattpulse.sh --list-plugins
./wattpulse.sh --doctor
```

### Options

| Option | Meaning |
| :--- | :--- |
| `-h, --help` | Help menu with the voltage reference table and exit codes |
| `-v, --version` | Print the version |
| `-c, --config FILE` | Load settings from FILE |
| `-i, --interval SEC` | Sampling interval, 1 to 3600 seconds (default 2) |
| `-t, --timer SEC` | Run for SEC seconds then print the summary. 0 runs until interrupted |
| `-s, --stress` | Run a CPU load test during the session |
| `--stress-secs SEC` | Load test duration (default 30) |
| `--once` | Take a single reading, print JSON, exit |
| `--no-journal` | Do not follow the system journal |
| `--no-dim` | Do not suspend OS idle dimming or blanking |
| `--metrics FILE` | Write Prometheus text for the node_exporter textfile collector |
| `--history` | Append one row a day to the health history. Implies `--track-charge` |
| `--track-charge` | Remember the last charge reading so a later `--once` can publish a charge rate |
| `--no-history` | Never write history |
| `--tag NAME` | Label this session's history row, for example `dock` or `undock` |
| `--report-history` | Print the history table, sparklines and drift |
| `--compare A,B` | With `--report-history`, compare history medians between two labels |
| `--list-tags` | List the labels present in the history, with their row counts |
| `--days N` | Window for `--report-history` and `--compare` (default 90) |
| `--explain` | Plain English verdict with steps to take |
| `--probe` | Hardware profile as JSON, for comparing a fleet (same as `--doctor --json`) |
| `--test-sink NAME` | Send a synthetic fault to one sink and report delivery |
| `-l, --log-file` | Save a timestamped text log of the session |
| `-o, --report FILE` | Write a JSON report at the end ("-" for stdout) |
| `--jsonl FILE` | Stream one JSON object per sample ("-" for stdout) |
| `--quiet` | Log lines only, no dashboard |
| `--no-color` | Disable ANSI colour (also honours `NO_COLOR`) |
| `--plugins "A B"` | Enable sinks by name |
| `--plugin-dir DIR` | Extra directory searched for sinks |
| `--no-plugins` | Ignore sinks from the config file and the environment |
| `--list-plugins` | List sinks with their event subscriptions and readiness |
| `--doctor` | Report hardware, readers, tools, config and sink status |
| `-j, --json` | With `--doctor`, print the report as JSON |
| `--selftest` | Run internal arithmetic and parsing checks |

### Exit codes

| Code | Meaning |
| :--- | :--- |
| 0 | Healthy, no fault detected |
| 1 | Fault: brownout, critical floor breach, degraded capacity, undersized adapter, stalled charge, rail noise, or unstable mains |
| 2 | Intermittent connection or handshake, or a USB-C source that keeps renegotiating, with stable voltage |
| 3 | Usage error, invalid configuration, or no data captured |

The verdict carries a cause, which is what `--explain` and the `verdict_cause`
field report:

| Cause | Meaning |
| :--- | :--- |
| `sag` | The rail holds at rest and collapses under load |
| `adapter_undersized` | On mains, under load, and still discharging |
| `capacity` | Cells worn against design capacity |
| `floor` | Below the rail's own critical limit |
| `ripple` | The rail is noisy while its average looks correct |
| `charge_stalled` | On mains, charging, under load, and the charge state is not moving |
| `pd_flapping` | A USB-C source renegotiated its voltage repeatedly with the rail otherwise steady |
| `undervoltage_flag` | The firmware reports under-voltage, no rail to compare |
| `mains_unstable` | A UPS is on battery, so the input is not holding |
| `connection` | Power state changed with the voltage steady |

Causes alert as well as set the exit code, except `capacity`, which is a purchase decision and not a page.
The exit code reflects the verdict even when the session ends with Ctrl-C, so a scheduled check does not
need to parse the summary.

## Monitoring integrations

Sinks live in `plugins/` and are enabled by name:

```bash
./wattpulse.sh -s -t 120 --plugins influxdb ntfy
```

| Sink | Sends to | Required settings |
| :--- | :--- | :--- |
| `influxdb` | InfluxDB 2.x, line protocol, for Grafana and friends | `WATTPULSE_INFLUXDB_URL`, `WATTPULSE_INFLUXDB_TOKEN` |
| `pushgateway` | Prometheus Pushgateway, the shortest path to a Grafana panel | `WATTPULSE_PUSHGATEWAY_URL` |
| `homeassistant` | Home Assistant state API, usable as a binary sensor | `WATTPULSE_HOMEASSISTANT_URL`, `WATTPULSE_HOMEASSISTANT_TOKEN` |
| `ntfy` | ntfy.sh or your own ntfy server | `WATTPULSE_NTFY_TOPIC` |
| `slack`, `discord` | Chat notifications on a fault | `WATTPULSE_SLACK_WEBHOOK` or `WATTPULSE_DISCORD_WEBHOOK` |
| `mqtt` | Any MQTT broker, with Home Assistant auto-discovery on by default | `WATTPULSE_MQTT_HOST` |
| `healthchecks` | Healthchecks.io ping, for uptime history | `WATTPULSE_HEALTHCHECKS_URL` |
| `uptime-kuma` | Uptime Kuma push monitor | `WATTPULSE_UPTIMEKUMA_URL` |
| `webhook` | Any HTTP endpoint, payload verbatim | `WATTPULSE_WEBHOOK_URL` |
| `command` | Anything you can run from a shell | `WATTPULSE_COMMAND` |

Copy `wattpulse.conf.example` to `wattpulse.conf`, keep credentials there rather than on the command line
(the command line is visible to every process), and set `chmod 600 wattpulse.conf`.

A minimal Grafana setup: run the Pushgateway sink with a load test (`-s`), then graph
`wattpulse_sag_loaded_pct`, `wattpulse_voltage_v` and `wattpulse_health_pct`. The loaded sag is
only published when a load test ran, so a plain run graphs the overall sag instead. Full details
on every sink, and how to write your own, are in [docs/PLUGINS.md](docs/PLUGINS.md). Home
Assistant has its own guide, with use cases and automations, in
[docs/HOMEASSISTANT.md](docs/HOMEASSISTANT.md).

### JSON fields

Every sink, `--jsonl` line and `--report` file share one flat payload:

```
schema, event, ts, epoch, host, version, verdict, verdict_exit, verdict_reason, verdict_cause,
duration_s,
supply, source, state, on_ac, voltage_v, voltage_min_v, voltage_max_v, voltage_nominal_v,
voltage_floor_v, floor_breach, floor_breach_since, last_event,
charge_pct, charge_min_pct, charge_max_pct, current_a, power_w, health_pct, cycles,
charge_rate_pct_hour, minutes_to_full, charge_stalled,
capacity_lost_wh, capacity_cost, throttle_reason,
sag_pct, ripple_mv, ripple_pct,
load_avg, load_under_test, load_cpus, load_cpus_total, load_cpus_reserved, load_avg_before,
load_running_max, load_contaminated, charge_rate_cross_run, load_sustained,
sag_loaded_pct, sag_idle_pct,
samples, samples_idle, samples_load, stressed,
adapter_w, on_battery,
events_total, ev_undervoltage, ev_connection, ev_acpi, ev_throttling, ev_thermal,
ev_power, ev_battery, ev_other
```

Readers add their own context keys between `stressed` and `adapter_w`, prefixed with the reader name, for
example `cpufreq_cpu_governor`, `nut_ups_on_battery` or `vcgencmd_under_voltage_now`. Numbers are real JSON
numbers and anything a machine cannot report is `null`.

Events are `session_start`, `sample`, `threshold_breach`, `fault`, `recovered` and `session_end`. Each
verdict cause that alerts sends its own `threshold_breach`, labelled with the cause.

## Configuration

Settings are read from, in order of increasing priority: built in defaults, the config file, the
environment, the command line. The config file is shell, so every key is also an environment variable.
The file is looked for at `./wattpulse.conf`, then the script directory, then
`~/.config/wattpulse/config`.

Common keys, all documented with comments in [wattpulse.conf.example](wattpulse.conf.example):

| Key | Default | Purpose |
| :--- | :--- | :--- |
| `WATTPULSE_INTERVAL` | 2 | Seconds between readings |
| `WATTPULSE_SAG_WARN_PCT` | 15.0 | Load sag treated as a brownout |
| `WATTPULSE_SAG_INFO_PCT` | 5.0 | Sag considered stable |
| `WATTPULSE_FLOOR_RATIO` | 0.90 | Critical floor as a fraction of nominal |
| `WATTPULSE_NOMINAL_V` | auto | Force the nominal voltage, in volts |
| `WATTPULSE_HEALTH_WARN_PCT` | 80 | Capacity below this is a fault |
| `WATTPULSE_RIPPLE_WARN_PCT` | 3.0 | Rail noise, as a percentage of the mean voltage, treated as a fault |
| `WATTPULSE_LOAD_CPUS` | 0 (auto) | Workers the load test uses. 0 leaves one core free |
| `WATTPULSE_CHARGE_STALL_SAMPLES` | 3 | Samples with the charge not moving before a stall is called |
| `WATTPULSE_PD_FLAP_MAX` | 4 | USB-C renegotiations before the link is called unstable |
| `WATTPULSE_CAPACITY_COST_MILLI_PER_WH` | 350 | Price of a replacement watt hour, in thousandths. 0 hides the money figure |
| `WATTPULSE_ALERT_COOLDOWN` | 900 | Seconds before the same cause may alert again |
| `WATTPULSE_READER_ORDER` | directory order | Force which reader is tried first, for example `nut sysfs` |
| `WATTPULSE_JOURNAL_FILTER` | see example | Words that select kernel power events |
| `WATTPULSE_PLUGINS` | empty | Sinks to enable |
| `WATTPULSE_PLUGIN_TIMEOUT` | 5 | Seconds a sink may take before it is killed |
| `WATTPULSE_PLUGIN_LOG` | `/tmp/wattpulse_plugins.log` | Sink stderr and errors |

Full reference: [docs/CONFIGURATION.md](docs/CONFIGURATION.md).

## Reference tables

### Voltage floor

| Model | Healthy range | Critical floor | Recommended |
| :--- | :--- | :--- | :--- |
| MBP 15" (2015) | 12.0V to 12.6V | 10.8V | 85W MagSafe 2 |
| MBP 13" (2015) | 11.5V to 12.1V | 10.5V | 60W MagSafe 2 |
| MBA 13" (2015) | 8.0V to 8.6V | 7.2V | 45W MagSafe 2 |
| Raspberry Pi 4 and 5 | 5.0V | 4.63V | 3.0A USB-C PD |

On a Pi, power problems are usually about quality rather than quantity:

- **Under-voltage** is triggered below 4.63V. WattPulse counts those kernel events in the summary.
- **The cable trap:** low quality USB cables have high resistance. A 3A brick is useless if a thin cable
  causes a large sag under load.
- **Peripheral load:** if adding a USB drive makes the minimum voltage sag by more than 0.2V, the supply is
  insufficient for the current configuration.

### Sensors

Readings come from sysfs, which costs one `read()` per attribute and cannot block on D-Bus. When a driver
publishes nothing in sysfs, `upower` is used instead, which is what makes this work on a T2 Mac running
Linux. Attributes used, in order of preference:

| Reading | Source |
| :--- | :--- |
| Voltage | sysfs `voltage_now`, else hwmon rail, else `upower` |
| Charge | sysfs `capacity` |
| Current and power | `current_now`, else `power_now`, else voltage times current |
| Capacity health | `energy_full` over `energy_full_design`, else the `charge_` pair |
| Nominal voltage | `voltage_max_design`, `voltage_max`, `voltage_min_design`, hwmon `inN_max`, else config |
| Critical floor | `voltage_min`, else hwmon `inN_crit`, else `WATTPULSE_FLOOR_RATIO` of nominal |
| Mains presence | `online` on any non-battery supply |
| Adapter rating | `voltage_max` times `current_max` |
| Charge limit | `charge_control_end_threshold`, reported and never written |
| Cycles | `cycle_count` |
| Throttle flags | `vcgencmd get_throttled`, on a Raspberry Pi |
| Clock ceiling, governor, turbo, throttle counters | cpufreq and thermal sysfs, plus RAPL package power. Context only |
| UPS state | `upsc` or `apcaccess`: input voltage, load, runtime, on-battery |
| Motherboard rails | hwmon `inN_input` with `inN_max` and `inN_crit` |

Any attribute missing from a sysfs file is looked up in that supply's `uevent`, which is what drivers
such as the USB-C PD source on a Pi 4 or 5 use. Every other source of truth is a reader in
`lib/readers/`; see [docs/READERS.md](docs/READERS.md) for the contract.

## Hardware troubleshooting

If WattPulse reports an intermittent connection:

- **The toothpick trick:** magnetic ports such as MagSafe attract metallic dust. Clean the corners of the
  port with a wooden toothpick.
- **Pin inspection:** every gold pin on the charger should spring back freely. Blackened pins mean carbon
  from arcing, and should be cleaned with 90% isopropyl alcohol.

If WattPulse reports a brownout:

- Test with a known good adapter before suspecting the board.
- Compare `health_pct` with the design capacity. Below 80% the cells are part of the problem.
- For a Pi, move to a shorter or thicker cable and a 3A supply before anything else.

## Development

Layout: `wattpulse.sh` is the entry point and sources everything else. The library is split by concern,
and the directory names are the concern:

| Directory | Holds |
| :--- | :--- |
| `lib/core/` | Configuration defaults, every runtime global, and the measurement and verdict code |
| `lib/readers/` | One file per source of truth, behind one contract |
| `lib/events/` | Journal capture, and the payload it produces |
| `lib/sinks/` | Where a payload goes: plugin sinks, the node_exporter textfile, JSONL |
| `lib/ui/` | The live dashboard, the session summary, child process lifecycle |
| `lib/cli/` | Usage text and argument parsing |
| `lib/modes/` | One file per thing the tool does instead of monitor: history, compare, explain, doctor, selftest, test-sink, list-plugins |

`lib/common.sh` stays at the top of `lib/` on purpose: it is also the helper library that sinks in
`plugins/` source, so its path is part of the contract with third party sinks and cannot move.

```bash
make test          # every suite: core, readers, features, every sink, Prometheus
make lint          # shellcheck over the tool, the sinks and the tests
make check         # lint then test
./wattpulse.sh --selftest
```

Tests run against the fixture trees in `tests/fixtures` by pointing `WATTPULSE_SYSFS_ROOT` at them, so a
MacBook fixture, a Pi fixture, a mains only desktop and a sag scenario all run on any machine. The suite
also checks that the version in the script header, `CHANGELOG.md` and this README always agree.

Tests that are about elapsed time use `tests/fixtures/clock`, a `date` and a `sleep` sharing one counter,
rather than sleeping for real seconds. A charge rate is a delta between two readings and a stall is
several samples of no movement, so both used to give a different answer on a loaded machine than on an
idle one. Fixture writers key off the same counter, so a sample lands on the same tick every run.

Two structural checks exist because they catch mistakes that otherwise pass silently: no function may
end on a bare `&&` or `||` chain, because its return value then depends on which branch was taken, and
no comment may sit inside a line continuation, because a comment after a trailing backslash comments out
the rest of the command. The Prometheus suite checks that every metric named by the shipped alert rules
and the dashboard is actually exported, and the sink suite runs all eleven sinks against stub `curl` and
`mosquitto_pub` with no network.

## License

MIT License. Developed to keep Linux systems, and their budget power supplies, electrically sound.