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

  # smartctl needs root on most setups; warn early, because the failure
  # mode downstream (unreadable drives) is otherwise easy to misread.
  # Purely informational: some setups allow unprivileged SMART reads.
  if (( EUID != 0 )); then
    echo "Warning: not running as root; smartctl may not be able to read drive data." >&2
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
