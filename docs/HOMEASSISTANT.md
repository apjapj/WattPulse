# WattPulse and Home Assistant

WattPulse answers a question Home Assistant cannot answer by itself: is the power
supply behind this machine actually healthy? Home Assistant is then a good place for
the answer to go, because it already knows who to tell, what to switch off, and how
to keep a year of history.

There are two ways in, and this page covers both, then the situations they suit.

| | `mqtt` sink | `homeassistant` sink |
| :--- | :--- | :--- |
| How it reaches Home Assistant | An MQTT broker, with discovery | The REST state API |
| Setup | A broker and the MQTT integration | A long lived access token |
| What appears | One device per host, twelve entities | One entity, `sensor.wattpulse`, with attributes |
| Several hosts | Yes, a device each | One entity name per host, which you choose |
| Use it when | You want sensors, history and the energy dashboard | You want one verdict and no broker |

If you are unsure, use `mqtt`. It is the one the rest of this page is built around.

## Setting up the `mqtt` sink

You need a broker that Home Assistant is already connected to (the Mosquitto add-on
is the usual one) and `mosquitto_pub` on the machine being monitored
(`apt install mosquitto-clients`).

```bash
export WATTPULSE_MQTT_HOST=homeassistant.local
export WATTPULSE_MQTT_USER=wattpulse
export WATTPULSE_MQTT_PASS=...
./wattpulse.sh --test-sink mqtt
```

`--test-sink` publishes a synthetic fault, which is the quickest way to see the
device appear, and the quickest way to find out the credentials are wrong. After
that, put the settings in `wattpulse.conf` (mode 0600), not on the command line.

Then run it in one of three shapes, depending on how the machine is used:

```bash
# A heartbeat: the sensors update every minute for as long as it runs.
WATTPULSE_MQTT_SAMPLES=1 ./wattpulse.sh --quiet -t 0 -i 60 --no-journal --plugins mqtt

# A scheduled check: a 2 minute load test each night, results when it ends.
./wattpulse.sh --quiet -s -t 120 --plugins mqtt          # from cron or a systemd timer

# A single reading, for a machine you only want a snapshot of.
./wattpulse.sh --once --plugins mqtt
```

The difference matters. Without `WATTPULSE_MQTT_SAMPLES=1` the sink publishes only
on `session_start`, `threshold_breach`, `fault`, `recovered` and `session_end`, so
the sensors change when something happens and otherwise sit at their last value.
That is right for a nightly check and wrong for a dashboard you expect to move.

### What appears

Each host becomes one device named `WattPulse <hostname>`:

| Entity | Type | Notes |
| :--- | :--- | :--- |
| Supply voltage | sensor, V | |
| Sag | sensor, % | Overall drop across the session |
| Sag under load | sensor, % | The number that identifies a bad supply. Only measured with `-s` |
| Battery capacity | sensor, % | Full charge against design capacity |
| Charge cycles | sensor | |
| Power draw | sensor, W | |
| Charge | sensor, % | |
| Power events | sensor | Kernel power events counted this session |
| Adapter rating | sensor, W | Only on drivers that publish a rating |
| Power problem | binary sensor, `problem` | On for a `brownout` or `intermittent` verdict, off otherwise |
| Verdict | enum sensor | `healthy`, `brownout`, `intermittent`, `unknown` |
| Last event | sensor | The verdict's reason, in plain English |

`Sag under load` needs a load test. A run without one sends no value, so on a heartbeat the sensor is
`unknown` until a `-s` run has published, and then keeps that last measurement. Pair the heartbeat with a
scheduled check if you want it.

Only `Adapter rating` is skipped when a machine cannot report it. The others are
always created, so on a desktop with no battery the capacity, charge and cycle
sensors sit at `unknown`; hide them in the UI if they bother you.

**Entity ids.** Discovered MQTT entities use the device name as a prefix, so for a
host called `myhost` the device is `WattPulse myhost` and the ids look like this:

| Entity | Id |
| :--- | :--- |
| Supply voltage | `sensor.wattpulse_myhost_supply_voltage` |
| Sag under load | `sensor.wattpulse_myhost_sag_under_load` |
| Battery capacity | `sensor.wattpulse_myhost_battery_capacity` |
| Power draw | `sensor.wattpulse_myhost_power_draw` |
| Power problem | `binary_sensor.wattpulse_myhost_power_problem` |
| Verdict | `sensor.wattpulse_myhost_verdict` |
| Last event | `sensor.wattpulse_myhost_last_event` |

Characters that are not letters or digits become underscores, so `my-host` is
`my_host`. The examples on this page and the files in [homeassistant/](homeassistant/)
use `myhost`; replace it, and check **Developer tools, States** if an id differs.

### Topics

For anything that is not Home Assistant (ESPHome, Node-RED, a shell script):

```
<topic>/state         one JSON object with the values above, plus state_cause
<topic>/verdict       one word: healthy, brownout, intermittent
<topic>/event         the event that caused this publish
<topic>/payload       the full payload, with every field the other sinks get
<topic>/availability  online
```

