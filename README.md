## Overview

This repository contains scripts for monitoring disk health via MQTT with
Home Assistant auto-discovery:

- **`lib/common.sh`** - Shared library (MQTT publishing, environment and
  broker checks). Sourced by both scripts, not called directly.
- **`lib/transforms.sh`** - Built-in transform functions for
  config-driven attributes, plus loading of user-defined transforms
  (`SENSOR_TRANSFORMS_FILE`).
- **`lib/sensor_config_logic.sh`** - Sensor config validation, loading
  and drive matching (`SENSOR_CONFIG_FILE`, see below).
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
- Root privileges: `smartctl` needs them to read drive data. When not a
  single drive is readable, the scripts abort loudly instead of
  publishing empty or all-offline state.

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

## Device-specific attribute configuration

SMART attribute semantics differ between vendors: attribute 233 is a wear
percentage (normalized, higher = better) on Intel SSDs but a raw
flash-write counter on Kingston SSDs, and the LBA counts of attributes
241/242 only become meaningful when multiplied by the drive's sector
size. A JSON configuration file maps drives to per-attribute handling.
Only a generic, universally meaningful attribute set stays hard-coded:
4, 5, 9, 10, 12, 191, 194 (or 190 when 194 is not reported), 197, 198,
199.

Enable it by pointing `SENSOR_CONFIG_FILE` at a config file in the
environment of both scripts (unset/empty = feature disabled; every drive
falls back to the generic attribute set). A commented example covering
the test fixtures is in
[config/sensors_config.example.json](config/sensors_config.example.json).

### Config schema (version 1)

```json
{
  "version": 1,
  "drives": [
    {
      "comment": "free-form, shown in warnings",
      "match": { "serials": ["SERIAL1", "SERIAL2"], "model": "MODEL", "family": "FAMILY" },
      "sector_size": 512,
      "attributes": {
        "233": { "name": "media_wearout_indicator", "source": "normalized", "unit": "%" },
        "241": { "name": "total_host_writes", "source": "raw",
                 "transform": "lba_to_bytes", "device_class": "data_size", "unit": "B" }
      }
    }
  ]
}
```

- `match`: a drive matches an entry when **all** given keys match; a key
  given as a list matches when **any** of its elements matches. Among
  matching entries the strongest key wins (serial > model > family); the
  first entry at that level wins, ties produce a warning naming the
  competing `comment`s. An empty `match` is an error.
- `attributes`: object keyed by SMART attribute id. `source` selects the
  smartctl column (`raw`, the default, or `normalized`); `name` overrides
  the entity name; `device_class` and `unit` go into the discovery
  message; `transform` names a transform function applied to the
  extracted value.
- `sector_size`: bytes per sector, required by transforms like
  `lba_to_bytes`; transforms that need it fail loudly (sensor goes
  offline) when it is missing.

For hard-coded generic attributes the raw value is published; attributes
9/240 get the leading hours count extracted when the drive reports the
`38317h+15m+44.145s` format.

### Validation contract

The config is validated loudly at load time; an invalid config aborts the
run: `version` must be 1; unknown keys (at root, entry and attribute
level) are errors; attribute ids must be numeric; `source` must be `raw`
or `normalized`; a `transform` must reference an existing
`transform_<name>` function. Built-in transforms live in
`lib/transforms.sh` (`hours_prefix`, `lba_to_bytes`). Additional
transforms can be supplied via `SENSOR_TRANSFORMS_FILE` (a bash file
sourced after the built-ins; redefining an existing transform name is a
hard error - no silent shadowing). **Warning**: sourcing
`SENSOR_TRANSFORMS_FILE` executes arbitrary bash code - only point it at
files you trust.

`device_class` and `unit` are user-owned values passed through unchecked:
`device_class` must be a valid [Home Assistant MQTT sensor device_class](https://www.home-assistant.io/integrations/sensor/#device-class)
(HA rejects discovery configs with unknown classes at discovery time);
`unit` is any string.

### Config edits require a discovery run

`discover_sensors.sh` runs at boot: it matches the detected drives
against the config, merges the resulting attribute specs into
`drives.cache` and publishes the discovery messages. `publish_sensors.sh`
only reads the cache. Config changes (new attributes, renamed entities,
changed `device_class`/`unit`) therefore take effect only after the next
discovery run - re-run `discover_sensors.sh` (or reboot) after editing
the config.

### Stale entities

Removing an attribute from the config (or replacing a drive) leaves the
old Home Assistant entity behind. Clear it by publishing an empty
retained payload to the entity's config topic:

```bash
mosquitto_pub -h <broker> \
  -t "homeassistant/sensor/host_<hostname>/<drive>_<attr>/config" -n -r
```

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

- **Attribute suppression per config entry**: allow excluding individual
  attributes from reporting via the configuration file (`suppress: [...]`
  per entry; this complements the device-specific attribute configuration
  described above).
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
