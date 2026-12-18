#!/bin/bash

#######################################
# publish_sensors.sh - Publish SMART sensor values of all drives in the
# system to MQTT for Home Assistant integration. Drive and sensor
# metadata is read from the cache written by discover_sensors.sh.
#
# Usage: publish_sensors.sh [OPTIONS]
#
# Options:
#   -b, --broker HOST     MQTT broker hostname (default: localhost)
#   -p, --port PORT       MQTT broker port (default: 1883)
#   -u, --user USERNAME   MQTT username
#   -P, --password PASS   MQTT password
#   -t, --topic TOPIC     MQTT base topic
#   -c, --cache-dir DIR   Cache directory (default: /var/cache/discover_sensors)
#   -h, --help            Show this help message
#
#######################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck disable=SC1091  # path is built at runtime via ${SCRIPT_DIR}
source "${SCRIPT_DIR}/lib/transforms.sh"
# shellcheck disable=SC1091  # path is built at runtime via ${SCRIPT_DIR}
source "${SCRIPT_DIR}/lib/sensor_config_logic.sh"

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        -b|--broker)
            MQTT_BROKER="$2"
            shift 2
            ;;
        -p|--port)
            MQTT_PORT="$2"
            shift 2
            ;;
        -u|--user)
            MQTT_USER="$2"
            shift 2
            ;;
        -P|--password)
            MQTT_PASSWORD="$2"
            shift 2
            ;;
        -t|--topic)
            MQTT_DISCOVERY_BASE_TOPIC="$2"
            shift 2
            ;;
        -c|--cache-dir)
            CACHE_DIR="$2"
            shift 2
            ;;
        -h|--help)
            grep '^# ' "$0" | sed -e 's/^# //' -e 's/^#//'
            exit 0
            ;;
        *)
            echo "Error: Unknown option $1" >&2
            echo "Use -h or --help for usage information" >&2
            exit 1
            ;;
    esac
done

# Readonly configuration (can be overridden by CLI args above)
readonly MQTT_BROKER MQTT_PORT MQTT_USER MQTT_PASSWORD MQTT_DISCOVERY_BASE_TOPIC CACHE_DIR

