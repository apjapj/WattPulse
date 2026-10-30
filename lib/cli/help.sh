#!/usr/bin/env bash
# WattPulse: Usage text.
# Sourced by wattpulse.sh, never executed directly. Shares its global state.
#
# shellcheck disable=SC2034
# The module split runs on one set of globals: a variable assigned in one file is
# read by another, which shellcheck cannot see without -x. Every SC2034 here is
# therefore a false positive, so the check is disabled for the file rather than
# with a growing list of line level exceptions.

# ---------------------------------------------------------------------------
# Help.
# ---------------------------------------------------------------------------
show_help() {
    banner
    printf '\n'
    cat << EOF
Universal Linux power diagnostics with sag analysis and dashboard sinks.

USAGE: ${0##*/} [OPTION]

BASIC:
  -h, --help             Show this help menu and hardware diagnostic tips.
  -v, --version          Show version.
  -c, --config FILE      Load settings from FILE (see docs/CONFIGURATION.md).
  -i, --interval SEC     Sampling interval in seconds (default ${WATTPULSE_INTERVAL}).

RUN CONTROL:
  -t, --timer SEC        Run for SEC seconds then print the summary and exit.
                         0 means run until interrupted.
  -s, --stress           Run a CPU load test during the session.
      --stress-secs SEC  Load test duration (default ${STRESS_SECS}).
      --once             Take a single reading, print JSON, then exit.
      --no-journal       Do not follow the system journal.
      --no-dim           Do not suspend OS idle dimming or blanking.

OUTPUT:
  -l, --log-file         Save a timestamped text log of the session.
  -o, --report FILE      Write a JSON report at the end ("-" for stdout).
      --jsonl FILE       Stream one JSON object per sample ("-" for stdout).
      --metrics FILE     Write Prometheus text for the node_exporter
                         textfile collector, atomically, every sample.
      --no-color         Disable ANSI colour.
      --quiet            Log lines only, no dashboard (for systemd or cron).

HISTORY:
      --history          Append one row a day to the health history.
      --track-charge     Remember the last charge reading, so a later --once can
                         publish a charge rate. Implied by --history.
      --no-history       Never write history, even if configured to.
      --tag NAME         Label this session's history row, for example dock.
      --report-history   Print the history table, trend sparklines and drift.
      --compare A,B      With --report-history, compare two labels' medians.
      --list-tags        List the labels in the history with their row counts.
      --days N           Window for --report-history (default 90).

DIAGNOSIS AND SETUP:
      --explain          Plain English verdict with steps to take, then exit.
      --probe            Hardware profile as JSON, for comparing a fleet.
      --test-sink NAME   Send a synthetic fault to one sink and report delivery.

RUNNING COST:
      --cost             Estimate what running a device costs per day, month and
                         year. Works with a sticker value, no hardware needed.
      --watts W          Draw for --cost. Default: this machine, measured now.
      --hours H          Hours per day the device runs (default 24).
      --year-days D      Days per year it runs (default 365).
      --price P          Price per kWh, in your currency.
      --efficiency PCT   Adapter efficiency, so cost uses the wall draw.

EXTERNAL MONITORING:
      --plugins "A B"    Enable sinks by name, for example: "influxdb ntfy".
      --plugin-dir DIR   Extra directory searched for sinks.
      --no-plugins       Disable all sinks, ignoring the config file.
      --list-plugins     List available sinks with their subscription lists.

DIAGNOSTICS:
      --doctor           Report hardware, readers, tools, config and sink status.
      --selftest         Run internal arithmetic and parsing checks.
      -j, --json         With --doctor or --cost, print JSON.

VOLTAGE "FLOOR" REFERENCE:
  Model                Typical Full | Critical Floor | Recommended
  ------------------------------------------------------------------------
  MBP 15" (2015)       ~12.0V - 12.6V |    ~10.8V     | 85W MagSafe 2
  MBP 13" (2015)       ~11.5V - 12.1V |    ~10.5V     | 60W MagSafe 2
  MBA 13" (2015)       ~8.0V  - 8.6V  |    ~7.2V      | 45W MagSafe 2
  Raspberry Pi 4 / 5   ~5.0V          |    ~4.63V     | 3.0A USB-C PD

  The floor is read from the driver when it publishes one (voltage_min on
  USB-C PD sources) and otherwise derived as WATTPULSE_FLOOR_RATIO of nominal.

DIAGNOSTIC LOGIC:
  1. VOLTAGE SAG: drop under load relative to the idle rail. Sag above
     WATTPULSE_SAG_WARN_PCT indicates a supply or battery that cannot hold its
     voltage under load (brownout). Only measured when a sample was taken under
     load, so a session without a load test makes no sag verdict.
  2. HANDSHAKE/CONNECTION: when sag stays below WATTPULSE_SAG_INFO_PCT but the
     kernel logs power state changes, the fault is physical: dirty or bent
     connector pins, a cracked cable, or a failing DC port.
  3. CAPACITY: full charge measured against the design capacity. Below
     WATTPULSE_HEALTH_WARN_PCT the cells, not the adapter, are the problem.
  4. CRITICAL FLOOR: voltage below the absolute floor of the rail is a fault
     regardless of percentage, which is what a Raspberry Pi under-voltage
     report is.
  5. THE CHARGER AND THE PACK: an adapter that cannot keep up (still
     discharging on mains under load, or drawing more than its rating), a pack
     that will not take a charge, and a USB-C source that keeps renegotiating
     are each reported by name rather than as a generic brownout.
  6. RAIL NOISE: ripple above WATTPULSE_RIPPLE_WARN_PCT of the mean voltage,
     which a drying capacitor shows while the average still looks correct.

VERDICT CAUSES (the verdict_cause field, and what --explain says about each):
  sag                 the rail collapses under load
  adapter_undersized  on mains, under load, yet still discharging
  capacity            cells worn against design capacity
  floor               below the rail's own critical limit
  ripple              the rail is noisy while its average looks correct
  charge_stalled      on mains, charging, under load, charge state not moving
  pd_flapping         a USB-C source keeps renegotiating its voltage
  undervoltage_flag   the firmware reports under-voltage now, no rail to compare
  mains_unstable      a UPS is on battery, so the input is not holding
  connection          power state changed with the voltage steady

READERS:
  Every source of truth is a reader in lib/readers. Dropping a file in adds
  hardware support with no change anywhere else. WATTPULSE_READER_ORDER forces
  the order, for example "nut sysfs" to prefer a UPS over a laptop battery.
  Readers: sysfs, upower, vcgencmd (Pi throttle flags), nut (UPS), hwmon (rails),
  cpufreq (clock ceiling, throttle counters; context only).

EXIT CODES:
  0 healthy   1 fault (brownout, capacity, undersized adapter, stall, noise)
  2 intermittent connection or renegotiating USB-C source
  3 usage, configuration or no data
EOF
}
