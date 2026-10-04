# Changelog

All notable changes to WattPulse are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
semantic versioning.

## 4.1.0

Hardware support through a reader layer, and the monitoring pieces that were
missing: a fleet probe, a Prometheus file, MQTT discovery, and a history that
catches a dying supply before it browns out.

### Added

- Reader layer, `lib/readers/`, with a two function contract per device.
  Supporting new hardware now means dropping a file in that directory: no other
  file changes. Readers: `sysfs` and `upower` moved out of the core, plus
  `vcgencmd` (Raspberry Pi throttle and under-voltage flags), `nut` (UPS input
  voltage, load, runtime, on-battery state, and apcupsd) and `hwmon`
  (motherboard 12V and 5V rails with their published max and critical limits).
  `WATTPULSE_READER_ORDER` forces the order.
- Verdict causes beyond sag and capacity: `adapter_undersized`,
  `undervoltage_flag` for a Pi publishing no rail, and `mains_unstable` for a UPS
  on battery. Each has its own advice in the summary and in `--explain`.
- Charger adequacy: the adapter rating is read from `voltage_max` times
  `current_max` where the driver publishes both, and a machine that is on mains,
  under load, and still discharging is reported as `adapter_undersized`.
- `--metrics FILE` writes Prometheus exposition text for the node_exporter
  textfile collector, atomically, every sample. Deliberately not an HTTP listener:
  node_exporter already serves the file with staleness from its mtime, so there
  is no port and no second daemon.
- MQTT Home Assistant auto-discovery: retained discovery config turns each host
  into one device with a sensor per measurement, a `problem` binary sensor, a
  `verdict` enum sensor and a last-event sensor, with availability through a last
  will so a machine that stops reporting goes unavailable instead of sitting at
  its last healthy value. No YAML, no restart.
- `--history` appends one row a day, and `--report-history` prints the table,
  trend sparklines and the drift of median loaded voltage against earlier
  readings. History is only written when asked for, never as a side effect.
- `--explain` turns the verdict into plain English with steps to take, in order.
- `--test-sink NAME` sends a synthetic fault to one sink and reports whether it
  was delivered, so an alert path can be proven before it is needed.
- `--probe` and `--doctor --json`: a hardware profile as JSON, for seeing across
  a fleet which machines only report upower, which have no nominal voltage and
  which read hwmon.
- Floor hysteresis: `WATTPULSE_FLOOR_HYSTERESIS` samples, default 2, so a rail
  that dips for one sample no longer raises and clears an alert. The first sample
  of a session always counts, so a one shot check still calls a machine below its
  limit a fault.
- `WATTPULSE_ALERT_COOLDOWN`, default 900 seconds, across alert kinds.
- Charge limit detection: `charge_control_end_threshold` is surfaced as context.
  Reported, never written: setting it needs root and is a policy decision, not a
  diagnosis.
- Reader context appears in the payload, the dashboard, `--doctor` and
  `--explain`, including every rail on a hwmon machine.
- Packaging: `make install`, `make install-units`, four systemd units, a man page
  and shell completion that completes sink and reader names from disk.
- A Grafana dashboard with a supplies table sorted worst first by load sag.
- Two more test suites: `tests/readers` for each reader against a fixture, and
  `tests/features` for the verdict rules, hysteresis, history, exposition text,
  discovery payloads and the setup helpers. 226 checks in total.

### Fixed

- A value-less flag with an inner `shift` consumed the following argument, so
  `--once --config FILE` silently dropped `--config`. Six flags added since v4.0.0
  had the same bug and are fixed.
- `if $VAR` with an unset `VAR` runs the null command, which succeeds, so the
  branch was always taken. Only reachable for a flag that carries a value.
- The reader lookup and the context storage used different key separators, so
  every context lookup missed and a UPS on battery was reported healthy.
- The context accumulator clobbered the shared reading variable before using it,
  so an hwmon rail read as 0V and no hwmon machine could be measured at all.
- A bare `local x` leaves the variable unset rather than empty, which is fatal
  under `set -u` on first reference.
- `NOMINAL_SOURCE` was assigned inside a command substitution subshell and so was
  always lost, which is why `--doctor` could not say where a nominal voltage came
  from.
- The adapter rating was computed in milliwatts and labelled as watts.
- The verdict was not refreshed when a sample was recorded, so the history row
  and any sink reading before the first dashboard render saw the previous
  sample's verdict.
- A machine whose only power signal is context, such as a Pi with no rail
  published, was reported as having nothing to measure.
- `bp_str` printed negative basis points as `-2.-40`, because bash leaves the
  remainder of a negative division negative.
- The history report read the CSV one column short, so every field after the host
  was shifted by one.
- The trend sparkline truncated to whole units, turning a 0.4V decline into a
  flat line.
- A missing `lib/` next to the tool was the only layout accepted, so an
  installed copy could not find its own libraries.
- `make lint` failed after the module split, because shellcheck cannot see a
  variable assigned in one file and read in another.

## 4.0.0

A rewrite of the sampling and reporting core, plus a plugin system for external
monitoring. The v3 command line still works, with these additions to it:

### Added

- `wattpulse.sh` is split into `lib/measure.sh`, `lib/events.sh`, `lib/render.sh` and
  `lib/cli.sh`. Behaviour is unchanged, and the tool now also works through a symlink.
