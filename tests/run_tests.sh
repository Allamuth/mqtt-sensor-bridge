#!/bin/bash
#######################################
# run_tests.sh - Integration tests for the MQTT sensor bridge.
#
# Runs discover_sensors.sh and publish_sensors.sh against mock smartctl
# (fixtures in tests/mocks) and a recording mosquitto_pub stub, then
# validates the MQTT output.
#
# Usage: tests/run_tests.sh [--broker]
#   --broker  Additionally run end-to-end against a temporary local
#             mosquitto broker and verify retain flags via mosquitto_sub.
#######################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

MODE_BROKER=false
[[ "${1:-}" == "--broker" ]] && MODE_BROKER=true

TMP_DIR=""
BROKER_PID=""

cleanup() {
  [[ -n "$BROKER_PID" ]] && kill "$BROKER_PID" 2>/dev/null || true
  [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR" || true
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

TMP_DIR="$(mktemp -d)"
PUB_LOG="${TMP_DIR}/published.log"
DEV_DIR="${TMP_DIR}/dev"
CACHE_DIR="${TMP_DIR}/cache"
mkdir -p "$DEV_DIR" "$CACHE_DIR"

export PATH="${SCRIPT_DIR}/bin:${PATH}"
export MOCKS_DIR="${SCRIPT_DIR}/mocks"
export PUB_LOG
export SENSORS_DEV_DIR="$DEV_DIR"
# Discovery merges config attributes; the example config covers all
# five fixture drives.
export SENSOR_CONFIG_FILE="${ROOT_DIR}/config/sensors_config.example.json"

BASE_TOPIC="${TEST_BASE_TOPIC:-homeassistant/sensor/host_testhost}"
TEST_MQTT_PORT="${TEST_MQTT_PORT:-18884}"
MOCKS="${SCRIPT_DIR}/mocks"

#######################################
# Expected published value for one attribute spec of a drive fixture.
# Mirrors extract_sensor_value() in publish_sensors.sh (test oracle):
# raw or normalized column by spec source; bare 9/240 get the built-in
# hours stripping; config transforms are applied for real
# (hours_prefix strips at 'h', lba_to_bytes multiplies by the
# sector_size from the config entry - 512 for all fixtures).
#######################################
LBA_SECTOR=512

raw_of() {
  local dev="$1" spec="$2" raw id source transform
  id="${spec%%:*}"
  source="raw"
  transform=""
  if [[ "$spec" == *:* ]]; then
    source="$(cut -d: -f2 <<< "$spec")"
    transform="$(cut -d: -f3 <<< "$spec")"
  fi

  case "$source" in
    normalized)
      raw="$(awk -v id="$id" '$1 == id { if (NF >= 4) { print $4 } exit }' \
        "$MOCKS/${dev}"_*.txt)"
      ;;
    *)
      raw="$(awk -v id="$id" '$1 == id { if (NF >= 10) { print $10 } exit }' \
        "$MOCKS/${dev}"_*.txt)"
      ;;
  esac

  if [[ "$spec" != *:* ]]; then
    # Generic path: built-in hours normalization for 9/240.
    if [[ ( "$id" == 9 || "$id" == 240 ) && "$raw" =~ ^([0-9]+)h ]]; then
      raw="${BASH_REMATCH[1]}"
    fi
  else
    # Config path: real transform functions.
    case "$transform" in
      hours_prefix)
        if [[ "$raw" =~ ^([0-9]+)h ]]; then
          raw="${BASH_REMATCH[1]}"
        else
          raw=""
        fi
        ;;
      lba_to_bytes)
        raw=$(( raw * LBA_SECTOR ))
        ;;
    esac
  fi
  echo "$raw"
}

#######################################
# Build the JSON state payload exactly like publish_sensors.sh does.
#######################################
payload_of() {
  jq -nc --arg value "$1" '{"value": $value}'
}

echo "=== Phase 1: discover_sensors.sh ==="

for dev in sda sdb sdc sdd sde; do
  : > "${DEV_DIR}/${dev}"
