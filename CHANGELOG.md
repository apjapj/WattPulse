# Changelog

All notable changes to WattPulse are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
semantic versioning.

## 4.11.2

### Fixed

- **vcgencmd throttle bits were misread; sticky bits were reported as current.** After a
  supply dip (`0x50000`) the Pi was reported as thermally limited and throttled now, and
  under-voltage history was never reported. Bits 0-3 now feed the `_now` fields and
  `vcgencmd_throttle_reason_now`; bits 16-19 feed the since-boot fields.

### Added

- `vcgencmd_frequency_capped_seen`. `vcgencmd_frequency_capped` stays, with the same value.

## 4.11.1

The shipped services could not start.

### Fixed

- **Every shipped systemd unit stopped with `HOME: unbound variable`.** A system service
  has no `HOME` unless its unit sets `User=`, and the script assumed one. Without it,
  history and charge state now go to `STATE_DIRECTORY`, or `/var/lib/wattpulse`, and the
  per-user config and sink directories are not searched.
- `wattpulse-check.service` and `wattpulse-metrics.service` did not name
  `/etc/wattpulse.conf`, so sink credentials there were never read. The check unit also
  now has `StateDirectory=wattpulse`, without which a fresh machine had nowhere to put
  its history.
- `make install` did not install the bash completion, and told you to copy the example
  config from a path it was not installed to.
- The completion did not know the `--cost` options.
- The documentation now matches the code on the order of the diagnostic checks, journal
  access for a service, the sink settings, and what the MQTT last will does not do.

## 4.11.0

The sinks, checked against their own APIs: two of them could not deliver what they
claimed, and the Uptime Kuma one now reports the round-trip time it was asked for.

### Added

- **A running cost calculator.** `--cost` turns watts, hours and a price into
  energy and money per day, month and year. It takes `--watts`, `--hours`,
  `--year-days`, `--price` and `--efficiency`, works without hardware on a label
  value, falls back to this machine's measured power, and prints JSON with
  `--json`. The tariff and currency can come from
  `WATTPULSE_ENERGY_PRICE_MILLI_PER_KWH` and `WATTPULSE_CURRENCY`.
- **An installable cost calculator PWA.** `web/` is a static, offline web app with
  the same arithmetic as `--cost`, guarded by the shared cases in
  `tests/cost/cases.tsv`. No backend, no account and no analytics.
- **Uptime Kuma round-trip time.** The `ping` Kuma graphs is the measured round
  trip of the previous push to the same URL, because a push cannot carry its own
  timing. It is stored per URL under `$TMPDIR` and turned off with
  `WATTPULSE_UPTIMEKUMA_PING=0`; the first push of a fresh state carries no ping
  rather than an invented number.

### Docs

- The README now opens with a quick start, explains the verdicts and the vocabulary
  (sorted A to Z), and collects realistic use cases. New sections explain how to read
  a power supply label and how to work out what a device costs to run. Background
  operation has its own guide in [docs/SERVICE.md](docs/SERVICE.md), and the
  release-by-release notes moved to [docs/HISTORY.md](docs/HISTORY.md).

### Fixed

- **A loaded sag was reported when no load was ever applied.** `sag_loaded_pct` fell
  back to the overall session drop, which on a discharging pack is charge rather than
  sag, and the under-load threshold was applied to it. Worse, the load test started
  before the first sample, so every sample was a loaded one and the fallback was the
  only path there was. A load test now takes one idle baseline before the load starts,
  the loaded figure is null (and the metric absent) when nothing was measured under
  load, and no sag verdict is made from a fallback. The history file keeps its
  documented numeric fallback, marked by `samples_load`, because the comparison
  feature reads it; the live payload does not.

- **A correctly sized adapter was called undersized.** The draw is milliwatts and the
  rating is watts, and the comparison used them raw, so any machine drawing more than
  about a watt was reported as `adapter_undersized`. The rating is converted before
  the comparison.
- **`power_now` was read as milliwatts.** The driver publishes microwatts, so every
  derived power figure was 1000 times too large. It is converted on read, like the
  `voltage_now * current_now` path already was.
- **`minutes_to_full` was 16.67 times too large.** MicroWh over milliwatts is
  thousandths of an hour, not minutes.