`<topic>` is `wattpulse/<hostname>` unless `WATTPULSE_MQTT_TOPIC` says otherwise.
Messages are retained by default, so a restarted Home Assistant is correct
immediately. Set `WATTPULSE_MQTT_RETAIN=0` to turn that off. For a plain MQTT setup
with no discovery messages, set `WATTPULSE_MQTT_DISCOVER=0`.

## Situations

### A server that is really a laptop

An old laptop running Home Assistant, a NAS or a media server is a good machine
and a bad power design: the battery hides a failing charger until the day it does
not. This is the case WattPulse was written for.

Run the heartbeat shape on it, and let Home Assistant tell you the three things that
matter.

```yaml
automation:
  - alias: "Laptop server: charger is not keeping up"
    triggers:
      - trigger: mqtt
        topic: wattpulse/myserver/state
        value_template: "{{ value_json.state_cause }}"
        payload: adapter_undersized
    actions:
      - action: notify.mobile_app_phone
        data:
          title: "Server charger"
          message: >-
            The server is on mains and still discharging. The charger is too
            small for what the machine draws, or it is failing.
```

`state_cause` is one of the verdict causes (`sag`, `adapter_undersized`,
`capacity`, `floor`, `ripple`, `charge_stalled`, `pd_flapping`, ...), described
under [Exit codes in the README](../README.md#exit-codes). It is in the state
message but is not a discovered entity, so an MQTT trigger on the state topic, as
above, is how to react to one cause specifically. For "something is wrong", use the
`Power problem` binary sensor instead.

### A Raspberry Pi on a poor supply

A Pi on a thin cable or a weak brick reports under-voltage through firmware flags,
and publishes no rail at all. WattPulse turns that flag into a fault with the cause
`undervoltage_flag`, so it arrives as an ordinary problem.

```yaml
automation:
  - alias: "Pi: under-voltage"
    triggers:
      - trigger: state
        entity_id: binary_sensor.wattpulse_mypi_power_problem
        to: "on"
        for: "00:02:00"
    actions:
      - action: persistent_notification.create
        data:
          title: "Pi power"
          message: "{{ states('sensor.wattpulse_mypi_last_event') }}"
```

The two minutes are deliberate: a brief dip during boot is not a diagnosis. The
usual fixes are a shorter or thicker cable and a supply rated for 3A, in that
order, and the verdict says so in `--explain`.

### A UPS, and the shutdown that follows

With a UPS on NUT or apcupsd, WattPulse reads whether it is on battery, and calls
that `mains_unstable`. That is the signal for a graceful shutdown, and the case
where a verdict you can act on beats a raw voltage. Name the UPS first so it wins
over the laptop battery:

```bash
WATTPULSE_READER_ORDER="nut sysfs" WATTPULSE_MQTT_SAMPLES=1 \
  ./wattpulse.sh --quiet -t 0 -i 30 --plugins mqtt
```

To keep that running across reboots, put the same command in a systemd service. The shipped continuous
unit and the trade-offs are described in [SERVICE.md](SERVICE.md).

A delay inside an automation keeps it running, and the default `mode: single` ignores
a new trigger while it does. That is what you want here, since a repeat of the same
message should not start a second shutdown.

```yaml
automation:
  - alias: "UPS on battery for 5 minutes: shut down"
    triggers:
      - trigger: mqtt
        topic: wattpulse/myserver/state
        value_template: "{{ value_json.state_cause }}"
        payload: mains_unstable
        # The MQTT trigger has no "for" option, so the delay is in the actions.
    actions:
      - delay: "00:05:00"
      - condition: state
        entity_id: binary_sensor.wattpulse_myserver_power_problem
        state: "on"
      - action: shell_command.shutdown_server
```

Cycling power to a machine mid-write is how work is lost, and WattPulse never does
it. Anything that switches power is your decision and your automation, which is why
the shipped blueprint leaves its smart plug empty by default.

### Is the dock, or the charger, the problem

A laptop that drops its screen brightness or stutters when docked is a hard
problem to prove, because the cause is intermittent. Label sessions by the setup
and ask WattPulse to compare them:

```bash
./wattpulse.sh -s -t 60 --history --tag dock    --plugins mqtt
./wattpulse.sh -s -t 60 --history --tag undock  --plugins mqtt
./wattpulse.sh --report-history --compare dock,undock
```

Home Assistant gets the verdicts as they happen; the comparison itself is a
command, because the answer is a statistic across several sessions and it is
built to say "not enough to tell" instead of guessing. A dock that renegotiates
its voltage repeatedly is reported on its own as `pd_flapping`, without needing the
comparison.

### Battery wear over a year

`Battery capacity` is the sensor to look at once a month and not once a minute. It
goes into Home Assistant's long term statistics, so the graph of it is a record of a
pack wearing out. Below 80% of design the cells are part of any sag you see, which
is worth knowing before you replace a charger that was fine.

For the same figure with its cost (`capacity_lost_wh` and `capacity_cost`, which
come from `WATTPULSE_CAPACITY_COST_MILLI_PER_WH`) and a trend over a longer
window, use the history report:

```bash
./wattpulse.sh --report-history --days 365
```

### A fleet

Run the same command on each machine. Each one becomes its own device, the topic
carries the hostname, and discovery uses a unique id per host, so nothing needs
configuring in Home Assistant. Put the credentials in each machine's
`wattpulse.conf`, and use `--probe` (hardware profile as JSON) to compare what each
one can report:

```bash
./wattpulse.sh --probe
```

### A machine that stopped reporting

The failure mode worth designing for is not a fault, it is silence: a machine whose
WattPulse has stopped looks exactly like a healthy one, because the last value it
sent stays in the retained message.

**Do not rely on the availability topic for this.** WattPulse publishes `online`
on each event and registers an `offline` will, but a will is only delivered when a
client disconnects without saying goodbye, and `mosquitto_pub` disconnects cleanly
after every message. A machine that is switched off therefore stays `online`.

Use `expire_after`, which Home Assistant provides for MQTT sensors: if nothing is
received within that many seconds, every entity goes `unavailable`. WattPulse sets it
on every entity it discovers when you give it a value:

```bash
# A heartbeat every 60 seconds, so five minutes of silence is a dead machine.
WATTPULSE_MQTT_EXPIRE_AFTER=300 WATTPULSE_MQTT_SAMPLES=1 \
  ./wattpulse.sh --quiet -t 0 -i 60 --no-journal --plugins mqtt
```

For a nightly check, make it a day and a bit (`90000`) so the sensors only expire when
a night is missed, and the same setting catches a cron job that has died.

Home Assistant's documentation warns that retained messages interact badly with
`expire_after`: when Home Assistant restarts it receives the retained state again and
the timer starts over, so a dead machine looks alive for one more period. That is
bounded and acceptable here. A heartbeat shape with a short `expire_after` shows the
machine as unavailable within minutes of a restart.

Home Assistant 2024.3 and newer can also do this from a template, using
`last_reported`, which changes on every message even when the value does not (unlike
`last_updated`):

```yaml
template:
  - binary_sensor:
      - name: "WattPulse stopped reporting"
        device_class: problem
        state: >-
          {{ (now() - states.sensor.wattpulse_myhost_supply_voltage.last_reported).total_seconds() > 300 }}
```

`expire_after` is the simpler of the two, and it is the one to use unless you want a
separate sensor to alert on.

### Notifications, from the blueprint

[homeassistant/wattpulse-brownout-blueprint.yaml](homeassistant/wattpulse-brownout-blueprint.yaml)
notifies with the reason attached once the problem sensor has been on for a time you
choose (ten minutes by default, so a flapping supply does not send six messages),
says "healthy" when it clears, and optionally switches a smart plug. You pick the
three entities and the notify action when you create the automation. Copy it to
`config/blueprints/automation/wattpulse/` and create an automation from it.

## The `homeassistant` sink

This one needs no broker. It writes one entity through the state API, with the
verdict as the state and the measurements as attributes:

```bash
WATTPULSE_HOMEASSISTANT_URL=http://homeassistant.local:8123 \
WATTPULSE_HOMEASSISTANT_TOKEN=... \
  ./wattpulse.sh --quiet -s -t 120 --plugins homeassistant
```

The state is `starting` at the beginning of a run, then `healthy`, `intermittent`
or `brownout`, and the attributes hold `voltage_v`, `sag_pct`, `sag_loaded_pct`,
`charge_pct`, `power_w`, `health_pct`, `events_total`, `voltage_nominal_v`,
`voltage_floor_v`, `duration_s`, `host` and `event`. Use
`WATTPULSE_HOMEASSISTANT_ENTITY` to give each machine its own entity name, since
the default `sensor.wattpulse` is a single entity.

Home Assistant keeps entities created through the state API only until it restarts, so
this suits a machine that reports often. Because it is a plain sensor, a template turns it into a binary sensor:

```yaml
template:
  - binary_sensor:
      - name: "Supply fault"
        device_class: problem
        state: "{{ is_state('sensor.wattpulse', 'brownout') }}"
        attributes:
          sag: "{{ state_attr('sensor.wattpulse', 'sag_loaded_pct') }}"
```

Two things it does not do, compared with MQTT: it has no discovery, so history
and units are what Home Assistant infers from the state, and it carries no
cause, only the verdict.

## What is not in Home Assistant

The payload has more than the twelve entities carry. Charge rate and time to full,
ripple, the throttle reason, the clock ceiling, the load the test applied and the
capacity cost are all in the JSON that `--jsonl`, `--report` and the other sinks
receive, but none are published as entities today. Where one matters to you, read
it from the `webhook` or `command` sink, or from `--jsonl`, until it gets an entity
of its own. The full list of fields is in [PLUGINS.md](PLUGINS.md#payload).

Everything shipped here is in [homeassistant/](homeassistant/):

| File | What it is |
| :--- | :--- |
| `wattpulse-card.yaml` | A Lovelace card: verdict, voltage, sag, capacity, adapter, events and two 24 hour graphs |
| `wattpulse-brownout-blueprint.yaml` | The notification blueprint described above |
| `wattpulse-energy-template.yaml` | How to get the machine onto the energy dashboard: the discovered power sensor directly, and an Integral helper for kWh. Plus two template sensors for cards |
