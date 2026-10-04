# Readers

A reader is how WattPulse learns what a machine can tell it. Each one is a file in
`lib/readers/` with two functions and a name, and every reader fills the same
variables. Supporting new hardware therefore means adding one file: no other file
in the tool changes, because the loader globs the directory and the contract is
the variables, not the call sites.

| Reader | Reads |
| :--- | :--- |
| `10-sysfs.sh` | The power supply class: voltage, charge, current, capacity health, cycles, adapter rating, mains presence |
| `20-upower.sh` | `upower -i`, for drivers that publish nothing usable in sysfs, notably Apple SMC on a T2 Mac |
| `30-vcgencmd.sh` | Raspberry Pi firmware throttle and under-voltage flags |
| `40-nut.sh` | A UPS through NUT (`upsc`) or apcupsd (`apcaccess`) |
| `50-hwmon.sh` | Motherboard rails through hwmon, with the driver's own critical limits |
| `60-cpufreq.sh` | Clock ceiling, hardware ceiling, governor, turbo switch and throttle counters, plus package power from RAPL. Context only |

## The contract

```bash
reader_<name>_detect()   # 0 when this reader has something to say
reader_<name>_read()     # fills the variables, returns 0 on success
```

A reader that publishes no rail and cannot stand on its own also defines:

```bash
reader_<name>_context_only()   # 0 means "I only add context"
```

This is what `60-cpufreq.sh` does. A desktop with no battery in it publishes clock
and throttle state, and without this a machine there is nothing to measure on
would be reported as healthy.

File names carry a number so the load order is deterministic:
`30-vcgencmd.sh` defines `reader_vcgencmd_detect` and `reader_vcgencmd_read`.

### Primary variables

These describe the rail itself. The **first** reader to produce a voltage becomes
the primary rail, so a battery beats a UPS beats a wall adapter, and what a later
reader sets for these fields is discarded.

| Variable | Meaning |
| :--- | :--- |
| `PS_VOLT_UV` | Voltage now, microvolts. 0 when unknown |
| `PS_VOLT_FLOOR_UV` | The rail's critical floor, microvolts |
| `PS_NOMINAL_V_UV` | The rail's nominal voltage, microvolts |
| `PS_STATE` | charging, discharging, full, not charging |
| `PS_PERC` | Charge percentage, or empty when the hardware has none |
| `PS_CURRENT_UA` | Current now, microamps |
| `PS_POWER_MW` | Power now, milliwatts, or empty when unknown |
| `PS_HEALTH_PCT` | Full charge against design capacity, basis points |
| `PS_CYCLES` | Cycle count |
| `PS_ONLINE` | Mains or USB-C PD present, `"0"` or `"1"` |
| `PS_SUPPLY_NAME` | What to call this rail in the dashboard |

Use microvolts, microamps and milliwatts. Millivolts per hour is how hwmon
publishes, and multiplying by 1000 is one of the two unit bugs this codebase has
already had.

### Context

Everything else goes through `wp_ctx`, keyed by `<reader>_<key>`:

```bash
wp_ctx ups_on_battery 1
wp_ctx throttle_reason_now "under-voltage + frequency capped"
```

Context is merged across readers, so a reader that cannot see something leaves
another reader's value alone rather than blanking it. Context keys become payload
fields, the dashboard lines and `--doctor` rows, so name them like you want them
to read.

Two traps worth knowing:

- The separator is an underscore, not a dot. Look them up with
  `wp_ctx_get <reader>_<key>`; these keys are JSON field names, where a dot would
  imply a nested object that is not there.
- `wp_ctx` is called inside the reader, after `wp_ctx_reset` has run. Record
  context as you read it, not afterwards.

### Clearing

The framework calls `reader_reset` before every reader, so a reader always starts
from an empty set of variables. An attribute that stops being published therefore
disappears rather than showing the previous sample's value and reporting a fault
that has healed.

## Ordering

By default the readers run in file order and the first with a voltage wins. To
change that:

```bash
WATTPULSE_READER_ORDER="nut sysfs" ./wattpulse.sh
```

Naming a UPS before the laptop battery is the case that matters: it reports the
mains input and whether the UPS has taken over, which is what a home lab needs to
know about a flaky line.

`--doctor` lists which readers detected hardware, and `--probe` reports the same
thing as JSON for comparing a fleet.

## Writing one

A reader that measures one thing and records the rest as context is short:

```bash
#!/usr/bin/env bash
# WattPulse reader: whatever this file measures.

reader_example_detect() {
    [[ -r /sys/example/flag ]]
}

reader_example_read() {
    local raw=""
    [[ -r /sys/example/value ]] && read -r raw < /sys/example/value
    [[ $raw =~ ^[0-9]+$ ]] || return 1

    PS_VOLT_UV=$(( raw * 1000 ))          # millivolts to microvolts
    PS_NOMINAL_V_UV=5000000
    wp_ctx example_raw "$raw"
    return 0
}
```

Three rules that the existing readers follow, and that a new one should too:

1. **Return non-zero when you have nothing.** A reader that cannot read its
   hardware must fail, so the framework moves on. Returning 0 with empty variables
   claims the machine is fine when it is actually silent.
2. **Do not shell out per sample unless you must.** sysfs is one `read()` per
   attribute. A reader that forks becomes the reason the sampling loop is slow.
3. **Do not make a verdict.** A reader reports what it sees. Deciding whether that
   is a fault belongs to `compute_verdict`, so every cause stays in one place and
   gets one consistent explanation.

## Testing one

Add a fixture tree and a case to `tests/readers/run-reader-tests.sh`. Point the
tool at the fixture with `WATTPULSE_READER_ORDER`, so the test proves what that
reader sees rather than what the machine running the suite happens to have:

```bash
mkdir -p tests/fixtures/mydevice/power_supply
printf '12000000\n' > tests/fixtures/mydevice/power_supply/value
```

`tests/fixtures/recorder.py` is a small HTTP recorder, so a sink can be tested by
pointing it at a local port and asserting on what arrived. The fakes in the test
suites (`fakebin/vcgencmd`, `fakebin/upsc`, `fakebin/mosquitto_pub`) show the
pattern for anything that needs an external command: a shell script that prints
canned output, placed on `PATH`.