- **`--history` ignored `WATTPULSE_HISTORY` from the config file**, because the path
  was captured during argument parsing, before the file was read. It is resolved
  after the config file now, and `--no-history --history` still ends enabled.
- **`--doctor` printed `sysfs selected: no` and `mains detected: no online flag`** on
  working hardware, because those lines were printed before the first read. The read
  now happens first, and a supply of type `Mains` counts as mains presence only when
  its `online` attribute is `1`.
- **A Raspberry Pi under-voltage flag was published as `on_battery`.** That field is
  the UPS signal; the firmware flag is already reported as
  `vcgencmd_under_voltage_now`.
- **Uptime Kuma recorded every fault as `up`.** Its push API reads `status` and
  `msg` from the query string and ignores the request body, so the JSON body the
  sink posted was discarded and the monitor applied its `up` default. The sink now
  sends query parameters, and `session_start` is `up` rather than the unsupported
  `pending`.
- **The MQTT last will was not registered with `WATTPULSE_MQTT_RETAIN=0`.** The
  retain flag was baked into the base argument list and the will registration
  sliced the last element off to remove it, which deleted the value of `-q`
  instead when retention was off. The flag is now applied per publish, and the
  will is marked retained when retention is on. It still does not detect a dead
  host, because `mosquitto_pub` disconnects cleanly and the will is discarded;
  use `WATTPULSE_MQTT_EXPIRE_AFTER` for that.
- **NUT status was matched by substring.** `OL` was found inside any driver
  specific status text; the `OB` flag is now matched as a whole word, like the
  apcaccess path already did.
- The help text's diagnostic list now has the same six checks as the README
  (critical floor and charger/pack were missing), and `--explain` keeps its step
  numbering when the adapter rating is unknown.
- **Every load average was published ten times too small.** The load figures are
  kept in tenths, and were formatted with the basis point helper, so 3.8 read as
  0.38 in `--once`, the dashboard, `--explain`, the payload and the Prometheus
  metric. They use a tenths formatter now, and the contamination test agrees with
  the rule the tool actually applies.
- The InfluxDB nanosecond assertion no longer hardcodes the leading digits of the
  clock on the day it was written, so the suite does not go red as time passes.

## 4.10.1

The Home Assistant integration, checked against Home Assistant's own documentation and source.

### Fixed

- **The Verdict sensor was never created.** Home Assistant rejects `options` on an MQTT
  sensor unless `device_class` is `enum`, and skips the entity. It is now set.
- **The Power problem sensor could not leave `unknown`.** A JSON `true` reaches the
  template as `True`, which is not the `true` the sensor was told to expect, and the
  comparison is exact. The state is now `ON` or `OFF`.
- **Power problem was on at the start of every session**, because `UNKNOWN` counted as
  not healthy. Only a `BROWNOUT` or `INTERMITTENT` verdict raises it now.
- The power, voltage and charge sensors carry `device_class` `power`, `voltage` and
  `battery`, which the energy dashboard needs.
- The shipped Home Assistant files used entity ids Home Assistant does not generate;
  discovered entities are prefixed with the device name. The blueprint used inputs
  inside templates, which is not allowed, and a delay that dropped the recovery
  trigger. The energy template nested a list and built a fake kWh figure from a maximum.
  All three are rewritten.
- The documentation said a stopped machine goes unavailable through the last will. It
  does not: `mosquitto_pub` disconnects cleanly, so the will never fires.

### Added

- `WATTPULSE_MQTT_EXPIRE_AFTER`, which sets `expire_after` on every discovered entity so
  Home Assistant marks them unavailable after that many seconds of silence. This is how a
  machine that stopped reporting is noticed.
- `docs/HOMEASSISTANT.md`: setup, the entities and their ids, and worked use cases for a
  laptop server, a Raspberry Pi, a UPS, a dock, battery wear, a fleet and a silent machine.
- Documentation brought in line with the code: the README, `--help`, the configuration
  reference, the payload reference and the man page.

## 4.10.0

Every sink tested for real, which found two that could not have worked.

### Added

- **`tests/sinks/run-sink-tests.sh`**: all eleven sinks run for real against stub
  `curl` and `mosquitto_pub`, with no network and no credentials. Each one is checked
  for describing itself, for reporting "unconfigured" with exit 78, for surviving a
  payload with no optional fields, and for what it actually puts on the wire when the
  hostname carries the delimiters of every format involved. Until now the sinks had
  no tests of their own at all: `--test-sink` proves the plumbing and nothing about
  the sink.