done

bash "${ROOT_DIR}/discover_sensors.sh" -c "$CACHE_DIR" -t "$BASE_TOPIC" \
  2>"${TMP_DIR}/discover.err" || fail "discover_sensors.sh exited nonzero"

CACHE_FILE="${CACHE_DIR}/drives.cache"
[[ -f "$CACHE_FILE" ]] || fail "drives.cache was not created"
[[ "$(wc -l < "$CACHE_FILE")" -eq 5 ]] || fail "expected 5 cached drives, got $(wc -l < "$CACHE_FILE")"

# Expected attribute spec sets per drive: generic ids (bare) merged with
# the example config's attributes (id:source[:transform] specs),
# intersected with what each fixture reports; 190 dropped when 194
# present. Spec list sorted by attribute id.
declare -A EXPECTED_ATTRS=(
  [sda]="1:raw,3:raw,4,5,7:raw,9,10,12,194,195:raw,197,198,199"
  [sdb]="1:raw,9,12,181:raw,182:raw,187:raw,194,199,233:raw,241:raw:lba_to_bytes,242:raw:lba_to_bytes"
  [sdc]="5,9,12,183:raw,184:raw,187:raw,190,199,232:normalized,233:normalized,241:raw:lba_to_bytes,242:raw:lba_to_bytes"
  [sdd]="1:raw,3:raw,4,5,7:raw,9,10,11:raw,12,192:raw,193:raw,194,197,198,199,200:raw"
  [sde]="1:raw,3:raw,4,5,7:raw,9,10,12,191,192:raw,193:raw,194,195:raw,197,198,199,240:raw:hours_prefix"
)

while IFS='|' read -r drive _ _ _ drive_type attrs sector_size; do
  [[ -v "EXPECTED_ATTRS[$drive]" ]] || fail "unexpected drive in cache: $drive"
  [[ "$attrs" == "${EXPECTED_ATTRS[$drive]}" ]] \
    || fail "attr set mismatch for $drive:
  expected: ${EXPECTED_ATTRS[$drive]}
  actual:   $attrs"
  [[ -n "$drive_type" ]] || fail "empty drive type for $drive"
  case "$drive" in
    sdb|sdc) [[ "$sector_size" == "512" ]] \
      || fail "expected sector_size 512 for $drive, got '$sector_size'" ;;
    *) [[ -z "$sector_size" ]] \
      || fail "expected empty sector_size for $drive, got '$sector_size'" ;;
  esac
done < "$CACHE_FILE"
pass "discover: cache contains 5 drives with expected attribute sets"

# device_class of every published discovery config must be a valid HA
# MQTT sensor device_class (test-level check; HA rejects unknown classes
# at discovery time). Keep in sync with HA's sensor device_class list.
HA_SENSOR_DEVICE_CLASSES="apparent_power aqi atmospheric_pressure battery
carbon_dioxide carbon_monoxide current data_rate data_size date distance
duration energy energy_storage enum frequency gas humidity illuminance
irradiance moisture monetary nitrogen_dioxide nitrogen_monoxide
nitrous_oxide ozone pm1 pm10 pm25 power power_factor precipitation
precipitation_intensity pressure reactive_power signal_strength
sound_pressure speed sulphur_dioxide temperature timestamp voc voltage
volume volume_storage volume_flow_rate water weight wind_speed"

dc_count=0
# Discovery payloads are pretty-printed multi-line JSON; the recording
# stub logs them verbatim, so reconstruct each message (from "-m " up
# to the trailing "-q 1 -r") before parsing it with jq.
while IFS= read -r payload; do
  dc="$(jq -r '.device_class // ""' <<< "$payload")" \
    || fail "invalid discovery JSON: $payload"
  [[ -z "$dc" ]] && continue
  dc_count=$((dc_count + 1))
  # shellcheck disable=SC2086  # word list, unquoted grep -w is intended
  grep -qw "$dc" <<< "$HA_SENSOR_DEVICE_CLASSES" \
    || fail "discovery config with invalid HA device_class '$dc': $payload"
