```
__        __    _   _   ____        _
\ \      / /_ _| |_| |_|  _ \ _   _| |___  ___
 \ \ /\ / / _` | __| __| |_) | | | | / __|/ _ \
  \ V  V / (_| | |_| |_|  __/| |_| | \__ \  __/
   \_/\_/ \__,_|\__|\__|_|    \__,_|_|___/\___|
_____/\______/\/\_____/\_______/\/\/\___________/\_____
  trust your budget power supply   v4.11.2
```

WattPulse is a power diagnostic for Linux laptops, single board computers, desktops and UPS-backed
machines. It watches the voltage your hardware is actually getting, separates a supply that sags under
load from one that is simply low, reads battery wear and charge behaviour, and ends every run with a
plain verdict, a cause, and an exit code a monitoring system can act on.

You can run it interactively in a terminal, as a one-shot check from cron, or continuously in the
background under systemd. It is pure bash, needs no `bc`, and can report to InfluxDB, Prometheus, Home
Assistant, MQTT, ntfy, Slack, Discord and more.

Current version: **v4.11.2**. Release notes are in [docs/HISTORY.md](docs/HISTORY.md) and
[CHANGELOG.md](CHANGELOG.md).

**Start here:** [Quick start](#quick-start) | [What the verdict means](#what-the-verdict-means) |
[Use cases](#use-cases) | [Run it in the background](#running-it-in-the-background) |
[Reading a power supply label](#reading-a-power-supply-label) |
[What it costs to run](#what-it-costs-to-run) | [Exit codes](#exit-codes) |
[Configuration](#configuration)

## Quick start

```bash
# 1. Install the optional helpers you have (Ubuntu, Mint, Debian)
sudo apt update && sudo apt install upower stress-ng curl jq

# 2. Get the tool
git clone https://github.com/apjapj/WattPulse.git
cd WattPulse

# 3. Check that it can see this machine
./wattpulse.sh --doctor

# 4. Run a one minute diagnosis with a real CPU load
./wattpulse.sh -s -t 60
```

That last command is the one that answers the everyday question: *is this charger strong enough for
this machine?* It prints the measurements, the verdict, and the steps to take. For a single reading
explained in plain English, without a load test, run `./wattpulse.sh --explain`.

## What it does

- **Reads the rail.** Voltage, current, power, charge and capacity, from the kernel where the driver
  publishes them, from `upower` where it does not, from a UPS over NUT, or from motherboard sensors.
- **Separates idle from loaded.** A drop while the CPU is busy is a different fault from a rail that is
  low all the time. The two are measured and reported separately.
- **Judges against the hardware's own limits.** The absolute floor comes from the driver when it
  publishes one, and is otherwise derived from the nominal voltage. A floor breach is a fault even if
  the percentage looks small.
- **Explains itself.** `--explain` turns `adapter_undersized` into "the adapter cannot supply what the
  machine asks for under load", plus what to try next.
- **Prices the run.** `--cost` turns watts from a label or a reading into energy and money per day,
  month and year, with an optional adapter efficiency for the wall draw.
- **Reports somewhere.** JSON on stdout, a JSONL stream, a JSON report, a Prometheus text file, or a
  push to one of eleven sinks.
- **Cleans up.** The load test, the journal follower and any screen saver changes are undone on every
  exit path, including Ctrl-C and errors.

## What the verdict means

Every session ends with one of these. The exit code matches, so a script does not have to parse text.

| Verdict | Exit | In plain words | What to do |
| :--- | :--- | :--- | :--- |
| `HEALTHY` | 0 | The rail stayed within its limits, and any load test did not make it collapse. | Nothing. Keep the history running if you want to spot slow decline. |
| `INTERMITTENT` | 2 | Voltage looked fine, but the machine or kernel reported power state changes. | Suspect the connector, cable or DC port. See [troubleshooting](#hardware-troubleshooting). |
| `BROWNOUT` | 1 | The supply could not hold its voltage, or the battery is worn, or the pack will not charge. | Read the cause below. Try a known-good charger before suspecting the board. |
| `UNKNOWN` | 3 | No reading was possible, or the options were wrong. | Run `--doctor`. The machine may publish no voltage at all. |

The cause narrows it down. `--explain` phrases the same thing for a person:

| Cause | In plain words |
| :--- | :--- |
| `sag` | The rail holds at rest and collapses when the CPU works. Usually the adapter or the cable. |
| `adapter_undersized` | On mains, under load, and still discharging. The charger cannot keep up. |
| `capacity` | The cells are worn. Full charge is a small fraction of what the pack was designed for. |
| `floor` | Voltage fell below the hardware's own critical minimum. |
| `ripple` | The average looks fine but the rail is noisy, which is what drying capacitors do. |
| `charge_stalled` | On mains, charging, under load, and the charge state is not moving. The pack is refusing charge. |
| `pd_flapping` | A USB-C source keeps renegotiating its voltage. Usually a contact or cable problem. |
| `undervoltage_flag` | The firmware itself says the rail dipped, on a machine with no voltage to read. Typical on a Pi. |
| `mains_unstable` | A UPS is running on battery, so the wall input is not holding. |
| `connection` | Power state changed while the voltage stayed steady. Physical, not electrical. |

## Words used in the output

Power diagnostics has its own vocabulary. These are the terms this documentation uses.

| Term | Meaning |
| :--- | :--- |
| **Adapter / power supply** | The brick or USB-C source that turns mains AC into the DC the machine needs. Its label says what it can supply, not what it uses. |
| **Adapter rating** | The wattage the driver reports for the supply, usually its maximum voltage times its maximum current. |
| **Ampere / current (A)** | The rate of charge flow. A supply's current rating is a maximum; the device draws what it needs. |
| **Brownout** | The general verdict for a supply that cannot hold voltage. It is a symptom; the cause says which kind. |
| **Capacity / health** | Full charge as a percentage of the pack's design capacity. Below 80% is treated as worn. |
| **Efficiency** | DC output divided by AC input, as a percentage. The difference becomes heat. A 90% adapter delivering 65 W draws about 72 W from the wall. |
| **Energy (Wh, kWh)** | Power over time. Wh = W × h, and 1 kWh = 1000 Wh. Meters and bills count energy, not watts alone. |
| **Exit code** | The number a program returns. 0 is success; WattPulse uses 1, 2 and 3 for its verdicts. |
| **Floor** | The absolute minimum for the rail. Below it the hardware considers the voltage a fault, regardless of percentages. |
| **Home Assistant** | A home automation hub. WattPulse can publish sensors to it over MQTT or its state API. |
| **hwmon** | The kernel's hardware monitoring subsystem. Motherboard rails and temperatures appear under `/sys/class/hwmon`. |
| **Idle sample** | A reading taken while WattPulse's own load test is not running. Other work on the machine may still be happening. |
| **InfluxDB / Grafana** | A time series database and the dashboard tool usually pointed at it. |
| **JSONL** | One JSON object per line, one line per sample. Easy to append and to process later. |
| **Load** | The work the machine asks the supply to do. In WattPulse, "under load" means the built-in stress test was running, not merely that some program was busy. |
| **Mains / on battery** | Whether the machine is running from the wall supply or from a UPS battery. |
| **Nameplate** | The printed label on a supply, listing input and output voltage, current, wattage and safety marks. See [Reading a power supply label](#reading-a-power-supply-label). |
| **Nominal** | The voltage the rail is supposed to be, such as 12.6 V for a laptop battery or 5 V for a Pi. |
| **NUT / apcupsd** | Daemons that expose a UPS. NUT is Network UPS Tools; both are read for input voltage, load and on-battery state. |
| **Payload** | The flat JSON object every sink receives. Its fields are listed under [JSON fields](#json-fields). |
| **PD renegotiation** | USB-C Power Delivery re-asking the charger for a different voltage. Repeated renegotiation is `pd_flapping`. |
| **Peak / surge** | A brief draw above the continuous rating, such as disks spinning up. A supply must survive it, but the average bill is set by the continuous figure. |
| **polkit** | The Linux service that authorizes privileged actions, used here for `journalctl`. |
| **Power (W)** | The rate of energy use. W = V × A. A 65 W rating is a ceiling, not a constant draw. |
| **Prometheus / node_exporter** | Prometheus scrapes metrics; node_exporter is the host agent that serves them. Its textfile collector is a directory of `.prom` files. |
| **Rail** | The voltage line a component runs on: the battery pack, a USB-C supply, or a motherboard rail. |
| **RAPL** | The CPU's own energy counters, used as context for package power. |
| **Ripple** | Short term noise on the rail: the standard deviation of the readings, as a percentage of their mean. |
| **Sag** | A temporary drop caused by load. "Loaded sag" is measured from the idle rail to the lowest reading while the CPU is busy. |
| **Sink** | Any destination a reading is sent to: a database, a chat webhook, Home Assistant, a shell command. |
| **sysfs** | The kernel's virtual filesystem under `/sys`, where drivers publish readings such as voltage and current. |
| **systemd service** | A program systemd keeps running in the background and restarts if it fails. |
| **systemd timer** | A schedule for a one-shot program, the systemd equivalent of cron. |
| **Textfile collector** | A directory `node_exporter` reads `.prom` files from. It lets a tool publish Prometheus metrics without running a server. |
| **Throttling** | The CPU lowering its clock because of heat, a power limit, or an explicit cap. Context for a sag reading. |
| **uevent** | A small file per device that repeats its attributes, read when a value is missing from the usual sysfs file. |
| **Under load** | A reading taken while WattPulse's `stress-ng` load test is running. |
| **upower** | A desktop service that collects battery information over D-Bus, used when sysfs exposes no rail. |
| **Volt (V)** | Electrical pressure. The voltage must match the device: too low causes brownouts, too high can damage it. |

## Reading a power supply label

Most power problems are decided before the supply is plugged in, by whether the label matches the
machine. A label describes **what the supply can deliver**, not what the device will use.

### What the numbers mean

| On the label | Meaning | What to check |
| :--- | :--- | :--- |
| `Output 5.1V 3A` | 5.1 volts, up to 3 amperes, so 5.1 × 3 = 15.3 W maximum | The voltage must match the device. The current rating must be at least what the device asks for. |
| `Output 20V 3.25A 65W` | A USB-C PD profile, 65 W at 20 V | The wattage is the maximum on the highest profile, not a constant draw. |
| `Input 100-240V~ 50/60Hz 1.5A` | The mains side | This is not the output. Do not use the input current to estimate what the device uses. |
| `80 PLUS Gold` | An efficiency rating for an ATX supply | Higher efficiency means less heat and a little less wall power for the same output. |

The arithmetic is simple:

```
watts = volts × amperes
```

### Match voltage, exceed current

- **Voltage must match.** A 5 V device wants 5 V, within a small tolerance. A 12 V supply on a 5 V
  device damages it; a 5 V supply on a 12 V device simply does not work.
- **Current and wattage are capacity.** A device draws what it needs. A 5 V 3 A supply is not "using
  15 W" all day; it is *able* to deliver 15 W. Buying a supply rated above the device is normal and safe.
- **Below the requirement is where faults start.** A supply rated below the device's peak will droop
  under load, and the machine sees a brownout, an under-voltage warning, a reboot, or a USB device that
  disconnects.

### The Pi example: why 1 A is not enough

A Raspberry Pi supply marked `5V 1A` is a 5 W supply. A Pi 4 alone can ask for around 3 A at 5 V under
load, and USB peripherals add to that. The 1 A supply may boot the board at idle and still fail the
moment the CPU or a disk gets busy. That is the classic under-voltage case WattPulse reports as a
`floor` or `undervoltage_flag` fault.

| Machine | Supply to look for | Why |
| :--- | :--- | :--- |
| Raspberry Pi 4 | 5 V, 3 A (15 W), official or equivalent | Covers the board and normal USB load |
| Raspberry Pi 5 | 5 V, 5 A (25 W), official 27 W USB-C PD supply for full USB current | A 3 A supply works but limits power to USB peripherals |
| Laptop with USB-C charging | The wattage the machine shipped with, or higher, for example 65 W or 100 W | A lower wattage charger may charge slowly or discharge under load |
| Mini PC or NAS with a barrel jack | Same voltage, current at or above the original | Voltage must match exactly; the current rating can be higher |

Two things the label does not tell you:

- **Cable quality.** At 5 V, a thin or long cable loses a surprising amount of voltage. A 3 A supply with
  a poor cable behaves like a weaker supply. For a Pi, try a shorter, thicker cable before replacing the
  brick.
- **USB-C cable rating.** A 65 W charger needs a cable rated for 65 W or more. A charge-only cable may
  negotiate a lower profile or refuse to charge at all.

## What it costs to run

The bill is for **energy**, not for the rating on the label. A 65 W supply that averages 20 W costs a
third of what a 65 W continuous draw would.

### The formula

```
kWh per day    = watts / 1000 × hours per day
kWh per year   = kWh per day × days per year
cost per year  = kWh per year × price per kWh
```

Use the measured draw when you can. `--once` reports `power_w`, and the history keeps one row a day
with the power figure. Use the label only when the device is not available, and remember that the label
is a maximum.

### Examples

At 0.30 per kWh, which you should replace with your own tariff:

| Device | Draw | Schedule | kWh/year | Cost/year |
| :--- | :--- | :--- | :--- | :--- |
| Raspberry Pi 5, idle | 3 W | 24 h/day, 365 days | 26.28 | 7.88 |
| Raspberry Pi 5, busy | 8 W | 24 h/day, 365 days | 70.08 | 21.02 |
| Laptop | 30 W average | 8 h/day, 250 days | 60.00 | 18.00 |
| NAS or mini PC | 35 W | 24 h/day, 365 days | 306.60 | 91.98 |
| Monitor | 20 W | 4 h/day, 365 days | 29.20 | 8.76 |
| Gaming PC | 300 W | 3 h/day, 250 days | 225.00 | 67.50 |

These are **device-side** figures. The meter also sees adapter losses. At 88% efficiency, divide the
watts by 0.88 before doing the arithmetic, or use `--efficiency 88` with the built-in calculator.

### Use the calculator

```bash
# A device from its label, with no hardware needed
./wattpulse.sh --cost --watts 65 --hours 8 --price 0.30

# 24/7, with the adapter losses included
./wattpulse.sh --cost --watts 8 --hours 24 --price 0.30 --efficiency 88

# Machine readable, for a spreadsheet or a small web tool
./wattpulse.sh --cost --watts 65 --hours 8 --price 0.30 --json
```

The output shows the draw, the schedule, the energy and the cost per day, month and year, and says
whether the watts came from the label or a measurement. With no `--watts`, it uses this machine's
current `power_w` when the hardware publishes one.

A one-line version for a shell, if you prefer to do the arithmetic yourself:

```bash
awk -v w=8 -v h=24 -v d=365 -v p=0.30 \
  'BEGIN { kwh=w/1000*h*d; printf "%.1f kWh, %.2f per year\n", kwh, kwh*p }'
```

Set your tariff once instead of typing it every time:

```bash
# in wattpulse.conf; 300 means 0.300 per kWh
WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH=300
WATTPULSE_CURRENCY=EUR
```

A few honest notes:

- **Standby still counts.** A charger left plugged in with no device may draw 0.1 to 0.5 W. It is small,
  but over 8760 hours a year it is not zero.
- **Charging a battery is not the same as running.** Energy going into a pack is stored, not spent, and
  a laptop's `power_w` may describe the battery side rather than the wall side.
- **The battery replacement figure is different.** `capacity_cost` prices the wear in the pack, not the
  electricity to run it. The two are separate numbers on purpose.

### On your phone

The same calculator is an installable web app in [web/](web/). It has no backend, no account and no
analytics, and it works offline once loaded. The arithmetic and the golden test cases are shared with
`--cost`, so the two cannot quietly disagree.

```bash
make web
# open http://localhost:18650/ and use "Add to home screen"
```

The port is 18650, the size of a lithium cell; nothing else on a normal machine claims it. To publish
it, copy `web/` to any static host or Forgejo Pages; all URLs are relative. See
[web/README.md](web/README.md) for deployment and cache-version notes.

## Use cases

### 1. Is my laptop charger actually strong enough?

```bash
./wattpulse.sh -s -t 90
```

A 90 second load test is long enough for the rail to settle and for the load to bite. The session
summary names the diagnosis and the steps to take. If the verdict is `BROWNOUT` with cause
`adapter_undersized`, the machine is drawing more than the charger supplies and the battery is making
up the difference. If it is `HEALTHY`, the charger has headroom.

Add `-o report.json` if you want to keep the numbers for a support ticket. For a quick explanation of
the current state, with no load test, use `./wattpulse.sh --explain`.

### 2. My Raspberry Pi dims or reboots when I plug something in

```bash
./wattpulse.sh --explain
./wattpulse.sh -s -t 60
```

Many Pi supplies publish no voltage, so the firmware's own under-voltage flag becomes the signal. A
`floor` or `undervoltage_flag` verdict almost always means a cable or a supply first, not the board.
The [voltage floor table](#voltage-floor) lists the 4.63 V Pi threshold.

### 3. Watch a server continuously, without thinking about it

```bash
sudo make install
sudo make install-units
sudo systemctl enable --now wattpulse.service
```

The shipped unit samples every 2 seconds, writes a JSONL stream, a Prometheus text file and a daily
history row, and pushes to the `influxdb` sink that its `--plugins` argument names. Edit that argument
if you use a different sink, or remove it if you push nowhere. See
[Running it in the background](#running-it-in-the-background) for the three shipped units and their
trade-offs.

### 4. Did the new dock make things worse?

```bash
./wattpulse.sh -s -t 60 --history --tag dock
# undock, then
./wattpulse.sh -s -t 60 --history --tag undock
./wattpulse.sh --report-history --compare dock,undock
```

The comparison shows the spread inside each group and refuses to call a difference real when the gap is
smaller than the normal day to day movement. One session per label is reported as not enough to tell.

### 5. Is the battery wearing out?

```bash
./wattpulse.sh --history --once
./wattpulse.sh --report-history
```

The report prints the health trend, the loaded voltage trend with sparklines, and the drift between the
oldest and newest third of the window. `--track-charge` (implied by `--history`) makes a later `--once`
able to report a charge rate.

### 6. Get a phone alert when the power supply fails

Put the sink settings in a config file with mode 0600:

```bash
WATTPULSE_NTFY_TOPIC=myhost-power
WATTPULSE_PLUGINS="ntfy"
```

```bash
./wattpulse.sh -s -t 120 -c ~/.config/wattpulse/config
./wattpulse.sh --test-sink ntfy        # prove the path before you need it
```

The `ntfy` sink sends on faults and on recovery, not on every healthy sample. `--test-sink` sends a
synthetic fault and reports whether it was delivered.

### 7. Feed Prometheus and Grafana

```bash
./wattpulse.sh -s -t 60 --metrics /var/lib/node_exporter/textfile_collector/wattpulse.prom
```

`node_exporter` serves that file; there is no port to open. For a permanent setup use
`wattpulse-metrics.service`, or run the continuous unit and point a Grafana dashboard at
`wattpulse_power_w`, `wattpulse_voltage_v` and `wattpulse_health_pct`.

### 8. Home Assistant, MQTT, InfluxDB, custom hooks

```bash
./wattpulse.sh -s -t 120 --plugins mqtt influxdb
./wattpulse.sh --list-plugins
```

The `mqtt` sink publishes Home Assistant discovery by default, so the device and its sensors appear
without YAML. See [docs/HOMEASSISTANT.md](docs/HOMEASSISTANT.md) and
[docs/PLUGINS.md](docs/PLUGINS.md).

## Packages

`make package` builds a Debian package and an RPM from the checkout:

```console
make deb     # dist/wattpulse_<version>_all.deb  (dpkg-deb)
make rpm     # dist/wattpulse-<version>-1.*.noarch.rpm  (rpmbuild)
make package # both
```

Both install the tool under `/usr/bin`, the libraries and docs under `/usr/share`, the man page,
the bash completion and the systemd units under `/etc/systemd/system`. **The units are installed
but not enabled**, and neither package has a post-install script: nothing starts a service or
touches the network. Dependencies are `bash`, `coreutils` and `awk` (`gawk` on RPM); `systemd`,
`upower`, `jq` and `curl` are recommendations/suggestions, because the tool runs without them.

WattPulse is public: its source is at <https://github.com/apjapj/WattPulse>, and `gatecheck.toml` declares
`kind = "bash-cli"` and `intent = "public"`. The packages are built locally; nothing in the repository
uploads them to a package registry or runs a hosted service.

## Running it in the background

WattPulse is a foreground program, not a self-daemonizing process: it does not fork, write a pid file or
listen on a socket. The supported way to keep it running is a systemd service. The repository ships
four unit files, grouped into three ways to run it, and they answer different questions.

| Unit | How it runs | What it is for |
| :--- | :--- | :--- |
| `wattpulse.service` | Continuous, sample every 2 s | Always-on monitoring: JSONL, Prometheus text file, daily history, push sinks |
| `wattpulse-metrics.service` | Continuous, sample every 15 s | Metrics only, for the node_exporter textfile collector. No history, no journal, no JSONL |
| `wattpulse-check.service` + `.timer` | One shot, weekly at 04:23 | The under-load diagnosis that a quiet background sampler cannot make |

### Install and enable

```bash
sudo make install          # program, libraries, man page, completion, documentation
sudo make install-units    # copies the units and reloads systemd
sudo systemctl enable --now wattpulse.service
sudo systemctl enable --now wattpulse-check.timer
```

`make install-units` prints those last two lines when it finishes. Use `wattpulse-metrics.service`
instead of `wattpulse.service` if all you want is Prometheus metrics.

### What continuous monitoring can and cannot see

- **It can see**: voltage and floor breaches, firmware under-voltage flags, connection and ACPI events,
  ripple, throttling context, charge and capacity, and adapter adequacy when the driver publishes the
  numbers.
- **It cannot see loaded sag**: by design. A service that ran `stress-ng` all day would make the
  machine unusable, so the continuous unit never starts a load test. The weekly timer exists for that
  measurement.
- **It cannot invent a power reading**: on hardware that publishes no current or power, you get a
  voltage trend, not watts.

### Two things to decide before deploying

1. **The JSONL file grows without bound.** The shipped unit appends to
   `/var/lib/wattpulse/samples.jsonl` and nothing rotates it. Add a logrotate rule, or drop `--jsonl`
   if you only consume the metrics file.
2. **Following the journal needs privilege.** The shipped unit runs as root, which can read the journal
   without `sudo`. If you give it a `User=` of its own, that account needs journal access (for example the
   `systemd-journal` group) and `WATTPULSE_JOURNAL_SUDO=` set empty. Without access, event capture is
   lost and the voltage checks still run.

Full details, the hardening choices, logs, custom units and failure modes are in
[docs/SERVICE.md](docs/SERVICE.md).

## Installation

Prerequisites: `bash` 4.4 or newer. Optional pieces are used when present: `upower` as a fallback
reader, `stress-ng` for the load test, `curl` and `jq` for the sinks and for readable JSON, `xset` and
`gsettings` for idle dimming, `mosquitto_pub` for MQTT, `upsc` or `apcaccess` for a UPS, and
`vcgencmd` on a Raspberry Pi.

Ubuntu, Linux Mint, Debian:

```bash
sudo apt update && sudo apt install upower stress-ng curl jq x11-xserver-utils
```

Fedora:

```bash
sudo dnf install upower stress-ng curl jq xorg-x11-server-utils
```

Then clone and check the machine:

```bash
git clone https://github.com/apjapj/WattPulse.git
cd WattPulse
./wattpulse.sh --doctor
```

`make install` puts the tool, its libraries, the sinks, the man page, the bash completion and the
documentation under `PREFIX` (default `/usr/local`). `make install-units` adds the systemd units.
`make help` lists every target.

## Usage

Live dashboard, redrawn every interval:

```bash
./wattpulse.sh
```

Hands-off timed diagnosis with a load test:

```bash
./wattpulse.sh -s -t 60
```

One reading as JSON, for cron or a health check:

```bash
./wattpulse.sh --once
```

Headless, one JSON object per sample, with readings pushed to InfluxDB:

```bash
./wattpulse.sh --quiet --jsonl /var/log/wattpulse.jsonl --plugins influxdb
```

### Sample output

The banner above is shown by `--help` and `--doctor`, and a compact version heads the live dashboard.
The outputs below were captured from the fixture trees in `tests/fixtures`, so you can reproduce each
one on any machine without the hardware by setting `WATTPULSE_SYSFS_ROOT`.

A single reading (`--once`), here from a worn MacBook battery. The verdict is in the same object:

```bash
WATTPULSE_SYSFS_ROOT=tests/fixtures/macbook/power_supply ./wattpulse.sh --once | jq '{verdict, verdict_reason, voltage_v, health_pct, cycles}'
```

```json
{
  "verdict": "BROWNOUT",
  "verdict_reason": "battery capacity degraded to 71.92% of design",
  "voltage_v": 12.6,
  "health_pct": 71.92,
  "cycles": 412
}
```

The live dashboard on a healthy machine, redrawn every interval:

```
==========================================================================
             _/\/\_/\_ WattPulse v4.11.2  DIAGNOSTIC DASHBOARD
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
| `--cost` | Estimate what running a device costs |
| `--watts W` | Draw for `--cost`, usually from a label. Default: this machine, measured now |
| `--hours H` | Hours per day the device runs (default 24) |
| `--year-days D` | Days per year it runs (default 365) |
| `--price P` | Electricity price per kWh, in your currency |
| `--efficiency PCT` | Adapter efficiency, so `--cost` uses the wall draw |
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
| `-j, --json` | With `--doctor` or `--cost`, print JSON |
| `--selftest` | Run internal arithmetic and parsing checks |

## Diagnostic model

WattPulse checks these from the most urgent down. The first that applies sets the verdict and its cause,
so the reason a session is called a fault is the most urgent thing that is actually wrong.

| Order | Cause | Check |
| :--- | :--- | :--- |
| 1 | `mains_unstable` | A UPS is on battery |
| 2 | `undervoltage_flag` | The firmware reports under-voltage right now |
| 3 | `floor` | Voltage is under the absolute floor of the rail, whatever the percentage says |
| 4 | `capacity` | Full charge against design capacity is below `WATTPULSE_HEALTH_WARN_PCT` (80%) |
| 5 | `adapter_undersized` | Drawing more than the adapter is rated for, or still discharging on mains under load |
| 6 | `charge_stalled` | On mains and charging, but the charge has not moved under load |
| 7 | `pd_flapping` | A USB-C source renegotiated `WATTPULSE_PD_FLAP_MAX` times or more |
| 8 | `ripple` | Noise above `WATTPULSE_RIPPLE_WARN_PCT` of the mean voltage |
| 9 | `sag` | The drop under load from the idle rail reaches `WATTPULSE_SAG_WARN_PCT` (15%) |
| 10 | `connection` | The kernel logged connection or under-voltage events and nothing above applies |

Sag is only judged when a sample was taken under load. Without one the figure is reported as not measured
and no sag verdict is made. OS idle dimming is suspended during a session, so a screen dimming by itself is
not mistaken for a power event.

## Exit codes

| Code | Meaning |
| :--- | :--- |
| 0 | Healthy, no fault detected |
| 1 | Fault: brownout, critical floor breach, degraded capacity, undersized adapter, stalled charge, rail noise, or unstable mains |
| 2 | Intermittent connection or handshake, or a USB-C source that keeps renegotiating, with stable voltage |
| 3 | Usage error, invalid configuration, or no data captured |

The verdict carries a cause, which is what `--explain` and the `verdict_cause` field report. The table
under [What the verdict means](#what-the-verdict-means) explains each cause in plain words.

Causes alert as well as set the exit code, except `capacity`, which is a purchase decision and not a
page. The exit code reflects the verdict even when the session ends with Ctrl-C, so a scheduled check
does not need to parse the summary.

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
numbers and anything a machine cannot report is `null`. `sag_loaded_pct` is `null` when no sample was
taken under load, and `samples_load` is the count that says which rows carry a measurement.

On a Raspberry Pi, the `vcgencmd_*_now` fields describe this moment and the `vcgencmd_*_seen` fields
mean it has happened since boot, which stays set until a reboot.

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
| `WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH` | empty | Electricity price in thousandths per kWh, so 300 means 0.300 |
| `WATTPULSE_CURRENCY` | empty | Label appended to cost figures, for example EUR or PLN |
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

## What it cannot see

- **No voltage, no diagnosis.** Some hardware publishes nothing useful. `--doctor` says which reader
  answered, and `--once` exits 3 when there is no reading at all.
- **No load test, no loaded sag.** A quiet background run reports voltage, floor, ripple, capacity and
  events, but not the loaded sag. Schedule `-s` with a timer for that.
- **It measures the supply, not each process.** It reports what the rail is doing, not which program is
  drawing the watts.
- **One minute averages are slow.** The load average fields describe what the machine was doing; the
  runnable peak and the applied core count exist because the average is too slow to judge a 30 second
  test on its own.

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

If a background run reports no data, check the unit's own logs first:

```bash
systemctl status wattpulse.service
journalctl -u wattpulse.service -n 50 --no-pager
```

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
make test          # every suite: core, readers, features, every sink, Prometheus, cost (CLI and PWA)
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