- `wp_tag_value`, `wp_topic_segment` and `wp_url_segment` in `lib/common.sh`, for
  values that land in the structure of a message rather than its content. `influxdb.sh`
  and `mqtt.sh` use them; a newline in an InfluxDB tag splits one record into two and
  a slash in a hostname adds an MQTT topic level, both silently.

### Fixed

- **Discord notifications could not have worked.** The embed colour was written as
  `0xe74c3c`, which is not a number in a JSON body, so every request was rejected with
  a parse error while the sink reported success. Decimal now.
- `wp_json_escape` in the sink library replaced only newlines with a space. Any other
  control character, a tab or a carriage return, was emitted raw into a JSON string,
  which is not valid JSON.
- `wp_field` truncated any value containing a comma, silently, so a sink reporting a
  hostname with a comma in it reported everything before the comma. It uses jq when jq
  is there, and the text fallback now refuses to invent an answer rather than return
  a plausible wrong one.

## 4.9.0

The sysfs reader, in pieces rather than as one long function.

### Changed

- `reader_sysfs_read` was 178 lines and is now seven named functions:
  `sysfs_select_rail`, `sysfs_pd_source`, `sysfs_read_kind`, `sysfs_read_energy`,
  `sysfs_read_power`, `sysfs_read_renegotiation` and `sysfs_read_mains`. The order
  they run in is unchanged and `reader_sysfs_read` is still the contract entry point,
  so nothing outside this file is affected. Output is byte identical on every fixture.
- Power derived from voltage and current moved out of the attributes pass into
  `sysfs_read_power`, where it belongs. It was three lines in the wrong function.

### Added

- Four reader tests that call the new pieces individually, in a subshell that has
  sourced the tool's libraries so they are the functions the tool actually runs. A
  fault inside one part used to mean reading the whole reader.

### Fixed

- A test asserted that the machine running the suite was idle. It was not always
  idle, so the suite failed on a loaded machine, which is the same class of mistake
  as the ones this release exists to remove. The contamination rule is now asserted
  against both of its answers.

## 4.8.0

The charge rate, in the mode people actually use to check it.

### Added

- **`--track-charge`.** A charge rate is a delta between two readings and `--once` is
  one reading, so `charge_rate_pct_hour` was permanently null in the mode used for a
  quick check, on a feature whose whole purpose is that number. One small file
  remembers the last reading and its timestamp, and a later run measures the rate
  across the two. Implied by `--history`, which already asks for the same consent and
  keeps its file in the same place.
- `WATTPULSE_CHARGE_STATE` and `WATTPULSE_CHARGE_RATE_MAX_AGE`, and
  `charge_rate_cross_run` in the payload so anything averaging rates can tell a rate
  measured across two runs from one measured within a run.

### Fixed

- A fake clock left switched on in the feature suite leaked into every later section,
  where time stopped advancing as the test expected. The failure surfaced far from the
  cause, in the charge-rate test. A guard now fails the suite if the clock is not turned
  off as many times as it was turned on.
- A test helper read boolean `false` back as `null`; jq's `//` treats false as absent.
  Recorded under 4.7.0, where it was found.

## 4.7.0

The load behind a sag figure, which is the one measurement that was quietly wrong.

### Changed

- **The load test no longer takes every core.** It used `stress-ng --cpu $(nproc)`,
  which competes with whatever the machine was already doing, so the sag figure became
  a measurement of the test as much as of the supply. One core is now left free on
  anything with more than one, and `WATTPULSE_LOAD_CPUS` overrides it, including to
  use every core on purpose. The dashboard and summary say how many were used and how
  many were left alone.
- **The load average is no longer reported on its own.** It is the machine's figure,
  so a build running during the test was indistinguishable from the test working. New
  fields: `load_cpus`, `load_cpus_total`, `load_cpus_reserved`, `load_running_max`,
  `load_avg_before` and `load_contaminated`, with metrics
  `wattpulse_load_cpus`, `wattpulse_load_cpus_total`, `wattpulse_load_running_max` and
  `wattpulse_load_contaminated`.

### Added

