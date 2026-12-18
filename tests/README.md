# Tests

Integration tests for the MQTT sensor bridge. They run the real scripts
(`discover_sensors.sh`, `publish_sensors.sh`) end-to-end against mocked
external programs and captured SMART data, then validate the MQTT output.

## Running

```bash
tests/run_tests.sh             # recording mode (no broker needed)
tests/run_tests.sh --broker    # additionally verifies against a real mosquitto
tests/test_config_lib.sh       # unit tests for the sensor config library
                               # (lib/sensor_config_logic.sh)
```

Both modes are self-contained: all files created at runtime live in a
temporary directory that is removed on exit. `--broker` starts a temporary
mosquitto on port 18884.

## What is tested

### Phase 1 - discover_sensors.sh (recording mode)

- Drive discovery finds all devices exposed in the mock device directory.
- Drive type (HDD/SSD), model, family and serial are extracted from
  `smartctl -i`.
- The attribute spec set per drive exactly matches the expected merge of
  the hard-coded generic attribute set and the example config's
  attributes, intersected with what the fixture reports (attribute 190 is
  dropped when 194 is present). Config-driven specs have the form
  `id:source[:transform]`, generic ones are bare ids.
- `drives.cache` is written with valid 7-field pipe-delimited records
  (`drive|model|serial|capacity|drive_type|attribute_specs|sector_size`);
  the entry-level `sector_size` is present for drives matched by a config
  entry that defines it.
- Every published discovery config's `device_class` is a valid HA MQTT
  sensor device_class (test-level check against a curated list).

### Phase 1b - invalid config aborts discover

- A config with an unknown entry key makes `discover_sensors.sh` exit
  nonzero with the exact validation error; the cache stays empty
  (detection and publishing never run).

### Phase 2 - publish_sensors.sh (recording mode)

- Every cached sensor gets a `{"value": ...}` state message (non-retained)
  and an `online` availability message, on the exact topics that the
  discovery config declares.
- Every published value matches a test oracle (`raw_of`) that
  independently extracts the same smartctl column and applies the same
  logic: bare 9/240 hours stripping, config transforms for real
  (`hours_prefix`, `lba_to_bytes` with sector 512). This covers the
  config-driven attributes (Intel 232/233 normalized, Kingston 241/242
  LBA-to-bytes, IronWolf 240 hours prefix).
- An attribute listed in the cache but missing from the drive's SMART
  output is marked `offline` (retained) - tested by injecting attribute 177
  into the sdd cache record.
- A drive that fails `smartctl` entirely (test device `sdz`) gets all of
  its cached sensors marked `offline` (retained), and the run continues.
- A malformed cache record is skipped with a warning; the run exits 0.
- All state payloads are valid JSON with a `value` key.
- Values for numeric device classes are checked and reported as a warning
  when non-numeric (this is how the `38317h+15m+44.145s` raw format of
  attributes 9/240 on the IronWolf fixture was found).
- The broker check fails the run when the broker is unreachable.

### Phase 2b - malformed cache spec

- Malformed attribute specs in the cache (unknown source, non-numeric id)
  are skipped with a warning; the affected sensors produce no MQTT
  traffic, the rest of the drive publishes normally, the run exits 0.
  (A valid-shaped spec with an unknown transform name is a different
  case: it is caught by the missing-transform path and marks the sensor
  offline.)

### Phase 3 - end-to-end against a real mosquitto (--broker)

- The same publish run executes against a temporary local mosquitto;
  a `mosquitto_sub -F '%r %t %p'` snapshot proves that **only** the
  offline messages carry the retain flag (3 messages), state and online
  do not.
- A discovery round on the same broker delivers exactly one config
  message per cached sensor (count computed from the cache).
- Spot checks assert `device_class`/`unit` of the published discovery
  configs for the duration/temperature variants (hard-coded 9 and 190)
  and the config-driven attributes (sdd 3 ms, sdc 232 %, sdb 241 B,
  sde 240 h).

### Unit tests - test_config_lib.sh

Standalone unit tests for the sensor config library
`lib/sensor_config_logic.sh` (no mocks, no broker, no root needed):

