#!/bin/bash
# lib/common.sh - Shared functions for MQTT sensor bridge scripts.
# Expects the caller to have set (or accepted defaults of):
#   MQTT_BROKER, MQTT_PORT, MQTT_USER, MQTT_PASSWORD,
#   MQTT_DISCOVERY_BASE_TOPIC, CACHE_DIR, HOST_NAME

[[ -n "${_MQTT_SENSORS_LIB_SOURCED:-}" ]] && return 0
readonly _MQTT_SENSORS_LIB_SOURCED=1

# Defaults (NOT readonly - callers may override via CLI before readonly-ing)
MQTT_BROKER="${MQTT_BROKER:-localhost}"
MQTT_PORT="${MQTT_PORT:-1883}"
MQTT_USER="${MQTT_USER:-}"
MQTT_PASSWORD="${MQTT_PASSWORD:-}"
HOST_NAME="${HOST_NAME:-$(hostname | tr '-' '_')}"
MQTT_DISCOVERY_BASE_TOPIC="${MQTT_DISCOVERY_BASE_TOPIC:-homeassistant/sensor/host_${HOST_NAME}}"
CACHE_DIR="${CACHE_DIR:-/var/cache/discover_sensors}"

#######################################
# Check if required commands are available in the environment.
# Globals:
#   None
# Arguments:
#   None
# Outputs:
#   Writes error messages to STDERR if commands are missing.
# Returns:
#   1 if mosquitto_pub, smartctl, or jq is not found.
#   0 if all required commands are available.
#######################################
check_environment() {
  local environment_error=false

  # Check if mosquitto_pub is installed.
  if ! command -v mosquitto_pub &> /dev/null; then
    echo "Error: mosquitto_pub not found. Install mosquitto-clients." >&2
    environment_error=true
  fi

  # Check if smartctl is insalled.
  if ! command -v smartctl &> /dev/null; then
    echo "Error: smartctl not found. Install smartmontools." >&2
    environment_error=true
  fi

  # Check if jq is installed.
  if ! command -v jq &> /dev/null; then
    echo "Error: jq not found. Install jq." >&2
    environment_error=true
  fi

  # Check if nc is installed (required by check_MQTT_broker).
  if ! command -v nc &> /dev/null; then
    echo "Error: nc not found. Install netcat (e.g. netcat-openbsd)." >&2
    environment_error=true
  fi

  if [[ "$environment_error" = true ]]; then
    exit 1
  fi
}

#######################################
# Check if a MQTT Broker is running and reachable.
# Globals:
#   MQTT_BROKER
#   MQTT_PORT
# Arguments:
#   None
# Outputs:
#   Writes error message to STDERR if broker is unavailable.
# Returns:
#   Exits with status 1 if broker is not available.
#   Returns 0 if broker is reachable.
#######################################
check_MQTT_broker() {
  if ! nc -z "$MQTT_BROKER" "$MQTT_PORT" 2>/dev/null; then
    echo "Error: MQTT broker not available at ${MQTT_BROKER}:${MQTT_PORT}" >&2
    exit 1
  fi
}

#######################################
# Publish a sensor value to MQTT broker.
# Globals: MQTT_BROKER MQTT_PORT MQTT_USER MQTT_PASSWORD
# Arguments: $1 topic_suffix, $2 value, $3 retained (true/1)
#######################################
publish_mqtt() {
  local topic_suffix="$1"
  local value="$2"
  local retained="$3"
  local full_topic="${MQTT_DISCOVERY_BASE_TOPIC}${topic_suffix}"

  # Build the command as an array: no empty-argument bug, no word splitting
  local -a cmd=(mosquitto_pub -h "$MQTT_BROKER" -p "$MQTT_PORT"
                -t "$full_topic" -m "$value" -q 1)
  if [[ "$retained" == "true" || "$retained" == "1" ]]; then
    cmd+=(-r)
  fi
  if [[ -n "$MQTT_USER" ]]; then
    cmd+=(-u "$MQTT_USER" -P "$MQTT_PASSWORD")
  fi
  "${cmd[@]}"
}

#######################################
# Publish a message indicating a sensor is available.
# Globals:
#   None (uses publish_mqtt which uses MQTT globals)
# Arguments:
#   $1 - topic_suffix: The suffix to append to the base MQTT topic.
# Outputs:
#   Publishes "online" to the ../available topic with retained=false.
# Returns:
#   None
#######################################
publish_sensor_available() {
  local topic_suffix="$1"
  publish_mqtt "$topic_suffix" "online" "false"
}