- **An instantaneous load reading.** The one minute average takes about a minute to
  respond, so a thirty second test barely moves it and a saturated machine looks lightly
  loaded. `load_running_max` reads the runnable count from `/proc/stat`, which has no lag.
- **`load_contaminated`**, set when the machine was already busy before the test
  started. Reported rather than treated as a fault, because the right response is to
  repeat the measurement. The summary and `--explain` say the sag figure carries that
  demand too, and `WattPulseLoadContaminated` fires as informational.

### Fixed

- A test helper read boolean `false` back as `null`, because jq's `//` treats false as
  absent and substitutes the fallback. Every boolean assertion in the feature suite was
  passing for the wrong reason.

## 4.6.0

`--compare` can now say it does not know.

### Fixed

- **The comparison concluded things it had not earned.** It ended with a fixed line
  saying that a gap of a couple of percent between two tags is a real difference and
  not measurement noise. That was printed whatever the data was: one session per
  label and it said the same thing as two months of sessions. It now prints the gap
  explicitly, the spread inside each group, and a verdict that is computed from
  those two numbers. A gap only reads as real when it is wider than the movement
  inside a group on its own, and fewer than three sessions in the thinnest group is
  reported as not enough to tell rather than as an answer.
- **`sag_loaded_pct` mixes two quantities.** It falls back to the overall sag when a
  session took no load test, which is right for a single reading and wrong in a
  column that later gets averaged. The history file now records how many loaded
  samples each row came from, and the comparison leaves the other rows out. When
  only some labels recorded a load test no comparison is made at all, because one
  group measured under load and the other at idle are not two points on one scale.
- Column positions are looked up by name rather than hard coded. The tag column was
  already found this way in one reader and assumed to be the last field in another,
  which broke the moment a second column was appended after it.

### Added

- `samples_load` as the last history column, appended rather than inserted, so a file
  written before it existed still parses.

## 4.5.0

The 4.3 features were measured but not acted on. This makes them alert, and
fixes three ways the tests could pass on one machine and fail on another.

### Added

- **Verdict causes now alert.** Until now only under-voltage and a floor breach
  emitted a `threshold_breach`. Every other cause moved the verdict and the exit
  code and then said nothing: a rail sagging under load, a charger that cannot
  keep up, a worn pack that will not take a charge, a dock that keeps
  renegotiating, a UPS on battery, rail noise. All of those now alert once on the
  way up and send `recovered` on the way down.
- **Per cause alert cooldown.** The cooldown was keyed on the event name, so one
  fault inside the window silently suppressed a different one. A flapping
  connector no longer stops a stalled pack from being reported.
- **Four alert rules**: `WattPulseChargeStalled`, `WattPulseThrottledUnderLoad`,
  `WattPulseClockHeldDown` and `WattPulseTurboDisabled`.
- **Two metrics the new rules need**: `wattpulse_clock_hardware_mhz`, so a clock
  that is merely *at* its ceiling is not mistaken for one held down, and
  `wattpulse_turbo_disabled`, so a deliberate cap is not reported as a fault.
- **Eight Grafana panels** for the 4.3 metrics: charge rate, time to full, charge
  stalled, clock ceiling against the hardware, package power, throttle events,
  capacity lost, and the turbo switch.
- **A test clock.** `tests/fixtures/clock` holds a `date` and a `sleep` sharing one
  counter, so the tests that are about elapsed time no longer sleep for real
  seconds. A charge rate is a delta between two readings, a stall is N samples of
  no movement, and a throttle delta is a counter that moved; all three produced
  the same answer on a fast machine and a different one on a loaded one.
- CI does a staged `make install` and runs the installed binary, and checks every
  module the entry point asks for was installed.

### Changed

- Worn capacity is deliberately not alerted on. It is a purchase decision rather
  than an urgent fault, and paging on it every session is how people learn to
  ignore alerts. `wattpulse_capacity_lost_wh` is on the dashboard instead.

### Fixed

- `make install` failed under `DESTDIR` because the systemd unit directory was
  never created, so a packaged install stopped halfway with an error that looked
  like a permissions problem.
- A function whose last statement is an `&&` or `||` chain returned the status of
  that test rather than a value of its own. It cost an afternoon once already: a
  chain added to `exposition_text` returned 1 and took the whole sample down with
  it. Four functions did this and are now explicit.
