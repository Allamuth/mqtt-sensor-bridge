## Overview

This repository contains scripts for monitoring disk health via MQTT with
Home Assistant auto-discovery:

- **`lib/common.sh`** - Shared library (MQTT publishing, environment and
  broker checks). Sourced by both scripts, not called directly.
- **`discover_sensors.sh`** - Discovers drives and their SMART attributes,
  publishes Home Assistant MQTT discovery messages and maintains the drive
  cache. Intended to run at boot.
- **`publish_sensors.sh`** - Publishes current sensor values to MQTT.
  Intended to run on a short interval (e.g. every 1-2 minutes).

## Requirements

- `smartctl` (from smartmontools package)
- `mosquitto_pub` (from mosquitto-clients package)
- `jq` (for JSON processing)
- `nc` (e.g. netcat-openbsd, for the broker reachability check)

## Usage

### Discover drives and publish discovery messages (run at boot):
```bash
./discover_sensors.sh [OPTIONS]
```

### Publish sensor values (run every 1-2 minutes):
```bash
./publish_sensors.sh [OPTIONS]
```

### Common Options
```
-b, --broker HOST       MQTT broker hostname (default: localhost)
-p, --port PORT         MQTT broker port (default: 1883)
-u, --user USERNAME     MQTT username
-P, --password PASS     MQTT password
-t, --topic TOPIC       MQTT base topic
-c, --cache-dir DIR     Cache directory (default: /var/cache/discover_sensors)
-h, --help              Show help
```

## MQTT topic and payload contract

For each drive `<drive>` (e.g. `sda`) and SMART attribute `<attr>` (e.g.
`194`), relative to the base topic (default
`homeassistant/sensor/host_<hostname>`):

| Topic                            | Payload                      | Retained |
|----------------------------------|------------------------------|----------|
| `<base>/<drive>_<attr>/config`   | HA discovery JSON            | yes      |
| `<base>/<drive>_<attr>/state`    | `{"value": "<raw value>"}`   | no       |
| `<base>/<drive>_<attr>/available`| `online` / `offline`         | see below|

Responsibilities:

- `discover_sensors.sh` publishes the discovery config (retained) and marks
  sensors of missing drives/attributes as `offline` (retained).
- `publish_sensors.sh` reads the drive cache, publishes `{"value": ...}`
  state messages and marks responding sensors `online` (non-retained, so
  availability is re-confirmed on every cycle).
- If a drive becomes unreadable or an attribute disappears, `publish_sensors.sh`
  marks the affected sensors `offline` (retained) until they report again.
- Home Assistant reads the state via `value_template: {{ value_json.value }}`.

Because `publish_sensors.sh` depends on the cache written by
`discover_sensors.sh`, run discovery first (at least once; typically at
every boot).

## Testing

The repository ships an integration test suite that runs both scripts
against mocked `smartctl`/`nc`/`mosquitto_pub` and captured (sanitized)
SMART data from real drives, and validates the resulting MQTT traffic —
optionally against a temporary real mosquitto broker:

```bash
tests/run_tests.sh             # recording mode (no broker needed)
tests/run_tests.sh --broker    # includes a real local mosquitto round
```

See [tests/README.md](tests/README.md) for the full test list, mock
behavior and details about the fixture data.

## Integration

`discover_sensors.sh` runs once at boot, `publish_sensors.sh` on a short
interval. Example systemd units:

```ini
# /etc/systemd/system/mqtt-sensor-discover.service
[Unit]
Description=Discover drives and publish MQTT discovery messages
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/discover_sensors.sh
```

```ini
# /etc/systemd/system/mqtt-sensor-publish.service
[Unit]
Description=Publish SMART sensor values to MQTT

[Service]
Type=oneshot
ExecStart=/usr/local/bin/publish_sensors.sh
```

```ini
# /etc/systemd/system/mqtt-sensor-publish.timer
[Unit]
Description=Publish SMART sensor values every 2 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=2min

[Install]
WantedBy=timers.target
```

---

## Roadmap

Planned features and known gaps, roughly in the order they are intended to
be worked on:

- **Device-specific attribute configuration** (next major feature): SMART
  attribute semantics differ between vendors (e.g. attribute 233 is a wear
  percentage on Intel SSDs but a raw flash-write counter on Kingston SSDs).
  A JSON configuration file will map drives (by model/family/serial) to
  per-attribute handling: value source (raw/normalized), unit, device class
  and named transforms (e.g. LBA-to-bytes with a sector size). Only a
  generic, universally meaningful set of attributes stays hard-coded.
- **Attribute suppression per config entry**: allow excluding individual
  attributes from reporting via the configuration file.
- **First-run helper**: a script that runs `smartctl` once and points the
  user at potentially interesting attributes of their drives (similar to
  what `lm_sensors` does with `sensors-detect`), to ease writing the config.
- **Entity cleanup documentation/helper**: removing an attribute from the
  config (or replacing a drive) leaves a stale Home Assistant entity behind;
  document the manual cleanup (empty retained payload to the entity's
  config topic) or provide a small helper.
- **ZFS pool health monitoring**: monitor ZFS pool/vdev health through the
  same MQTT library, as a future companion feature.
- **Longer term**: the scripts have grown large for bash (~700/~400 LOC);
  a rewrite in a more suitable language may make sense once the feature set
  has settled. The test suite is intentionally contract-level so it can
  survive such a rewrite.

Contributions are welcome — the roadmap above is a good starting point, and
[tests/README.md](tests/README.md) describes how the test suite verifies
changes against real captured drive data.

## AI Assistance Disclosure

This project was developed with the assistance of Mistral Vibe AI. Just out of fun and to test generative AI for codings tasks.