- `validate_sensor_config`: missing/wrong `version`, non-object root,
  non-array `drives`, invalid JSON, missing file; unknown keys at root,
  entry and attribute level; `sector_size` type checks (positive
  integer); match checks (unknown keys, empty match, non-object match,
  empty lists, non-string list elements); attribute checks (unknown
  transform - validated against the actual function table, so a
  transform defined via `SENSOR_TRANSFORMS_FILE` is accepted - bad
  `source`, non-numeric attribute id, non-object attribute, non-string
  `device_class`/`unit`/`name`), including multiple errors reported in
  one run.
- Transform file loading (via `lib/transforms.sh`): a user transforms
  file is loaded, redefining an existing transform is rejected, a missing
  file is an error.
- `load_sensor_config`: disabled when `SENSOR_CONFIG_FILE` is unset,
  compact JSON in `SENSOR_CONFIG_JSON`, invalid configs leave the variable
  empty and abort, missing file aborts.
- `match_drive_config`: serial > model > family precedence, serials/model/
  family lists match any element, keys are ANDed, first entry wins on
  ties with an ambiguity warning naming the competing entries, no-match
  and disabled-config produce no output, malformed `SENSOR_CONFIG_JSON`
  fails loudly instead of looking like "no match", and the attribute TSV
  output (attr/source/transform/device_class/unit/name/sector_size) has
  correct defaults and column order.

## Mocked programs

All mocks live in `tests/bin` and are put first in `PATH` by the runner.

| Mock | Why mocked | Behavior |
|---|---|---|
| `smartctl` | Reading real SMART data needs root, real hardware, and returns changing values (counters, temperatures). Deterministic fixtures make tests repeatable. | Maps the device argument to a fixture in `tests/mocks` (`-A` → `<dev>_*.txt`, `-i` → `<dev>_*.info`) and replays it. A `<dev>_*.failed` file containing an exit code simulates an unreadable drive; unknown devices fail like a dead drive. |
| `nc` | The broker check would require a listening broker even in recording mode. | Always exits 0 (broker reachable), or with `$MOCK_NC_EXIT` to test the failure path. |
| `mosquitto_pub` | Recording mode must validate output without a broker; the real binary has no recording facility. | Appends every invocation (arguments, space-joined) to `$PUB_LOG`, which the runner diffs against expectations. |

### Mock environment overrides

| Variable | Set by | Purpose |
|---|---|---|
| `SENSORS_DEV_DIR` | runner | Points `discover_drives()` at the mock device directory instead of `/dev`. |
| `MOCKS_DIR` | runner | Fixture directory for the `smartctl` mock. |
| `PUB_LOG` | runner | Destination of the recording stub. Unset + no passthrough = hard error (no stray writes). |
| `PUB_PASSTHROUGH=1` | runner (Phase 3) | Makes the recording stub `exec` the real `/usr/bin/mosquitto_pub`, so broker mode uses the same `PATH` without un-mocking `smartctl`. |
| `MOCK_NC_EXIT` | test cases | Force the broker check to fail. |
| `TEST_MQTT_PORT` | user | Port for the temporary Phase 3 broker (default 18884). Set when the default port is occupied. |
| `TEST_BASE_TOPIC` | user | Base topic used for all test publications (default `homeassistant/sensor/host_testhost`). Set to isolate runs from each other. |

## Fixture data (`tests/mocks`)

Five drives covering the vendor/type matrix of the machine the data was
captured on:

| Fixture | Type | Vendor |
|---|---|---|
| `sda_hdd_seagate-*` | HDD | Seagate |
| `sdb_ssd_kingston` | SSD | Kingston |
| `sdc_ssd_intel` | SSD | Intel |
| `sdd_hdd_wd-red` | HDD | WD |
| `sde_hdd_seagate-ironwolf` | HDD | Seagate |

### Sanitization

Captured drive data was sanitized before committing: **model string,
serial number, LU WWN device id and the capture timestamp were replaced**.
Example from `sdd_hdd_wd-red.info`:

```
Serial Number:     ZTSTWD0001
```

The real serial was replaced by the synthetic `ZTSTWD0001`; the same was
done for model, WWN and local time. The data is therefore considered
mocked, but it originates from real drives.

### Mocking in Fixtures

Some of the data in the SMART outputs are mocked too to broaden the test cases, e.g. Power-On_Hours is normally reported as one int, but was replaced once for the h+m+x.xs format.