#######################################
# Load the drives cache written by discover_sensors.sh.
# Globals:
#   CACHE_DIR
# Outputs:
#   Writes error messages to STDERR if the cache is missing or empty.
#   Writes a status message to STDERR on success.
# Returns:
#   1 if the cache file is missing or contains no drives.
#   0 on success.
# Creates:
#   CACHED_DRIVES - Array of pipe-delimited drive records.
#######################################
load_drives_cache() {
  local cache_file="${CACHE_DIR}/drives.cache"

  if [[ ! -f "$cache_file" ]]; then
    echo "Error: drives cache not found at ${cache_file}. Run discover_sensors.sh first." >&2
    return 1
  fi

  mapfile -t CACHED_DRIVES < "$cache_file"

  if [[ ${#CACHED_DRIVES[@]} -eq 0 ]]; then
    echo "Error: drives cache at ${cache_file} is empty. Run discover_sensors.sh first." >&2
    return 1
  fi

  echo "Loaded ${#CACHED_DRIVES[@]} drive(s) from cache." >&2
}

#######################################
# Parse a pipe-delimited drive record from the cache.
# Record format:
#   drive|model|serial|capacity|drive_type|attribute_specs[|sector_size]
# The spec field holds comma-separated attribute specs: bare ids
# (generic semantics) and id:source[:transform] (config-driven).
# Only the drive path and spec list are used for publishing;
# the remaining fields are read as placeholders.
# Globals:
#   None
# Arguments:
#   $1 - drive_record: Pipe-delimited cache record.
# Outputs:
#   Writes a warning to STDERR if the record is malformed.
# Returns:
#   1 if the record is malformed.
#   0 on success.
# Creates:
#   DRIVE_PATH, ATTRIBUTES, SECTOR_SIZE
#######################################
parse_drive_record() {
  local record="$1"

  IFS='|' read -r DRIVE_PATH _ _ _ _ ATTRIBUTES SECTOR_SIZE \
    <<< "$record"

  if [[ -z "$DRIVE_PATH" || -z "$ATTRIBUTES" ]]; then
    echo "WARNING: Skipping malformed cache record: ${record}" >&2
    return 1
  fi
}

#######################################
# Handle publishing of all cached drive sensors.
# This is the main function that orchestrates SMART reading,
# value extraction and MQTT publishing.
# Globals:
#   MQTT_DISCOVERY_BASE_TOPIC
#   CACHED_DRIVES
# Arguments:
#   None
# Outputs:
#   Writes status messages to STDERR.
#   Publishes state and availability messages to MQTT.
# Returns:
#   1 if no cached drive's SMART data could be read (environment
#   problem, e.g. missing root privileges; nothing is published).
#   0 otherwise.
#######################################
handle_publish() {

  #######################################
  # Read the SMART attribute table of a drive with a single smartctl call.
  # Real smartctl prints a banner to STDOUT even on failure (e.g.
  # permission denied), so the exit code decides: bits 0-1 (command line
  # parse error, device open failure) mean no usable data. Higher bits
  # (SMART command problems, failing health) still come with a full
  # attribute table and must be used.
  # Globals:
  #   None
  # Arguments:
  #   $1 - drive_path: Full device path (e.g. /dev/sda).
  # Outputs:
  #   Writes a warning to STDERR if attributes cannot be read.
  # Returns:
  #   1 if no usable attribute table was returned.
  #   0 on success.
  # Creates:
  #   SMART_OUTPUT - Full smartctl attribute output.
  #######################################
  fetch_smart_output() {
    local drive_path="$1"
    local rc=0

    SMART_OUTPUT="$(smartctl -A "$drive_path" 2>/dev/null)" || rc=$?
    if (( (rc & 3) != 0 )) || [[ -z "$SMART_OUTPUT" ]]; then
      echo "WARNING: Could not read SMART attributes for ${drive_path}" >&2
      return 1
    fi
  }

  #######################################
  # Extract the raw value of one SMART attribute from smartctl output.
  # Takes only the first token of the raw column, as raw values can
  # contain multiple words (e.g. "0x0018 200 200 000").
  # Globals:
  #   None
  # Arguments:
  #   $1 - smartctl_output: Full smartctl attribute output.
  #   $2 - attr_id: SMART attribute ID.
  # Outputs:
  #   Writes the raw value to STDOUT.
  # Returns:
  #   1 if the attribute is missing or has no raw value.
  #   0 on success.
  #######################################
  extract_raw_value() {
    local smartctl_output="$1"
    local attr_id="$2"
    local raw_value

    raw_value="$(awk -v id="$attr_id" \
      '$1 == id { if (NF >= 10) { print $10 } exit }' \
      <<< "$smartctl_output")"

    if [[ -z "$raw_value" ]]; then
      return 1
    fi
    echo "$raw_value"
  }

  #######################################
  # Extract the normalized VALUE of one SMART attribute from smartctl
  # output (column 4). Used for attributes whose raw column is not the
  # meaningful metric.
  # Globals:
  #   None
  # Arguments:
  #   $1 - smartctl_output: Full smartctl attribute output.
  #   $2 - attr_id: SMART attribute ID.
  # Outputs:
  #   Writes the normalized value to STDOUT.
  # Returns:
  #   1 if the attribute is missing or has no value.
  #   0 on success.
  #######################################
  extract_normalized_value() {
    local smartctl_output="$1"
    local attr_id="$2"
    local value

    value="$(awk -v id="$attr_id" \
      '$1 == id { if (NF >= 4) { print $4 } exit }' \
      <<< "$smartctl_output")"

    if [[ -z "$value" ]]; then
      return 1
    fi
    echo "$value"
  }

  #######################################
  # Normalize a value for attributes with non-plain-numeric raw formats.
  # Globals:
  #   None
  # Arguments:
  #   $1 - attr_id: SMART attribute ID.
  #   $2 - value: Extracted value.
  # Outputs:
  #   Writes the normalized value to STDOUT.
  # Returns:
  #   0 on success.
  #######################################
  normalize_raw_value() {
    local attr_id="$1"
    local value="$2"

    case "$attr_id" in
      # 9 Power_On_Hours / 240 Head_Flying_Hours: some drives report
      # "38317h+15m+44.145s"; publish the leading hours count.
      9|240)
        if [[ "$value" =~ ^([0-9]+)h ]]; then
          value="${BASH_REMATCH[1]}"
        fi
        ;;
    esac
    echo "$value"
  }

  #######################################
  # Parse one attribute spec from the cache into SPEC_ID, SPEC_SOURCE,
  # SPEC_TRANSFORM and SPEC_BARE.
  # Bare id (SPEC_BARE=true): generic semantics - raw value, with
  # hours normalization for 9/240. "id:source[:transform]":
  # config-driven; transform is a function transform_<name>.
  # Globals:
  #   None
  # Arguments:
  #   $1 - spec: attribute spec from the cache.
  # Outputs:
  #   Writes a warning to STDERR if the spec is malformed.
  # Returns:
  #   1 if the spec is malformed.
  #   0 on success.
  # Creates:
  #   SPEC_ID, SPEC_SOURCE, SPEC_TRANSFORM, SPEC_BARE
  #######################################
  parse_attr_spec() {
    local spec="$1" rest
    SPEC_BARE=false
    SPEC_TRANSFORM=""
    IFS=':' read -r SPEC_ID SPEC_SOURCE SPEC_TRANSFORM rest <<< "$spec"

    if [[ "$spec" != *:* ]]; then
      SPEC_BARE=true
      SPEC_SOURCE="raw"
    fi

    if [[ -z "$SPEC_ID" || -n "$rest" ]] \
      || [[ ! "$SPEC_ID" =~ ^[0-9]+$ ]] \
      || [[ "$SPEC_SOURCE" != "raw" && "$SPEC_SOURCE" != "normalized" ]] \
      || [[ -n "$SPEC_TRANSFORM" \
        && ! "$SPEC_TRANSFORM" =~ ^[a-z_][a-z0-9_]*$ ]]; then
      echo "WARNING: malformed attribute spec '${spec}', skipping" >&2
      return 1
    fi
  }

  #######################################
  # Extract the published value for one attribute. Dispatches between
  # raw and normalized extraction by spec source, applies the spec's
  # transform function (config-driven specs) and falls back to the
  # built-in hours normalization for bare 9/240.
  # Globals:
  #   SPEC_TRANSFORM, SPEC_BARE
  # Arguments:
  #   $1 - smartctl_output: Full smartctl attribute output.
  #   $2 - attr_id: SMART attribute ID.
  #   $3 - source: "raw" or "normalized".
  # Outputs:
  #   Writes the value to STDOUT.
  # Returns:
  #   1 if the value cannot be extracted or the transform failed.
  #   0 on success.
  #######################################
  extract_sensor_value() {
    local smartctl_output="$1"
    local attr_id="$2"
    local source="$3"
    local value

    # SPEC_SOURCE is validated by parse_attr_spec; the internal error
    # below is a guard against future call sites bypassing that check -
    # an unknown source must fail loudly, not silently read raw.
    case "$source" in
      normalized)
        value="$(extract_normalized_value "$smartctl_output" "$attr_id")"
        ;;
      raw)
        value="$(extract_raw_value "$smartctl_output" "$attr_id")"
        ;;
      *)
        echo "Error: internal: unknown source '${source}' for attr ${attr_id}" >&2
        return 1
        ;;
    esac
    [[ -n "$value" ]] || return 1

    if [[ -n "$SPEC_TRANSFORM" ]]; then
      if ! declare -F "transform_${SPEC_TRANSFORM}" > /dev/null; then
        echo "WARNING: no transform function 'transform_${SPEC_TRANSFORM}' for ${attr_id}, marking offline" >&2
        return 1
      fi
      if ! value="$("transform_${SPEC_TRANSFORM}" "$value" "${SECTOR_SIZE:-}")" \
        || [[ -z "$value" ]]; then
        echo "WARNING: transform '${SPEC_TRANSFORM}' failed for ${attr_id}, marking offline" >&2
        return 1
      fi
    elif [[ "$SPEC_BARE" == true ]]; then
      value="$(normalize_raw_value "$attr_id" "$value")"
    fi
    echo "$value"
  }

  #######################################
  # Publish one sensor reading as JSON and mark the sensor available.
  # Globals:
  #   None (uses publish_mqtt / publish_sensor_available from common.sh)
  # Arguments:
  #   $1 - drive_path: Drive path without /dev/ prefix (e.g. sda).
  #   $2 - attr_id: SMART attribute ID.
  #   $3 - value: Raw sensor value.
  # Outputs:
  #   Publishes {"value": ...} to the state topic (retained=false)
  #   and "online" to the availability topic (retained=false).
  # Returns:
  #   None
  #######################################
  publish_sensor_state() {
    local drive_path="$1"
    local attr_id="$2"
    local value="$3"
    local payload

    payload="$(jq -nc --arg value "$value" '{"value": $value}')"
    publish_mqtt "/${drive_path}_${attr_id}/state" "$payload" "false"
    publish_sensor_available "/${drive_path}_${attr_id}/available"
  }

  #######################################
  # Mark one or all sensors of a drive as unavailable.
  # Only the availability topic is set to offline (retained); no state
  # message is published, so HA shows the sensor as unavailable.
  # Globals:
  #   None (uses publish_sensor_unavailable from common.sh)
  # Arguments:
  #   $1 - drive_path: Drive path without /dev/ prefix (e.g. sda).
  #   $2 - attr_list: Space-separated attribute specs; topics use the
  #        bare id part of each spec.
  # Outputs:
  #   Publishes "offline" to the availability topics (retained=true).
  #   Writes status messages to STDERR.
  # Returns:
  #   None
  #######################################
  mark_sensors_offline() {
    local drive_path="$1"
    local attr_list="$2"
    local spec attr_id

    for spec in $attr_list; do
      attr_id="${spec%%:*}"
      publish_sensor_unavailable "/${drive_path}_${attr_id}/available"
      echo "Marked ${drive_path} attr ${attr_id} offline" >&2
    done
  }

  local record
  local -A smart_outputs=() unreadable=()
  local parsed=0 readable=0

  # Phase 1: read every cached drive once. If not a single drive answers,
  # this is an environment problem (typically missing root privileges),
  # not a sensor problem: abort without publishing anything, so no mass
  # retained-offline wipes out the previous state in Home Assistant.
  for record in "${CACHED_DRIVES[@]}"; do
    parse_drive_record "$record" || continue
    parsed=$((parsed + 1))
    if fetch_smart_output "/dev/${DRIVE_PATH}"; then
      smart_outputs["$DRIVE_PATH"]="$SMART_OUTPUT"
      readable=$((readable + 1))
    else
      unreadable["$DRIVE_PATH"]=1
    fi
  done

  if (( parsed > 0 && readable == 0 )); then
    echo "Error: smartctl returned no data for any of the ${parsed} cached drive(s). Missing root privileges?" >&2
    return 1
  fi

  # Phase 2: publish; whole drives that stayed unreadable get all of
  # their cached sensors marked offline.
  for record in "${CACHED_DRIVES[@]}"; do
    parse_drive_record "$record" || continue

    if [[ -v "unreadable[${DRIVE_PATH}]" ]]; then
      mark_sensors_offline "$DRIVE_PATH" "${ATTRIBUTES//,/ }"
      continue
    fi
    SMART_OUTPUT="${smart_outputs[${DRIVE_PATH}]}"

    local attr_id raw_value spec
    for spec in ${ATTRIBUTES//,/ }; do
      parse_attr_spec "$spec" || continue
      attr_id="$SPEC_ID"
      if raw_value="$(extract_sensor_value "$SMART_OUTPUT" "$attr_id" \
        "$SPEC_SOURCE")"; then
        publish_sensor_state "$DRIVE_PATH" "$attr_id" "$raw_value"
        echo "Published ${DRIVE_PATH} attr ${attr_id}: ${raw_value}" >&2
      else
        # Single attribute gone: mark only this sensor offline.
        mark_sensors_offline "$DRIVE_PATH" "$attr_id"
      fi
    done
  done
}


#######################################
# Main script execution.
# Orchestrates environment checks, broker verification, cache loading
# and publishing of all cached drive sensors.
# Globals:
#   All global variables defined above
# Arguments:
#   None (uses command-line arguments parsed earlier)
# Outputs:
#   Writes status/error messages to STDERR.
# Returns:
#   Exit status from the last command (0 on success, 1 on failure).
#######################################

check_environment
check_MQTT_broker
load_drives_cache
handle_publish