# Changelog

All notable changes to WattPulse are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
semantic versioning.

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