- Two new checks in the core suite, both of which catch a mistake that otherwise
  passes silently: no function may end on a bare conditional, and no comment may
  sit inside a line continuation. A comment after a trailing backslash is not a
  comment, it comments out the rest of the command, which is invisible when the
  output is redirected.
- A check that every metric named by the shipped alert rules and the dashboard is
  actually exported. An alert on a metric nothing publishes never fires, and a
  panel on one shows an empty graph forever.

## 4.4.0

The library is arranged by concern. No behaviour changes: the same tests, the
same output, the same exit codes.

### Changed

- `lib/` is now split into directories named for what they hold: `core/`,
  `readers/`, `events/`, `sinks/`, `ui/`, `cli/` and `modes/`. Finding the code
  that draws a line, parses an argument or writes a metric no longer means
  reading four files to work out which one is responsible.
- `lib/events.sh` was four concerns in one file: journal capture, payload
  assembly, plugin discovery and dispatch, and the file writers. It is now
  `lib/events/journal.sh`, `lib/events/payload.sh`, `lib/sinks/plugins.sh`,
  `lib/sinks/dispatch.sh` and `lib/sinks/writers.sh`.
- `lib/render.sh` is now `lib/ui/dashboard.sh`, `lib/ui/process.sh` and
  `lib/ui/summary.sh`.
- `lib/history.sh` held four modes and is now `lib/modes/history.sh`,
  `lib/modes/compare.sh`, `lib/modes/explain.sh`, `lib/modes/test-sink.sh`,
  plus `lib/modes/doctor.sh`, `lib/modes/plugins-mode.sh` and
  `lib/modes/selftest.sh` which came out of `lib/cli.sh`.
- `lib/cli.sh` is now `lib/cli/help.sh` and `lib/cli/args.sh`.
- The defaults and every runtime global moved out of `wattpulse.sh` into
  `lib/core/state.sh`, so the entry point is only the entry point. That file is
  also the honest answer to "what is this tool holding between samples".
- `lib/measure.sh` moved to `lib/core/measure.sh`.

### Notes

- `lib/common.sh` deliberately stays where it is. It is also the sink SDK that
  third party plugins source, so its path is part of a published contract and
  cannot move.
- Modules are sourced in a loop, which shellcheck cannot follow, so `wattpulse.sh`
  and each module declare the same SC2034 exemption the modules already had.
- `make install` and the CI parse check follow the tree rather than an
  enumeration, so adding a module no longer means remembering to add it in two
  more places.

## 4.3.0

Why the clocks moved, what the pack is doing, and what the wear costs. A sag
number on its own cannot tell you whether the machine was throttled, whether the
charger is keeping up, or whether the battery is simply old.

### Added

- **Throttle attribution**, in a new `lib/readers/60-cpufreq.sh`: clock ceiling,
  hardware ceiling, current frequency, governor, energy performance preference,
  the firmware's own `no_turbo` switch, the core and package throttle counters,
  and a per interval delta of those counters. Payload fields
  `cpufreq_cpu_*`, a `throttle_reason` of `none`, `clock_capped`,
  `turbo_disabled`, `throttled` or `undervoltage`, and metrics
  `wattpulse_clock_max_mhz`, `wattpulse_package_power_w`,
  `wattpulse_throttle_count` and `wattpulse_throttled_now`. Package power is read
  from RAPL where the kernel exposes it. Both spellings of the throttle counters
  are checked, since reading only one finds nothing on about half of kernels.
- **USB-C renegotiation detection.** A voltage move of more than 20 mV on a USB
  source is a renegotiation, `WATTPULSE_PD_FLAP_MAX` of them is an unstable link,
  and it is reported as `pd_flapping`. A cable or charger end that cannot hold
  the link is the cause, and this is how it shows up before it browns out.
- **Charge rate, time to full and stall.** `charge_rate_pct_hour` as percent of
  capacity per hour and `minutes_to_full`, read from `energy_now` or `charge_now`
  because the reported percentage is too coarse to time. A rate of zero is
  published as a measurement rather than as a missing value.
  `WATTPULSE_CHARGE_STALL_SAMPLES` samples with the charge state not moving, while
  charging on mains under load, is a stall, reported as `charge_stalled`.
