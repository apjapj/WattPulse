# Running WattPulse in the background

WattPulse is a foreground program. It does not fork into the background, write a pid file, or listen on
a socket, which is deliberate: a supervisor such as systemd already does those jobs better, and a tool
that daemonizes itself is harder to observe and harder to stop cleanly.

This page covers the three shipped ways to run it without a terminal open. The short version is on the
[README](../README.md#running-it-in-the-background).

| Unit | Shape | Use it for |
| :--- | :--- | :--- |
| `wattpulse.service` | Continuous, sample every 2 s | Always-on monitoring: JSONL, Prometheus text file, daily history, push sinks |
| `wattpulse-metrics.service` | Continuous, sample every 15 s | Prometheus metrics only, with no history, journal or JSONL |
| `wattpulse-check.service` plus `wattpulse-check.timer` | One shot, weekly at 04:23 | The under-load diagnosis that a quiet sampler cannot make |

The two continuous units are alternatives. Enabling both is possible but pointless: they read the same
hardware and write the same metric file, so they would race each other.

## Known problem: the units need HOME

In 4.11.0 the script uses `$HOME` to work out default file paths and stops with `HOME: unbound variable`
when it is unset. systemd only sets `HOME` for units that have `User=`, and the shipped units have none, so
they fail as soon as they start. A drop-in fixes it without editing the unit files. Create one for each unit
you enable, here for `wattpulse.service`:

```bash
sudo systemctl edit wattpulse.service
```

```ini
[Service]
Environment=HOME=/var/lib/wattpulse
Environment=WATTPULSE_HISTORY=/var/lib/wattpulse/history.csv
Environment=WATTPULSE_CHARGE_STATE=/var/lib/wattpulse/charge.state
Environment=WATTPULSE_CONFIG=/etc/wattpulse.conf
StateDirectory=wattpulse
```

The other lines matter too. `ProtectHome=read-only` stops a history file under a home directory from being
written, `wattpulse-check.service` and `wattpulse-metrics.service` do not name a config file themselves, and
`StateDirectory=` creates `/var/lib/wattpulse` so the sandbox can mount it. Where a unit writes the
Prometheus file, `/var/lib/node_exporter/textfile_collector` must already exist.

## Install

```bash
sudo make install
sudo make install-units
systemctl --no-pager list-unit-files 'wattpulse*'
```

`make install-units` copies the units into `$(UNITDIR)` and runs `systemctl daemon-reload`. Then:

```bash
# Continuous monitoring with every output the shipped unit knows
sudo systemctl enable --now wattpulse.service

# The weekly under-load check
sudo systemctl enable --now wattpulse-check.timer

# Or, instead of wattpulse.service, metrics only
sudo systemctl enable --now wattpulse-metrics.service
```

## The continuous monitor

The shipped unit runs:

```
wattpulse --quiet --jsonl /var/lib/wattpulse/samples.jsonl \
  --metrics /var/lib/node_exporter/textfile_collector/wattpulse.prom \
  --history --plugins influxdb
```

In plain words:

- `--quiet` keeps the dashboard off, because there is no terminal to draw it on.
- `--jsonl` appends one JSON object per sample to a file.
- `--metrics` writes Prometheus exposition text for `node_exporter` to serve. It is a file, not a port.
- `--history` writes one row per day for the trend report.
- `--plugins influxdb` pushes every event and sample to InfluxDB. The unit names the sink on its own
  command line, and a command line argument wins over the config file, so change the unit (or remove the
  argument) if you use a different sink.

The sampling interval is `WATTPULSE_INTERVAL`, 2 seconds by default. Change it in `/etc/wattpulse.conf`
rather than in the unit, so an upgrade can replace the unit file cleanly.

### What it watches

- The rail voltage, its nominal value and its critical floor.
- Floor breaches, with hysteresis so a single noisy reading does not flap.
- Firmware under-voltage flags, on machines such as a Raspberry Pi.
- Connection and ACPI power events from the kernel journal.
- Ripple, throttling context and, where the hardware publishes them, current, power, charge and capacity.
- Adapter adequacy, when the driver publishes both the draw and the rating.

### What it does not watch

- **Loaded sag.** The service never starts a load test: a machine under `stress-ng` all day is not a
  machine you can use. That measurement belongs to the weekly timer.
- **Per-process energy.** It reads the supply rail, not which program is drawing from it.
- **Hardware that publishes nothing.** If the platform exposes no voltage, the run exits 3 and
  `--doctor` says which reader answered.

### Data, logs and rotation

| Path | Written by | Notes |
| :--- | :--- | :--- |
| `/var/lib/wattpulse/samples.jsonl` | `wattpulse.service` | Grows without bound. Add a logrotate rule, or remove `--jsonl`. |
| `/var/lib/wattpulse/history.csv` | `--history`, with the drop-in above | One row per day per tag, so it stays small. The default without it is under `$HOME/.local/state`. |
| `/var/lib/node_exporter/textfile_collector/wattpulse.prom` | `--metrics` | Replaced atomically on every sample. `node_exporter` keeps serving a stale file, so alert on its mtime. |
| `/etc/wattpulse.conf` | you | Credentials. Mode 0600. |

A minimal rotation rule, if you keep the JSONL stream:

```
/var/lib/wattpulse/samples.jsonl {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    copytruncate
}
```

Logs from the unit itself go to the journal:

```bash
journalctl -u wattpulse.service -f
systemctl status wattpulse.service
```

### Restart behaviour

The unit uses `Restart=on-failure` with a 30 second delay, so a process that dies unexpectedly comes
back and keeps sampling. In continuous mode a fault does not end the run: the verdict is only decided
when the process finally exits, for example when you stop the unit or the session ends.

That has one consequence worth knowing. If you stop the service during a fault, the process exits with
the verdict code (1 or 2), and systemd records the unit as failed even though you asked it to stop. If
you would rather a stop always looked clean, add `SuccessExitStatus=0 1 2` and keep
`Restart=on-failure`. The verdict still reaches your sinks and the history; only systemd's view of the
stop changes.

The weekly check unit is different: it is `Type=oneshot`, so its verdict is the service result, and a
fault is meant to show as a failed unit.

## Metrics only

`wattpulse-metrics.service` runs the smallest useful loop:

```
wattpulse --quiet -t 0 -i 15 --metrics /var/lib/node_exporter/textfile_collector/wattpulse.prom \
  --no-history --no-journal
```

It writes no JSONL and follows no journal, so it needs no elevation and writes one file. Use it when
Prometheus is the only consumer. The `WATTPULSE_JOURNAL_SUDO=` line in the unit makes that explicit.

`-t 0` means run until stopped. `-i 15` is a compromise between resolution and flash writes: the text
file is replaced on every sample, and 15 seconds is rarely too coarse for a rail.

## The weekly under-load check

```bash
sudo systemctl enable --now wattpulse-check.timer
systemctl list-timers wattpulse-check.timer
```

The timer runs Sunday at 04:23 with up to 30 minutes of random delay, and `Persistent=true` means a
machine that was off catches up. The service runs:

```
wattpulse -s --stress-secs 90 -t 120 --plugins healthchecks ntfy --history
```

It exits with the verdict, so a fault is a failed unit, visible in the journal and to anything that
watches systemd. `--stress-secs 90` inside `-t 120` leaves the rail time to settle before and after the
load.

If you do not use Healthchecks.io or ntfy, remove those sinks from the unit or set them in the config.
The verdict and history row still work without a sink.

## Journal privileges

Following the kernel journal needs read access to the system journal. The shipped units do not set
`User=`, so they run as root, and WattPulse then calls `journalctl` directly with no `sudo` rule needed.
(`wattpulse.service` sets `NoNewPrivileges=false`; as root you can change it to `true`.)

If you run it as a dedicated account instead, give that account journal access, for example through the
`systemd-journal` group, and set `WATTPULSE_JOURNAL_SUDO=` empty in its configuration. Without that, the
default for a non-root user is `sudo`, and a service has no terminal to answer its prompt. Or run with
`--no-journal`: voltage and hardware checks still work, and kernel events are simply not counted.

## Configuration

`wattpulse.service` names `/etc/wattpulse.conf` through `WATTPULSE_CONFIG`; add the same line to the other
two with the drop-in above. Keep credentials there with mode 0600, never in a unit file, which is world
readable.

```bash
sudo install -m 0600 -o root -g root wattpulse.conf.example /etc/wattpulse.conf
sudoedit /etc/wattpulse.conf
```

Useful keys for a service:

| Key | Why it matters here |
| :--- | :--- |
| `WATTPULSE_INTERVAL` | Sample spacing. 2 s by default. |
| `WATTPULSE_PLUGINS` | Which sinks to push to, for example `influxdb ntfy`. The shipped unit overrides this with its own `--plugins` argument, so edit the unit as well. |
| `WATTPULSE_PLUGIN_LOG` | Where sink failures are recorded. Point it at `/var/lib/wattpulse` when the service has no writable `/tmp`. |
| `WATTPULSE_JOURNAL_SUDO` | Empty when the user journal is readable |
| `WATTPULSE_HISTORY` | Where the daily row lives |

`PrivateTmp=true` gives the service its own `/tmp`, so a plugin log in the default
`/tmp/wattpulse_plugins.log` is not visible from your shell. That is a feature, not a bug: set an
explicit path if you want to read it.

## Verify the deployment

```bash
systemctl status wattpulse.service
./wattpulse.sh --doctor
./wattpulse.sh --list-plugins
sudo wattpulse -c /etc/wattpulse.conf --test-sink ntfy
```

`--doctor` shows which reader answered, whether the journal is being followed and which sinks are
configured. `--test-sink` sends one synthetic fault through a real sink, so the alert path is proven
before a fault needs it.

To watch a live sample without attaching to the service:

```bash
journalctl -u wattpulse.service -n 5 --no-pager
curl -s http://localhost:9100/metrics | grep wattpulse   # needs node_exporter running
```

## A custom unit

If the shipped unit does too much, start from this and add only what you need:

```ini
[Unit]
Description=WattPulse power monitor
After=multi-user.target

[Service]
Type=simple
ExecStart=/usr/local/bin/wattpulse --quiet -t 0 -i 5 \
  --metrics /var/lib/node_exporter/textfile_collector/wattpulse.prom \
  --no-history --no-journal
Environment=WATTPULSE_CONFIG=/etc/wattpulse.conf
Environment=HOME=/var/lib/wattpulse
Restart=on-failure
RestartSec=30
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=read-only
ReadWritePaths=/var/lib/node_exporter/textfile_collector
PrivateTmp=true

[Install]
WantedBy=multi-user.target
```

Keep the points the shipped unit makes:

- `Type=simple`, because WattPulse stays in the foreground.
- `Restart=on-failure`, because a sampler that dies quietly is worse than one that restarts.
- `ProtectSystem=strict` plus an explicit `ReadWritePaths`, so only the metric directory is writable.
- `PrivateTmp=true`, so the service cannot see or be influenced by another process's temp files.
- The shipped unit does not set `User=`, so systemd runs it as root. The sandbox options above keep that
  root process inside its directories, but if you prefer a dedicated account, add `User=` and grant that
  account journal access separately (or set `WATTPULSE_JOURNAL_SUDO=` on a machine whose user journal is
  readable).

## Troubleshooting

| Symptom | Check |
| :--- | :--- |
| Unit exits 3 immediately | `--once` by hand. The machine may publish no voltage, or the config path is wrong. |
| No metrics in Prometheus | Is `node_exporter` running with the same textfile directory? Is the `.prom` file being updated? |
| Journal shows `sudo` errors | The unit runs as a non-root `User=`. Give it journal access and set `WATTPULSE_JOURNAL_SUDO=`. |
| `HOME: unbound variable` | Add the [drop-in](#known-problem-the-units-need-home). |
| Sink never fires | `--list-plugins` shows readiness. Then `--test-sink NAME` and read `WATTPULSE_PLUGIN_LOG`. |
| Disk filling up | `/var/lib/wattpulse/samples.jsonl`. Add rotation or drop `--jsonl`. |
| Unit shows failed after `systemctl stop` during a fault | The verdict is the exit code. Add `SuccessExitStatus=0 1 2` if a stop should look clean. |

## What this shape is not

There is no HTTP server and no query API. The tool writes files and pushes to sinks. If you want an
endpoint, use `node_exporter` with the textfile collector, or one of the push sinks. That is a smaller
surface than a listener, and it means a stopped service leaves a stale file rather than a refused
connection. The shipped alert rules catch that from `node_textfile_mtime_seconds`; see
[CONFIGURATION.md](CONFIGURATION.md#staleness-which-node_exporter-does-not-do-for-you).