- An ASCII banner on `--help` and `--doctor`, and a compact one on the dashboard header.
- README sample output and recipes (cron, Nagios style checks, report capture).
- Sink subsystem for external systems, with eleven built in sinks: `influxdb`,
  `pushgateway`, `homeassistant`, `ntfy`, `slack`, `discord`, `mqtt`,
  `healthchecks`, `uptime-kuma`, `webhook` and `command`. Enable with
  `--plugins "influxdb ntfy"`, configure in `wattpulse.conf`.
- `--list-plugins` and a sink section in `--doctor`, reporting each sink's event
  subscription and whether it is configured.
- `--once` for a single JSON reading, which makes cron and health checks trivial.
- `--jsonl FILE` streaming one JSON object per sample, for collectors that tail
  a file.
- `--report FILE` for a JSON report at the end of a session.
- `--config FILE`, `./wattpulse.conf`, `~/.config/wattpulse/config`, and the
  precedence rule that makes an exported variable outrank the file.
- `--doctor` reporting supplies, attributes, tools, thresholds and sinks.
- `--selftest` checking the arithmetic, the parser and the verdict rules without
  needing hardware.
- Load isolated sag analysis: idle and under load samples are tracked separately.
- Battery capacity against design capacity, and cycle count where published.
- Absolute critical floor detection from `voltage_min`, with a configurable ratio
  of nominal as the fallback.
- A verdict engine returning `HEALTHY`, `INTERMITTENT` or `BROWNOUT`, with an exit
  code of 0, 1 or 2, and 3 for usage errors, bad configuration or no data.
- Detection of mains only machines, which previously reported no supply at all.
- `--no-dim` to leave desktop idle dimming and blanking alone.
- `WATTPULSE_JOURNAL_SUDO` so a system where the user journal is readable without
  elevation does not need a password prompt on every session.
- `verdict_cause` in the payload, and analysis text that matches the cause, so a
  worn battery is no longer reported with adapter advice.
- A test suite with sysfs fixtures, runnable without hardware or root.
- A `make` target set and a CI workflow running shellcheck and the tests.

### Changed

- Readings come from sysfs rather than `upower`, which removes a D-Bus round trip
  from every sample. `upower` is now only the fallback.
- A single journal follower feeds a FIFO drained by the dashboard loop, so events
  appear in their own panel instead of racing the redraw.
- Sampling uses bash integer arithmetic on micro-units. `bc` is no longer a
  dependency.
- The dashboard draws itself in place, truncates its event list to the terminal
  height, and falls back to plain log lines when stdout is not a terminal, so
  piping to a file or systemd no longer fills it with escape codes.
- The summary reports idle sag and load sag separately, plus capacity, power draw
  and event counts by category.

### Fixed

- The capacity verdict reason and the session summary now show the percent sign
  (`71.92% of design`).
- Renamed the misspelled internal flag `SUSPPEND_IDLE_DIM`.
- `-l` and `--log-file` were parsed but never used: no log file was ever written.
  `-l` now writes a timestamped text log, and `--report` writes JSON.
- `-t` and `--timer` did not validate their argument. `--timer abc` produced an
  arithmetic error on every tick and `--timer` with no value silently ran
  forever. Both now fail with a usage error, and 0 means run until interrupted.
- The idle dimming and screen saver settings were restored only for `SIGINT` and
  `SIGTERM`. A `SIGHUP`, a closed terminal or any error left `idle-dim-ac` false
  and the screen saver disabled on the user's machine. Every exit path now
  restores them, through an `EXIT` trap.
- The `journalctl` follower and `stress-ng` were never killed, so every run
  leaked a `sudo journalctl -f` process and left the load test running after the
  session ended.
- Two identical `journalctl -f` pipelines were started per run, one of which
  printed raw output over the dashboard.
- A missing `bc` silently broke every comparison: min and max never updated and
  the verdict was always "healthy". A diagnostic tool must never report all
  clear because a package is absent, so `bc` is no longer used at all.
- `upower` output was parsed with bare substring matches, so `state` also matched
  `state-history` and the reported power state could be several lines of noise.
  Fields are now parsed with anchored patterns.
- With no battery present, the summary printed a minimum voltage of 999V from a
  sentinel value instead of reporting that nothing was read.
- `--no-color` and `NO_COLOR` were not honoured for the initial output.
- The dashboard was unreadable when the terminal was shorter than the frame.
- A mains only machine, such as a Pi with no battery, was reported as having no
  power supply at all even though its USB-C rail publishes a voltage.
- An `uevent`-only driver was invisible: the sysfs fallback looked up attributes
  with the file name's case rather than the upper case spelling `uevent` uses.
- Attributes that only exist in `uevent` (USB-C PD sources on a Pi 4 or 5) were
  therefore never read, leaving voltage, current and the floor all zero.

### Removed

- The `bc` dependency, and the `voltage` and `percentage` substring parsing of
  `upower` output that it was paired with.

## 3.6.0

- Live timer with a countdown on the dashboard and automatic exit.
- Raspberry Pi under-voltage diagnostics and the voltage floor table.
- MATE `idle-dim-ac` and X11 screen saver suspension, with restore on exit.

## 3.0.0

- Relative voltage sag analysis and the brownout verdict.
- Journal capture filtered to battery, ACPI and power events.

## 1.0.0

- First release: live voltage, charge and power state dashboard.