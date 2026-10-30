# Release history

This page keeps the release-by-release notes that used to sit in the README. They
are here so the README can stay a guide to using the tool. The formal, dated record
is in [../CHANGELOG.md](../CHANGELOG.md), and the current behaviour is described in
the [README](../README.md).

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

The full history is in [CHANGELOG.md](../CHANGELOG.md).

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
  [HOMEASSISTANT.md](HOMEASSISTANT.md) for use cases and automations.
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