done < <(awk '
  /\/config -m / {
    sub(/.*-m /, "")
    buf = $0
    if (buf ~ / -q 1 -r$/) { sub(/ -q 1 -r$/, "", buf); print buf; buf = "" }
    else inmsg = 1
    next
  }
  inmsg {
    buf = buf " " $0
    if (buf ~ / -q 1 -r$/) { sub(/ -q 1 -r$/, "", buf); print buf; buf = ""; inmsg = 0 }
  }
' "$PUB_LOG")
[[ "$dc_count" -gt 0 ]] || fail "no discovery configs with device_class found"
pass "discover: all $dc_count device_class values are valid HA sensor classes"

echo "=== Phase 1b: malformed config aborts discover ==="

# An invalid config must abort discovery loudly and leave the cache
# empty (init_caches runs first and touches the file, but detection
# and publishing must never run).
BAD_CFG="${TMP_DIR}/bad_config.json"
printf '{ "version": 1, "drives": [ { "match": { "model": "m" },\n  "typo_key": true, "attributes": { "5": {} } } ] }\n' > "$BAD_CFG"
BAD_CACHE_DIR="${TMP_DIR}/cache_badcfg"
mkdir -p "$BAD_CACHE_DIR"
if SENSOR_CONFIG_FILE="$BAD_CFG" bash "${ROOT_DIR}/discover_sensors.sh" \
    -c "$BAD_CACHE_DIR" -t "$BASE_TOPIC" \
    2>"${TMP_DIR}/discover_badcfg.err"; then
  fail "discover with invalid config exited zero"
fi
grep -q "Error: invalid sensor config" "${TMP_DIR}/discover_badcfg.err" \
  || fail "invalid-config error missing: $(cat "${TMP_DIR}/discover_badcfg.err")"
grep -q 'unknown key "typo_key"' "${TMP_DIR}/discover_badcfg.err" \
  || fail "unknown-key error missing: $(cat "${TMP_DIR}/discover_badcfg.err")"
[[ -f "$BAD_CACHE_DIR/drives.cache" && ! -s "$BAD_CACHE_DIR/drives.cache" ]] \
  || fail "cache written despite invalid config"
pass "discover: invalid config aborts loudly, cache stays empty"

echo "=== Phase 1c: unreadable drives abort discover ==="

# When smartctl -i fails for ALL drives (e.g. missing root privileges),
# discovery must abort loudly and leave the cache empty instead of
# "succeeding" with zero drives.
NOFIX_MOCKS="${TMP_DIR}/mocks-nofixtures"
mkdir -p "$NOFIX_MOCKS" "${TMP_DIR}/cache_nofix"
if MOCKS_DIR="$NOFIX_MOCKS" bash "${ROOT_DIR}/discover_sensors.sh" \
    -c "${TMP_DIR}/cache_nofix" -t "$BASE_TOPIC" \
    2>"${TMP_DIR}/discover_nofix.err"; then
  fail "discover with unreadable drives exited zero"
fi
grep -q "Error: smartctl returned no drive information for any of the" \
  "${TMP_DIR}/discover_nofix.err" \
  || fail "all-drives-unreadable error missing: $(cat "${TMP_DIR}/discover_nofix.err")"
[[ -f "${TMP_DIR}/cache_nofix/drives.cache" \
  && ! -s "${TMP_DIR}/cache_nofix/drives.cache" ]] \
  || fail "cache written despite unreadable drives"
pass "discover: unreadable drives abort loudly, cache stays empty"

echo "=== Phase 2: publish_sensors.sh (recording mode) ==="

# Extend the cache with edge cases:
#  - sdd gets attr 177 injected, which its fixture does not report
#    -> publish must mark sdd_177 offline, everything else online
#  - sdz has no fixture -> mock smartctl fails -> all its sensors offline
#  - a malformed record -> must be skipped with a warning
cp "$CACHE_FILE" "${TMP_DIR}/drives.cache.pristine"
sed -i '/^sdd|/ s/,194,197/,194,177,197/' "$CACHE_FILE"
printf 'sdz|FakeDisk|FAKE000|1 TB|hdd|5,194\n' >> "$CACHE_FILE"
printf 'this-is-not-a-record\n' >> "$CACHE_FILE"

: > "$PUB_LOG"
bash "${ROOT_DIR}/publish_sensors.sh" -c "$CACHE_DIR" -t "$BASE_TOPIC" \
  2>"${TMP_DIR}/publish.err" || fail "publish_sensors.sh exited nonzero"

#######################################
# Assert one exact message is present in the recording.
#######################################
expect_message() {
  grep -qxF -- "$1" "$PUB_LOG" || fail "missing message: $1"
}

state_count=0
online_count=0
offline_count=0
non_numeric=""

while IFS='|' read -r drive _ _ _ _ attrs _; do
  for spec in ${attrs//,/ }; do
    attr="${spec%%:*}"
    avail_topic="${BASE_TOPIC}/${drive}_${attr}/available"
    if [[ "$drive" == "sdz" || ( "$drive" == "sdd" && "$attr" == "177" ) ]]; then
      expect_message "-h localhost -p 1883 -t ${avail_topic} -m offline -q 1 -r"
      offline_count=$((offline_count + 1))
      continue
    fi

    raw="$(raw_of "$drive" "$spec")"
    [[ -n "$raw" ]] || fail "no raw value found for $drive attr $attr"

    state_topic="${BASE_TOPIC}/${drive}_${attr}/state"
    expect_message "-h localhost -p 1883 -t ${state_topic} -m $(payload_of "$raw") -q 1"
    expect_message "-h localhost -p 1883 -t ${avail_topic} -m online -q 1"
    state_count=$((state_count + 1))
    online_count=$((online_count + 1))

    # Numeric check for HA-relevant device classes (temperature/duration)
    if [[ ! "$raw" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
      non_numeric="${non_numeric} ${drive}_${attr}=${raw}"
    fi
  done
done < "${TMP_DIR}/drives.cache.pristine"

# Injected offline expectations, not part of the pristine cache:
# sdd_177 (attr missing on drive), sdz_5 + sdz_194 (unreadable drive)
for topic in sdd_177 sdz_5 sdz_194; do
  expect_message "-h localhost -p 1883 -t ${BASE_TOPIC}/${topic}/available -m offline -q 1 -r"
  offline_count=$((offline_count + 1))
done

actual_state=$(grep -c '/state -m ' "$PUB_LOG" || true)
actual_avail=$(grep -c '/available -m ' "$PUB_LOG" || true)
[[ "$actual_state" -eq "$state_count" ]] \
  || fail "expected $state_count state messages, found $actual_state"
[[ "$actual_avail" -eq $((online_count + offline_count)) ]] \
  || fail "expected $((online_count + offline_count)) availability messages, found $actual_avail"

pass "publish: $state_count state + online messages correct"
pass "publish: $offline_count offline (retained) messages correct"

# Every state payload must be valid JSON with a value key
while IFS= read -r line; do
  # shellcheck disable=SC2001  # capture-group regex, not a plain replace
  payload="$(sed 's/.*-m \([^ ]*\) -q 1$/\1/' <<< "$line")"
  jq -e 'has("value")' <<< "$payload" > /dev/null \
    || fail "invalid JSON payload: $payload"
done < <(grep '/state -m ' "$PUB_LOG")
pass "publish: all state payloads are valid JSON with a value key"

if [[ -n "$non_numeric" ]]; then
  echo "WARN: non-numeric values published for numeric device classes:${non_numeric}"
fi

echo "=== Phase 2b: malformed cache spec ==="

# A malformed spec in the cache must be skipped loudly (WARNING on
# stderr) and non-fatally: the drive's other sensors still publish,
# the malformed one produces no MQTT traffic at all.
BAD_CACHE_DIR="${TMP_DIR}/cache_badspec"
mkdir -p "$BAD_CACHE_DIR"
head -1 "${TMP_DIR}/drives.cache.pristine" > "$BAD_CACHE_DIR/drives.cache"
# Two malformed shapes: unknown source (9:bogus) and non-numeric id (xx:)
sed -i 's/,9,/,9:bogus,xx:,/' "$BAD_CACHE_DIR/drives.cache"
grep -q '9:bogus' "$BAD_CACHE_DIR/drives.cache" \
  || fail "bad-spec test setup failed (no 9:bogus in cache)"

: > "$PUB_LOG"
bash "${ROOT_DIR}/publish_sensors.sh" -c "$BAD_CACHE_DIR" -t "$BASE_TOPIC" \
  2>"${TMP_DIR}/publish_badspec.err" \
  || fail "publish with malformed spec exited nonzero"

grep -q "WARNING: malformed attribute spec '9:bogus', skipping" \
  "${TMP_DIR}/publish_badspec.err" \
  || fail "malformed spec 9:bogus not reported: $(cat "${TMP_DIR}/publish_badspec.err")"
grep -q "WARNING: malformed attribute spec 'xx:', skipping" \
  "${TMP_DIR}/publish_badspec.err" \
  || fail "malformed spec xx: not reported: $(cat "${TMP_DIR}/publish_badspec.err")"
if grep -qE "${BASE_TOPIC}/sda_(9|xx)/" "$PUB_LOG"; then
  fail "malformed spec produced MQTT messages for sda_9/sda_xx"
fi
expect_message \
  "-h localhost -p 1883 -t ${BASE_TOPIC}/sda_5/state -m $(payload_of "$(raw_of sda 5)") -q 1"
pass "publish: malformed cache spec skipped loudly, rest of drive unaffected"

echo "=== Phase 2c: all drives unreadable aborts publish ==="

# When smartctl -A fails for every cached drive (environment problem),
# publish must abort loudly and emit NO MQTT traffic at all - in
# particular no mass retained-offline that would wipe the previous
# state in Home Assistant.
printf 'sdq|FakeDisk1|FAKE001|1 TB|hdd|5,194\n' > "$CACHE_FILE"
printf 'sdr|FakeDisk2|FAKE002|1 TB|hdd|5,194\n' >> "$CACHE_FILE"
: > "$PUB_LOG"
bash "${ROOT_DIR}/publish_sensors.sh" -c "$CACHE_DIR" -t "$BASE_TOPIC" \
  2>"${TMP_DIR}/publish_nofix.err" \
  && fail "publish with all drives unreadable exited zero"
grep -q "Error: smartctl returned no data for any of the 2 cached drive" \
  "${TMP_DIR}/publish_nofix.err" \
  || fail "all-drives-unreadable error missing: $(cat "${TMP_DIR}/publish_nofix.err")"
[[ ! -s "$PUB_LOG" ]] || fail "publish emitted MQTT traffic despite abort: $(head -3 "$PUB_LOG")"
pass "publish: all drives unreadable aborts loudly without publishing"

if [[ "$MODE_BROKER" != "true" ]]; then
  echo "ALL TESTS PASSED"
  exit 0
fi

echo "=== Phase 3: end-to-end against local mosquitto ==="

PORT="$TEST_MQTT_PORT"
mosquitto -p "$PORT" > "${TMP_DIR}/mosquitto.log" 2>&1 &
BROKER_PID=$!
sleep 0.5

# Broker phase needs the REAL mosquitto_pub: keep smartctl/nc mocked
# (tests/bin stays first in PATH) and let the recording stub forward.
export PUB_PASSTHROUGH=1

restore_cache() { cp "${TMP_DIR}/drives.cache.pristine" "$CACHE_FILE"; }
# re-apply edge cases to the pristine cache
restore_cache
sed -i '/^sdd|/ s/,194,197/,194,177,197/' "$CACHE_FILE"
printf 'sdz|FakeDisk|FAKE000|1 TB|hdd|5,194\n' >> "$CACHE_FILE"

bash "${ROOT_DIR}/publish_sensors.sh" -b localhost -p "$PORT" \
  -c "$CACHE_DIR" -t "$BASE_TOPIC" 2>>"${TMP_DIR}/publish.err" \
  || fail "publish against broker exited nonzero"

# Retained messages after the run: only the offline publications must be
# retained; online and state messages are sent without retain.
RETAINED="$(mosquitto_sub -h localhost -p "$PORT" -t "${BASE_TOPIC}/#" \
  -F '%r %t %p' -W 2 || true)"

for topic in sdd_177 sdz_5 sdz_194; do
  grep -q "^1 ${BASE_TOPIC}/${topic}/available offline$" <<< "$RETAINED" \
    || fail "retained offline missing for ${topic}: $(echo "$RETAINED" | grep "$topic" || echo none)"
done
retained_count="$(grep -c '^1 ' <<< "$RETAINED" || true)"
[[ "$retained_count" -eq 3 ]] \
  || fail "expected exactly 3 retained messages, got $retained_count"

pass "broker: offline messages are retained, everything else is not"

# Discovery round-trip on the same broker
restore_cache
bash "${ROOT_DIR}/discover_sensors.sh" -b localhost -p "$PORT" \
  -c "$CACHE_DIR" -t "$BASE_TOPIC" 2>>"${TMP_DIR}/discover.err" \
  || fail "discover against broker exited nonzero"

CONFIG_COUNT="$(mosquitto_sub -h localhost -p "$PORT" \
  -t "${BASE_TOPIC}/+/config" -F '%t' -W 2 | sort -u | wc -l || true)"
EXPECTED_CONFIGS=0
while IFS='|' read -r _ _ _ _ _ attrs; do
  EXPECTED_CONFIGS=$((EXPECTED_CONFIGS + $(wc -w <<< "${attrs//,/ }")))
done < "${TMP_DIR}/drives.cache.pristine"
[[ "$CONFIG_COUNT" -eq "$EXPECTED_CONFIGS" ]] \
  || fail "expected $EXPECTED_CONFIGS discovery config messages, got $CONFIG_COUNT"

#######################################
# Assert one discovery config's device_class / unit via jq.
#######################################
expect_config() {
  local topic="$1" check="$2"
  local config
  config="$(mosquitto_sub -h localhost -p "$PORT" -t "$topic" -C 1 -W 2 || true)"
  [[ -n "$config" ]] || fail "no config received for $topic"
  jq -e "$check" <<< "$config" > /dev/null \
    || fail "config check failed for $topic: $config"
}

# h duration class variant (attr 9 with h+m+s raw, normalized by publish)
expect_config "${BASE_TOPIC}/sde_9/config" \
  '.device_class == "duration" and .unit_of_measurement == "h"'
# temperature class (attr 190, the non-194 temperature variant on sdc)
expect_config "${BASE_TOPIC}/sdc_190/config" \
  '.device_class == "temperature" and .unit_of_measurement == "°C"'
# config-driven: ms duration class variant (attr 3 Spin_Up_Time, WD Red)
expect_config "${BASE_TOPIC}/sdd_3/config" \
  '.device_class == "duration" and .unit_of_measurement == "ms"'
# config-driven: percentage unit, no device class (Intel 232)
expect_config "${BASE_TOPIC}/sdc_232/config" \
  '.device_class == "" and .unit_of_measurement == "%"'
# config-driven: data_size class with bytes unit (Kingston 241)
expect_config "${BASE_TOPIC}/sdb_241/config" \
  '.device_class == "data_size" and .unit_of_measurement == "B"'
# config-driven: hours transform on 240 (IronWolf)
expect_config "${BASE_TOPIC}/sde_240/config" \
  '.device_class == "duration" and .unit_of_measurement == "h"'

pass "broker: device_class/unit correct for duration and temperature variants"

pass "broker: discovery configs received on a single broker round"
echo "ALL TESTS PASSED"
