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

BASE_TOPIC="${TEST_BASE_TOPIC:-homeassistant/sensor/host_testhost}"
TEST_MQTT_PORT="${TEST_MQTT_PORT:-18884}"
MOCKS="${SCRIPT_DIR}/mocks"

#######################################
# Expected published value for one attribute of a drive fixture.
# Mirrors extract_sensor_value() in publish_sensors.sh (test oracle):
# raw column for most attributes, normalized VALUE column for 232/233,
# and hours-prefix stripping for 9/240.
#######################################
raw_of() {
  local dev="$1" attr="$2" raw

  case "$attr" in
    232|233)
      raw="$(awk -v id="$attr" '$1 == id { if (NF >= 4) { print $4 } exit }' \
        "$MOCKS/${dev}"_*.txt)"
      ;;
    *)
      raw="$(awk -v id="$attr" '$1 == id { if (NF >= 10) { print $10 } exit }' \
        "$MOCKS/${dev}"_*.txt)"
      ;;
  esac

  if [[ ( "$attr" == 9 || "$attr" == 240 ) && "$raw" =~ ^([0-9]+)h ]]; then
    raw="${BASH_REMATCH[1]}"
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

# Expected attribute sets per drive (computed from the attribute tables
# in discover_sensors.sh and the fixtures).
declare -A EXPECTED_ATTRS=(
  [sda]="1,3,4,5,7,9,10,12,194,195,197,198,199"
  [sdb]="1,9,12,181,182,187,194,233,241,242"
  [sdc]="5,9,12,183,184,187,232,233,241,242"
  [sdd]="1,3,4,5,7,9,10,11,12,192,193,194,197,198,199,200"
  [sde]="1,3,4,5,7,9,10,12,191,192,193,194,195,197,198,199,240,241,242"
)

while IFS='|' read -r drive _ _ _ drive_type attrs; do
  [[ -v "EXPECTED_ATTRS[$drive]" ]] || fail "unexpected drive in cache: $drive"
  [[ "$attrs" == "${EXPECTED_ATTRS[$drive]}" ]] \
    || fail "attr set mismatch for $drive:
  expected: ${EXPECTED_ATTRS[$drive]}
  actual:   $attrs"
  [[ -n "$drive_type" ]] || fail "empty drive type for $drive"
done < "$CACHE_FILE"
pass "discover: cache contains 5 drives with expected attribute sets"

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

while IFS='|' read -r drive _ _ _ _ attrs; do
  for attr in ${attrs//,/ }; do
    avail_topic="${BASE_TOPIC}/${drive}_${attr}/available"
    if [[ "$drive" == "sdz" || ( "$drive" == "sdd" && "$attr" == "177" ) ]]; then
      expect_message "-h localhost -p 1883 -t ${avail_topic} -m offline -q 1 -r"
      offline_count=$((offline_count + 1))
      continue
    fi

    raw="$(raw_of "$drive" "$attr")"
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

# ms duration class variant (attr 3 Spin_Up_Time)
expect_config "${BASE_TOPIC}/sdd_3/config" \
  '.device_class == "duration" and .unit_of_measurement == "ms"'
# h duration class variant (attr 9 with h+m+s raw, normalized by publish)
expect_config "${BASE_TOPIC}/sde_9/config" \
  '.device_class == "duration" and .unit_of_measurement == "h"'
# percentage unit, no device class (attr 232, normalized value)
expect_config "${BASE_TOPIC}/sdc_232/config" \
  '.device_class == "" and .unit_of_measurement == "%"'

pass "broker: device_class/unit correct for duration and percentage variants"

pass "broker: discovery configs received on a single broker round"
echo "ALL TESTS PASSED"