- **Capacity loss and its cost.** `capacity_lost_wh` from full against design
  capacity, and `capacity_cost` from `WATTPULSE_CAPACITY_COST_MILLI_PER_WH`.
- **Labelled history.** `--tag`, `--compare A,B` and `--list-tags`, with medians
  per group. One row per day per label, so a dock and undock comparison works on
  the same day. The label is the last column and characters outside a conservative
  allow list become one underscore, so no label can shift a CSV column. A history
  file written before the column existed still reads.
- `WATTPULSE_CAPACITY_COST_MILLI_PER_WH`, `WATTPULSE_CHARGE_STALL_SAMPLES` and
  `WATTPULSE_PD_FLAP_MAX`.

### Changed

- A reader may now declare itself context only, meaning it cannot on its own make
  a machine measurable. cpufreq does: a desktop with no battery in it publishes
  clocks and throttle state, and counting that as hardware found would report a
  machine there is nothing to measure on as healthy. `--doctor` and the startup
  warning now say so explicitly.
- The charge rate no longer needs a two second minimum interval, which at the
  default one second sampling interval meant it was never published at all.

### Fixed

- A measured charge rate of zero was reported as `null`, hiding the one value that
  identifies a pack at the end of its life.

## 4.2.0

Prometheus done properly, and two things that make a sag number trustworthy.

### Added

- `# HELP` and `# TYPE` on every metric. Without a type Prometheus treats a series
  as untyped, and `rate()` and `increase()` do nothing useful with it.
  `wattpulse_events_total` is declared as a counter with the required `_total`
  suffix, so alerts can compute a rate over kernel power events.
- One metric definition table, in `lib/common.sh`, used by both the tool and the
  pushgateway sink. The previous version kept the list in both places with a test
  comparing them, which is a test that fails only after someone adds a metric and
  forgets the other list.
- `wattpulse_info` and `wattpulse_verdict` as info metrics carrying the verdict as a
  label, plus `wattpulse_up` and `wattpulse_write_age_seconds`.
- Rail noise: `wattpulse_ripple_mv`, the standard deviation of the readings, and a
  `ripple` verdict cause. A supply with drying capacitors shows noise while its
  average voltage still looks right, which is the failure that stays invisible until
  it browns out. Integer square root, since bash has no floating point and `bc` is
  gone.
- Load validity: `wattpulse_load_avg` and `load_sustained`, plus `ripple_mv`,
  `ripple_pct`, `load_avg`, `load_under_test` and `load_sustained` in the payload. A
  stress test that gets thermally throttled part way through applies less load at the
  end, so a rail that sagged early and recovered flatters itself. The summary now
  says when a load was not sustained.
- `packaging/node_exporter/`: a node_exporter unit, a Prometheus scrape config and
  alert rules, including the staleness rule.
- A conformance suite for the exposition format: every sample line valid, a type
  before every first sample, no duplicate series, counters suffixed, label values
  escaped, mode 0644, and a round trip against a real node_exporter binary when one
  is available.
- CI fetches node_exporter, verifies the publisher's checksums, and runs the
  conformance suite against it.

### Fixed

- **The metrics file was written mode 0600.** `mktemp` creates 0600 and the rename
  preserves it, so node_exporter, running as its own user, skipped the file in
  silence. Every metric would have been missing with nothing to show for it.
- **Staleness was documented wrong.** The claim was that node_exporter expires a
  textfile by age. It does not: `--collector.textfile.max-age` was removed years
  ago. What exists is `node_textfile_mtime_seconds` and
  `node_textfile_scrape_error`, so that is what the alert rules use. A stopped
  WattPulse keeps serving its last values, which is the failure mode this tool is
  supposed to prevent, so it now has an alert of its own.
- A metric with no help or type wrote a partial file instead of refusing to write
  one, which loses metrics silently rather than visibly.
- `integer_sqrt` was accumulating digits rather than taking a root, so ripple read
  119583 mV on a 400 mV wobble.
- The Prometheus renderer treated the host label as a metric and refused to write
  anything.
- The tool did not source the shared renderer, so `--metrics` produced a file with
  one byte in it and no error.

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
  node_exporter already serves the file, so there is no port and no second daemon.
  The staleness claim in this release was wrong: current node_exporter has no age
  limit on textfiles, so a stopped WattPulse keeps being served at its last value.
  Corrected in 4.2.0.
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