#######################################
# Publish a message indicating a sensor is unavailable.
# Globals:
#   None (uses publish_mqtt which uses MQTT globals)
# Arguments:
#   $1 - topic_suffix: The suffix to append to the base MQTT topic.
# Outputs:
#   Publishes "offline" to the ../available topic with retained=true.
# Returns:
#   None
#######################################
publish_sensor_unavailable() {
  local topic_suffix="$1"
  publish_mqtt "$topic_suffix" "offline" "true"
}

#######################################
# Device-specific attribute configuration.
#
# Set SENSOR_CONFIG_FILE (default: empty = feature disabled, every drive
# falls back to the generic attribute set only) before calling
# load_sensor_config. The loader validates loudly: unknown versions, keys
# or transforms are errors, not silently ignored.
# Globals:
#   SENSOR_CONFIG_FILE (caller-provided path, optional)
#   SENSOR_CONFIG_JSON (set by load_sensor_config: compact config JSON,
#                       empty when disabled or before loading)
#######################################
SENSOR_CONFIG_FILE="${SENSOR_CONFIG_FILE:-}"
SENSOR_CONFIG_JSON=""

# Transforms a config attribute may reference; implemented in code.
KNOWN_TRANSFORMS=(hours_prefix lba_to_bytes)

# HA device_class values known to work with this project's discovery
# messages. Used for non-fatal load-time warnings only: the user owns the
# value (see README, "Device-specific attribute configuration").
KNOWN_HA_DEVICE_CLASSES=(temperature duration data_size)

#######################################
# Validation chunk: root-level checks (object, version, drives array).
# Emits one error string per problem on STDOUT (empty output = valid).
# Arguments:
#   $1 - path to the config file
# Returns:
#   jq's exit code (nonzero = the chunk itself crashed).
#######################################
validate_config_root_checks() {
  local config_file="$1"
  jq -r '
    . as $r
    | ( if (($r|type) == "object") then empty
        else "root: config must be a JSON object" end ),
      ( if (($r.version? // null) == 1) then empty
        else "root: version must be 1 (found \($r.version? // "missing"))" end ),
      ( if (($r.drives? // null) | type) == "array" then empty
        else "root: drives must be an array" end )
  ' "$config_file"
}

#######################################
# Validation chunk: per-entry match-object checks.
# Emits one error string per problem on STDOUT (empty output = valid).
# Arguments:
#   $1 - path to the config file
# Returns:
#   jq's exit code (nonzero = the chunk itself crashed).
#######################################
validate_config_match_checks() {
  local config_file="$1"
  jq -r '
    . as $r
    | ($r.drives? // null) | select(type == "array") | to_entries[] as $e
    | ("drives[\($e.key)]") as $w
    | ( if (($e.value|type) == "object") then empty
        else "\($w): entry must be an object" end ),
      ( if (($e.value.match? // null) | type) == "object" then
          ( $e.value.match as $m
            | ( $m | keys[] as $k
                | if $k == "serials" or $k == "model" or $k == "family"
                  then empty
                  else "\($w).match: unknown key \"\($k)\" (allowed: serials, model, family)"
                  end ),
            ( if ($m | keys | length) == 0
              then "\($w).match: define at least one of serials, model, family"
              else empty end ),
            ( $m | keys[] as $k
              | ( if (($m[$k]|type) != "string" and ($m[$k]|type) != "array")
                  then "\($w).match.\($k): must be a string or a list of strings"
                  else empty end ) ),
            ( $m | keys[] as $k
              | select(($m[$k]|type) == "array")
              | ( if ($m[$k] | length) == 0
                  then "\($w).match.\($k): list must not be empty"
                  else empty end ) ),
            ( $m | keys[] as $k
              | select(($m[$k]|type) == "array")
              | $m[$k][]
              | if type == "string" then empty
                else "\($w).match.\($k): list elements must be strings" end ) )
      else "\($w).match: must be an object" end )
  ' "$config_file"
}

#######################################
# Validation chunk: per-entry attributes checks.
# Reads TRANSFORM_RE from the environment (alternation of
# KNOWN_TRANSFORMS, built by validate_sensor_config).
# Emits one error string per problem on STDOUT (empty output = valid).
# Arguments:
#   $1 - path to the config file
# Returns:
#   jq's exit code (nonzero = the chunk itself crashed).
#######################################
validate_config_attributes_checks() {
  local config_file="$1"
  jq -r '
    . as $r
    | ($r.drives? // null) | select(type == "array") | to_entries[] as $e
    | ("drives[\($e.key)]") as $w
    | (($e.value.attributes? // null) | type) as $at
    | ( if $at == "object" then empty
        else "\($w).attributes: must be an object" end ),
      ( select($at == "object")
        | $e.value.attributes | to_entries[] as $a
        | ("\($w).attributes[\($a.key)]") as $aw
        | ( if ($a.key | test("^[0-9]+$")) then empty
            else "\($aw): attribute id must be numeric" end ),
          ( if (($a.value|type) == "object") then empty
            else "\($aw): must be an object" end ),
          ( select(($a.value|type) == "object")
            | if (($a.value.source? // "raw") == "raw"
                  or ($a.value.source? // "raw") == "normalized")
              then empty
              else "\($aw).source: must be raw or normalized" end ),
          ( select(($a.value|type) == "object")
            | ($a.value.transform? // null) as $t
            | if $t == null then empty
              elif ($t|type) == "string" then
                ( if ($t | test("^(" + $ENV.TRANSFORM_RE + ")$")) then empty
                  else "\($aw).transform: unknown transform \"\($t)\"" end )
              else "\($aw).transform: must be a string" end ),
          ( select(($a.value|type) == "object")
            | (($a.value.device_class? // null) | type) as $t
            | if $t == "null" or $t == "string" then empty
              else "\($aw).device_class: must be a string" end ),
          ( select(($a.value|type) == "object")
            | (($a.value.unit? // null) | type) as $t
            | if $t == "null" or $t == "string" then empty
              else "\($aw).unit: must be a string" end ),
          ( select(($a.value|type) == "object")
            | (($a.value.name? // null) | type) as $t
            | if $t == "null" or $t == "string" then empty
              else "\($aw).name: must be a string" end ) )
  ' "$config_file"
}

#######################################
# Validate the sensor configuration file.
# Globals:
#   KNOWN_TRANSFORMS
# Arguments:
#   $1 - path to the config file
# Outputs:
#   One error line per validation problem on STDERR.
# Returns:
#   0 if the config is valid, 1 otherwise (invalid config or a crashed
#   validation chunk).
#######################################
validate_sensor_config() {
  local config_file="$1"

  if [[ ! -f "$config_file" ]]; then
    echo "Error: sensor config file not found: ${config_file}" >&2
    return 1
  fi
  if ! jq empty "$config_file" 2>/dev/null; then
    echo "Error: sensor config is not valid JSON: ${config_file}" >&2
    return 1
  fi

  local transform_re
  transform_re="$(IFS='|'; echo "${KNOWN_TRANSFORMS[*]}")"
  export TRANSFORM_RE="$transform_re"

  local errors="" chunk_out chunk_rc chunk
  for chunk in validate_config_root_checks validate_config_match_checks \
               validate_config_attributes_checks; do
    chunk_out="$("$chunk" "$config_file")"
    chunk_rc=$?
    if (( chunk_rc != 0 )); then
      echo "Error: internal: config validation chunk '${chunk}' crashed (jq rc=${chunk_rc})" >&2
      return 1
    fi
    errors+="${chunk_out}"
  done

  if [[ -n "$errors" ]]; then
    echo "Error: invalid sensor config ${config_file}:" >&2
    while IFS= read -r line; do echo "  $line" >&2; done <<< "$errors"
    return 1
  fi
}

#######################################
# Load and validate the sensor configuration.
# Globals:
#   SENSOR_CONFIG_FILE (input, optional; empty = feature disabled)
#   SENSOR_CONFIG_JSON (output: compact config JSON, empty if disabled)
#   KNOWN_HA_DEVICE_CLASSES
# Arguments:
#   None
# Outputs:
#   Validation errors and non-fatal device_class warnings on STDERR.
# Returns:
#   0 if no config is configured or loading succeeded, 1 on any
#   validation error.
#######################################
load_sensor_config() {
  SENSOR_CONFIG_JSON=""

  [[ -n "${SENSOR_CONFIG_FILE:-}" ]] || return 0
  if [[ ! -f "$SENSOR_CONFIG_FILE" ]]; then
    echo "Error: sensor config file not found: ${SENSOR_CONFIG_FILE}" >&2
    return 1
  fi
  if ! jq empty "$SENSOR_CONFIG_FILE" 2>/dev/null; then
    echo "Error: sensor config is not valid JSON: ${SENSOR_CONFIG_FILE}" >&2
    return 1
  fi
  validate_sensor_config "$SENSOR_CONFIG_FILE" || return 1

  # Non-fatal: warn on device_class values outside the known set. The user
  # owns the value (see README), but a typo should be visible immediately.
  local dc klass known
  while IFS= read -r dc; do
    known=false
    for klass in "${KNOWN_HA_DEVICE_CLASSES[@]}"; do
      if [[ "$klass" == "$dc" ]]; then known=true; break; fi
    done
    if [[ "$known" == false ]]; then
      echo "Warning: device_class '${dc}' is not in the known set (${KNOWN_HA_DEVICE_CLASSES[*]}). Verify that Home Assistant accepts it." >&2
    fi
  done < <(jq -r '
    [.drives[]?.attributes? // {}
     | to_entries[]
     | .value.device_class? // empty
     | select(. != "")] | unique | .[]' "$SENSOR_CONFIG_FILE")

  SENSOR_CONFIG_JSON="$(jq -c . "$SENSOR_CONFIG_FILE")"
}

#######################################
# Match a drive against the loaded sensor configuration.
#
# An entry matches when ALL provided match keys match (a key given as a
# list matches if ANY of its elements matches). Among matching entries the
# one with the strongest key wins (serial > model > family); ties are
# broken by file order, with a warning naming the competing entries.
# Globals:
#   SENSOR_CONFIG_JSON
# Arguments:
#   $1 serial, $2 model, $3 family (empty string = unknown/not reported)
# Outputs:
#   One line per attribute of the winning entry on STDOUT:
#   attr<TAB>source<TAB>transform<TAB>device_class<TAB>unit<TAB>name
#   (defaults: source "raw", transform/device_class/unit empty, name = id).
#   Nothing if no config is loaded, no entry matches, or the winning entry
#   defines no attributes. Ambiguity warnings on STDERR.
# Returns:
#   0 on success, 1 if the matching jq program crashed.
#######################################
match_drive_config() {
  local serial="$1" model="$2" family="$3"
  [[ -n "${SENSOR_CONFIG_JSON:-}" ]] || return 0

  local candidates rc=0
  candidates="$(jq -r --arg serial "$serial" --arg model "$model" \
                 --arg family "$family" '
    def in_list($v; $l):
      if ($l|type) == "array" then any($l[]; . == $v) else $v == $l end;
    . as $r
    | ($r.drives? // null) | select(type == "array") | to_entries[] as $e
    | ( ($e.value.match?.serials? // null) as $ms
      | ($e.value.match?.model?   // null) as $mm
      | ($e.value.match?.family?  // null) as $mf
      | select(
          ($ms == null or in_list($serial; $ms)) and
          ($mm == null or in_list($model;  $mm)) and
          ($mf == null or in_list($family; $mf)))
      | (if $ms != null then 3 elif $mm != null then 2 else 1 end) as $lvl
      | [$lvl, $e.key, ($e.value.comment? // "")] | @tsv )' \
    <<< "$SENSOR_CONFIG_JSON")" || rc=$?
  if (( rc != 0 )); then
    echo "Error: internal: drive config matching crashed (jq rc=${rc})" >&2
    return 1
  fi
  [[ -n "$candidates" ]] || return 0

  local best_level
  best_level="$(awk -F'\t' 'BEGIN { m = 0 }
                            { if ($1 + 0 > m) m = $1 + 0 }
                            END { print m }' <<< "$candidates")"

  local -a winners=()
  local competing="" lvl idx comment
  while IFS=$'\t' read -r lvl idx comment; do
    if [[ "$lvl" == "$best_level" ]]; then
      winners+=("${idx}")
      competing+="; ${comment:-<unnamed entry ${idx}>}"
    fi
  done <<< "$candidates"

  if (( ${#winners[@]} > 1 )); then
    echo "Warning: ${#winners[@]} config entries match a drive at the same level; using the first (entry index ${winners[0]}). Competing entries:${competing}" >&2
  fi

  local attrs rc=0
  attrs="$(jq -r --argjson idx "${winners[0]}" '
    (.drives[$idx].attributes? // {}) | to_entries[]
    | [ .key,
        (.value.source? // "raw"),
        (.value.transform? // ""),
        (.value.device_class? // ""),
        (.value.unit? // ""),
        (.value.name? // .key) ] | @tsv' \
    <<< "$SENSOR_CONFIG_JSON")" || rc=$?
  if (( rc != 0 )); then
    echo "Error: internal: config attribute extraction crashed (jq rc=${rc})" >&2
    return 1
  fi
  [[ -n "$attrs" ]] || return 0
  printf '%s\n' "$attrs"
}
