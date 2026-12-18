#!/bin/bash

#######################################
# discover_sensors.sh - Discover SMART attributes of all drives in the system
# and publish discovery messages to MQTT for Home Assistant integration.
#
# Usage: discover_sensors.sh [OPTIONS]
#
# Options:
#   -b, --broker HOST     MQTT broker hostname (default: localhost)
#   -p, --port PORT       MQTT broker port (default: 1883)
#   -u, --user USERNAME   MQTT username
#   -P, --password PASS   MQTT password
#   -t, --topic TOPIC     MQTT discovery base topic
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
      echo "Error: Unknown option ${1}" >&2
      echo "Use -h or --help for usage information" >&2
      exit 1
      ;;
  esac
done

# Readonly configuration (can be overridden by CLI args above)
readonly MQTT_BROKER MQTT_PORT MQTT_USER MQTT_PASSWORD MQTT_DISCOVERY_BASE_TOPIC CACHE_DIR

# Generic SMART attributes, detected for every drive type. Everything
# vendor-specific is configured via sensors config (SENSOR_CONFIG_FILE)
# instead of being hard-coded here.
readonly -A COMMON_ATTRS=(
  [4]="Start_Stop_Count"
  [5]="Reallocated_Sector_Ct"
  [9]="Power_On_Hours"
  [10]="Spin_Retry_Count"
  [12]="Power_Cycle_Count"
  [190]="Airflow_Temperature_Cel"
  [191]="GW_Power_Cycle_Count"
  [194]="Temperature_Celsius"
  [197]="Current_Pending_Sector"
  [198]="Offline_Uncorrectable"
  [199]="UDMA_CRC_Error_Count"
)

readonly -A ATTRS_CLASS_MAP=(
  [4]=""
  [5]=""
  [9]="duration_h"
  [10]=""
  [12]=""
  [190]="temperature"
  [191]=""
  [194]="temperature"
  [197]=""
  [198]=""
  [199]=""
)

readonly -A CLASS_UOM_MAP=(
  ["temperature"]="°C"
  ["duration_h"]="h"
  ["duration_ms"]="ms"
  ["data_size"]="B"
  ["percent"]="%"
)

readonly CACHE_TYPES=("drives" "sensors")

#######################################
# Initialize caches needed for this script using script variables.
# Globals:
#   CACHE_DIR
#   CACHE_TYPES
# Arguments:
#   None
# Outputs:
#   None
# Returns:
#   None
# Creates:
#   CACHED_DRIVES - Array of cached drive records
#   CACHED_SENSORS - Array of cached sensor records
#   DRIVES_CACHE_FILE - Path to drives cache file
#   SENSORS_CACHE_FILE - Path to sensors cache file
#######################################
init_caches() {
  # Create dir for cache files
  mkdir -p "$CACHE_DIR"

  # Load available cache files if exist, if not create them.
  for type in "${CACHE_TYPES[@]}"; do
    # cache_file contains full path of cache file
    local cache_file="$CACHE_DIR/${type}.cache"

    # create cache file if it doesn't exist
    if [[ ! -f "$cache_file" ]]; then
      touch "$cache_file"
    fi

    # Create array variable named CACHED_<TYPE> (e.g., CACHED_DRIVES)
    local array_var
    array_var="CACHED_$(tr '[:lower:]' '[:upper:]' <<< "$type")"
    mapfile -t "$array_var" < "$cache_file" || true

    # Create <TYPE>_CACHE_FILE variable (e.g., DRIVE_CACHE_FILE)
    local cache_path
    cache_path="$(tr '[:lower:]' '[:upper:]' <<< "$type")_CACHE_FILE"
    declare -g "$cache_path"="$cache_file"
  done
}

#######################################
# Publish a discovery message to MQTT for Home Assistant auto-discovery.
# Globals:
#   None (uses publish_mqtt which uses MQTT globals)
# Arguments:
#   $1 - topic_suffix: The config topic suffix.
#   $2 - message: The JSON discovery message.
# Outputs:
#   Publishes the discovery message as retained to MQTT.
# Returns:
#   None
#######################################
publish_discovery() {
  local topic_suffix="$1"
  local message="$2"
  publish_mqtt "$topic_suffix" "$message" "true"
}

#######################################
# Handle all sensors of drives, including discovery and announcements.
# This is the main function that orchestrates drive discovery,
# SMART attribute detection, change detection, and MQTT publishing.
# Globals:
#   HOST_NAME
#   MQTT_DISCOVERY_BASE_TOPIC
#   CACHE_DIR
#   COMMON_ATTRS
#   ATTRS_CLASS_MAP
#   CLASS_UOM_MAP
#   DRIVES_CACHE_FILE
#   CURRENT_DRIVES
#   CACHED_DRIVES
#   MISSING_DRIVES_RECORDS
#   MISSING_ATTRS_BY_DRIVE
#   SENSOR_CONFIG_JSON
#   DRIVE_FAMILY
#   MATCHED_CONFIG_TSV
# Arguments:
#   None
# Outputs:
#   Writes status messages to STDERR.
#   Publishes discovery and state messages to MQTT.
# Returns:
#   1 if drive discovery fails.
#   0 on success.
#######################################
handle_drives() {

  # Side maps keyed by drive name (without /dev/ prefix); not cached.
  # DRIVE_FAMILY: model family from smartctl -i, used for config matching.
  # MATCHED_CONFIG_TSV: match_drive_config output per drive, reused by
  # publish_drive_discovery for the config-driven discovery messages.
  declare -g -A DRIVE_FAMILY=()
  declare -g -A MATCHED_CONFIG_TSV=()

  #######################################
  # Discover currently installed drives in the system.
  # Globals:
  #   None
  # Arguments:
  #   None
  # Outputs:
  #   Writes detection status to STDERR.
  # Returns:
  #   1 if no drives were found.
  #   0 on success.
  # Creates:
  #   CURRENT_DRIVES - Array containing all detected drive paths.
  #######################################
  discover_drives() {
    # SENSORS_DEV_DIR allows tests to point discovery at a fixture
    # directory instead of /dev.
    mapfile -t CURRENT_DRIVES < <(
      find "${SENSORS_DEV_DIR:-/dev}" -maxdepth 1 \
        \( -name 'sd[a-z]' -o -name 'nvme[0-9]n[0-9]' \
        -o -name 'hd[a-z]' -o -name 'vd[a-z]' \) \
        2>/dev/null | sed "s|${SENSORS_DEV_DIR:-/dev}/||" | sort)
    # Check if any drives were found
    if [[ ${#CURRENT_DRIVES[@]} -eq 0 ]]; then
      echo "No drives found." >&2
      return 1
    fi
    echo "Detected drives: ${CURRENT_DRIVES[*]}" >&2
  }

  #######################################
  # Detect if each drive is HDD, SSD, or NVME and extract metadata.
  # Globals:
  #   CURRENT_DRIVES
  #   DRIVE_FAMILY
  # Arguments:
  #   None
  # Outputs:
  #   Writes error messages to STDERR if drive info cannot be retrieved.
  # Returns:
  #   1 if smartctl returned no information for any drive (environment
  #   problem, e.g. missing root privileges); 0 otherwise.
  # Modifies:
  #   CURRENT_DRIVES - Enriches each entry with model, serial, capacity, type.
  #   DRIVE_FAMILY - Maps drive name to its model family (may be empty).
  #######################################
  detect_drive_types() {
    local new_drives=()
    local info_failures=0

    for drive in "${CURRENT_DRIVES[@]}"; do
      local drive_type smartctl_output model serial capacity family
      case "$drive" in
        nvme*)
          drive_type="nvme"
          ;;
        sd*|hd*|vd*)
          # || true: a failing smartctl must not kill the script via
          # set -e. Real smartctl prints a banner to STDOUT even on
          # failure (e.g. permission denied), so the exit code decides:
          # bits 0-1 (parse error, device open failure) mean no usable
          # data; higher bits (SMART/health problems) still come with a
          # full table and must be used.
          local info_rc=0
          smartctl_output=$(smartctl -i "/dev/${drive}" 2>/dev/null) || info_rc=$?
          if (( (info_rc & 3) != 0 )) || [[ -z "$smartctl_output" ]]; then
            echo "ERROR: Could not get info for ${drive}" >&2
            info_failures=$((info_failures + 1))
            continue
          fi

          model=$(echo "${smartctl_output}" | awk -F: '
            /^[[:space:]]*Device Model:/ {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
            print $2
          }')
          serial=$(echo "${smartctl_output}" | awk -F: '
            /^[[:space:]]*Serial Number:/ {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
            print $2
          }')
          family=$(echo "${smartctl_output}" | awk -F: '
            /^[[:space:]]*Model Family:/ {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
            print $2
          }')
          capacity=$(echo "${smartctl_output}" | awk -F'[][]' \
            '/User Capacity:/ {print $2}')

          if grep -qiE \
            "Solid State|SSD|NAND|Rotation Rate.* 1" \
            <<< "${smartctl_output}"; then
            drive_type="ssd"
          elif grep -qiE \
            "Rotation Rate.*[0-9]+ rpm" \
            <<< "${smartctl_output}"; then
            drive_type="hdd"
          else
            drive_type="unknown"
          fi
          ;;
        *)
          echo "ERROR: Drive detected which is not NVME, HDD, or SSD!" >&2
          ;;
      esac
      DRIVE_FAMILY["$drive"]="${family:-}"
      # Build pipe-delimited record and store in temporary array
      new_drives+=("${drive}|${model}|${serial}|${capacity}|${drive_type}")
    done
    # If not a single drive gave us information, this is an environment
    # problem (typically missing root privileges), not an empty machine:
    # abort loudly instead of "succeeding" with zero drives and writing
    # an empty cache over a good one.
    if [[ ${#new_drives[@]} -eq 0 ]]; then
      echo "Error: smartctl returned no drive information for any of the ${#CURRENT_DRIVES[@]} detected drives. Missing root privileges?" >&2
      return 1
    fi
    # Replace global CURRENT_DRIVES with enriched data
    CURRENT_DRIVES=("${new_drives[@]}")
  }

  #######################################
  # Detect available SMART attributes for each drive and build the
  # attribute spec list. Generic attributes stay bare ids; attributes
  # configured for this drive become "id:source" or
  # "id:source:transform" specs (intersected with what the drive
  # actually reports; a config attr shared with the generic set wins).
  # Globals:
  #   CURRENT_DRIVES
  #   COMMON_ATTRS
  #   SENSOR_CONFIG_JSON
  #   DRIVE_FAMILY
  #   MATCHED_CONFIG_TSV
  # Arguments:
  #   None
  # Outputs:
  #   Writes warning messages to STDERR if attributes cannot be read or
  #   a config attribute is not reported by the drive.
  # Returns:
  #   None
  # Modifies:
  #   CURRENT_DRIVES - Appends the attribute spec list and the config
  #     entry's sector_size to each drive entry.
  #   MATCHED_CONFIG_TSV - Maps drive name to match_drive_config output.
  #######################################
  detect_smart_attributes() {
    local updated_drives=()
    for drive in "${CURRENT_DRIVES[@]}"; do
      local drive_path="/dev/${drive%%|*}"
      local drive_name="${drive%%|*}"
      local -a raw_ids=() detected_attributes=()
      local attribute_output attr_rc=0
      attribute_output=$(smartctl -A "$drive_path" 2>/dev/null) || attr_rc=$?
      if (( (attr_rc & 3) != 0 )) || [[ -z "$attribute_output" ]]; then
        echo "WARNING: Could not get SMART attributes for ${drive_path}" >&2
        continue
      fi

      # Collect every numeric attribute id the drive reports; filtering
      # happens below (generic set) and via the config merge.
      while IFS= read -r line; do
        [[ "$line" =~ ^ID#|^#|^[[:space:]]*$ ]] && continue
        local attr_id
        attr_id=$(echo "${line}" | awk '{print $1}')

        if [[ "$attr_id" =~ ^[0-9]+$ ]]; then
          raw_ids+=("$attr_id")
        fi
      done <<< "$attribute_output"

      if [[ ${#raw_ids[@]} -gt 0 ]]; then
        readarray -t detected_attributes < <(
        printf '%s\n' "${raw_ids[@]}" | sort -n -u)

        local has_194=false
        for attr in "${detected_attributes[@]}"; do
          [[ "$attr" == "194" ]] && has_194=true && break
        done

        # remove attribute 190 if 194 is present
        if [[ "$has_194" == true ]]; then
          local temp_attrs=()
          for attr in "${detected_attributes[@]}"; do
            [[ "$attr" != "190" ]] && temp_attrs+=("$attr")
          done
          detected_attributes=("${temp_attrs[@]}")
          unset temp_attrs
        fi
      fi

      # Generic attributes stay bare ids; config attributes become specs.
      # Keyed by id, so a config attr shared with the generic set
      # replaces the bare form.
      declare -A spec_by_id=()
      declare -A detected_map=()
      for attr in "${detected_attributes[@]}"; do
        detected_map["$attr"]=1
        if [[ -v COMMON_ATTRS[$attr] ]]; then
          spec_by_id["$attr"]="$attr"
        fi
      done

      local config_tsv=""
      if [[ -n "${SENSOR_CONFIG_JSON:-}" ]]; then
        local c_model c_serial
        IFS='|' read -r _ c_model c_serial _ _ <<< "$drive"
        if ! config_tsv="$(match_drive_config "$c_serial" "$c_model" \
          "${DRIVE_FAMILY[$drive_name]:-}")"; then
          echo "WARNING: drive config matching failed for ${drive_path}; continuing with generic attributes only" >&2
          config_tsv=""
        fi
      fi
      MATCHED_CONFIG_TSV["$drive_name"]="$config_tsv"

      if [[ -n "$config_tsv" ]]; then
        # Parsed with awk, not read: TSV fields can be empty and read
        # with IFS=$'\t' collapses consecutive tabs (whitespace IFS).
        local c_attr spec
        while IFS=$'\t' read -r c_attr spec; do
          [[ -n "$c_attr" ]] || continue
          if [[ -n "${detected_map[$c_attr]:-}" ]]; then
            spec_by_id["$c_attr"]="$spec"
          else
            echo "WARNING: config attribute ${c_attr} is not reported by ${drive_path}, skipped" >&2
          fi
        done < <(awk -F'\t' \
          '$1 != "" { s = $1 ":" $2; if ($3 != "") s = s ":" $3; print $1 "\t" s }' \
          <<< "$config_tsv")
      fi

      # Spec list sorted by attribute id, comma separated.
      local -a sorted_ids=() specs=()
      if (( ${#spec_by_id[@]} > 0 )); then
        mapfile -t sorted_ids < <(printf '%s\n' "${!spec_by_id[@]}" | sort -n)
        for attr in "${sorted_ids[@]}"; do
          specs+=("${spec_by_id[$attr]}")
        done
      fi
      local attrs_csv="${specs[*]}"
      attrs_csv="${attrs_csv// /,}"

      # Sector size from the matched config entry (empty if unset), used
      # by transforms at publish time.
      local drive_sector_size=""
      if [[ -n "$config_tsv" ]]; then
        drive_sector_size="$(awk -F'\t' 'NR == 1 { print $7; exit }' \
          <<< "$config_tsv")"
      fi

      # Append attributes and sector size as final pipe-delimited fields
      updated_drives+=("${drive}|${attrs_csv}|${drive_sector_size}")
    done

    # Replace global array
    CURRENT_DRIVES=("${updated_drives[@]}")
  }

  #######################################
  # Detect which drives are new, missing, or have changed attributes.
  # Globals:
  #   CURRENT_DRIVES
  #   CACHED_DRIVES
  # Arguments:
  #   None
  # Outputs:
  #   Writes status messages to STDERR.
  # Returns:
  #   None
  # Creates:
  #   MISSING_DRIVES_RECORDS - Array of missing drive records.
  #   MISSING_ATTRS_BY_DRIVE - Associative array mapping drive paths to missing attribute IDs.
  #######################################
  detect_drive_changes() {
    #######################################
    # Extract the drive path from a pipe-delimited drive record.
    # Arguments:
    #   $1 - drive_record: Pipe-delimited string containing drive data.
    # Returns:
    #   The drive path (first field before the first | character).
    #######################################
    get_drive_path() {
      echo "${1%%|*}"
    }

    # Create new, missing and changed drives variables.
    local new_drives=() missing_drives=() changed_drives=()

    # Build associative arrays: drive_path -> full_record
    declare -A current_drives_map cached_drives_map

    # for each drive in CURRENT_DRIVES, map path to rest of content
    for drive in "${CURRENT_DRIVES[@]}"; do
      current_drives_map["$(get_drive_path "$drive")"]="$drive"
    done
    # for each drive in CACHED_DRIVES (file) map path to rest of content
    for drive in "${CACHED_DRIVES[@]}"; do
      cached_drives_map["$(get_drive_path "$drive")"]="$drive"
    done

    # Find new drives (in current, but not in cached)
    for drive in "${!current_drives_map[@]}"; do
      # Search for uncached drives and write to new_drives
      [[ -z "${cached_drives_map[$drive]:-}" ]] && new_drives+=("$drive")
    done

    if [[ ${#new_drives[*]} -gt 0 ]]; then
      echo "New drives: ${new_drives[*]}" >&2
    else
      echo "No new drives detected!" >&2
    fi

    # Find missing drives (in cached, not in current)
    for drive in "${!cached_drives_map[@]}"; do
      [[ -z "${current_drives_map[$drive]:-}" ]] && missing_drives+=("$drive")
    done

    if [[ ${#missing_drives[@]} -gt 0 ]]; then
      echo "ERROR: Missing drives: ${missing_drives[*]}" >&2
      declare -g MISSING_DRIVES_RECORDS=()
      for drive in "${missing_drives[@]}"; do
        MISSING_DRIVES_RECORDS+=("${cached_drives_map[$drive]}")
      done
    else
      echo "No missing drives, hurrey!" >&2
    fi

    # Find changed drives (in both, but different records)
    for drive in "${!cached_drives_map[@]}"; do
      # Drive already exists in cached_drives_map and records differ
      [[ -n "${cached_drives_map[$drive]:-}" && "${current_drives_map[$drive]:-}" \
        != "${cached_drives_map[$drive]:-}" ]] && changed_drives+=("$drive")
    done

    # Detect missing attributes for existing drives
    # Global: drive_path -> "attr_id1 attr_id2..."
    declare -g -A MISSING_ATTRS_BY_DRIVE=()
    for drive in "${!current_drives_map[@]}"; do
      if [[ -n "${cached_drives_map[$drive]:-}" ]]; then

        # extract needed fields from maps
        IFS='|' read -r _ _ _ _ _ current_attributes <<< \
          "${current_drives_map[$drive]}"
        IFS='|' read -r _ _ _ _ _ cached_attributes <<< \
          "${cached_drives_map[$drive]}"

        # Find attributes in cached but not current. Specs are compared
        # by their id part: a source/transform change alone re-triggers
        # discovery but does not count as a missing attribute.
        local missing_attrs=()
        for cached_spec in ${cached_attributes//,/ }; do
          local cached_id="${cached_spec%%:*}"
          local found=false
          for current_spec in ${current_attributes//,/ }; do
            [[ "$cached_id" == "${current_spec%%:*}" ]] \
              && found=true && break
          done
          [[ "$found" == false ]] && missing_attrs+=("$cached_id")
        done

        # Store missing attributes for this drive
        if [[ ${#missing_attrs[@]} -gt 0 ]]; then
          MISSING_ATTRS_BY_DRIVE["$drive"]="${missing_attrs[*]}"
          echo "WARNING: Missing attributes for ${drive}: ${missing_attrs[*]}" \
            >&2
        fi
      fi
    done

    if [[ ${#changed_drives[@]} -eq 0 ]]; then
      echo "No drive attribute changes detected!" >&2
    fi
  }

  #######################################
  # Send discovery messages for each drive's available sensors.
  # Creates MQTT discovery topics for Home Assistant to auto-create sensor entities.
  # Bare attribute ids use the generic name/class/unit tables;
  # "id:source[:transform]" specs are config-driven: name, device_class
  # and unit come from the matched config entry and are passed through
  # unchecked (the user owns them; see README).
  # Globals:
  #   HOST_NAME
  #   MQTT_DISCOVERY_BASE_TOPIC
  #   CURRENT_DRIVES
  #   COMMON_ATTRS
  #   ATTRS_CLASS_MAP
  #   CLASS_UOM_MAP
  #   MATCHED_CONFIG_TSV
  # Arguments:
  #   None
  # Outputs:
  #   Writes processing status to STDERR.
  #   Publishes discovery messages to MQTT.
  # Returns:
  #   None
  #######################################
  publish_drive_discovery() {
    for drive in "${CURRENT_DRIVES[@]}"; do
      IFS='|' read -r drive_path model serial_number capacity drive_type \
        attributes <<< "$drive"
      echo "Processing: ${drive_path}, Model: ${model}, Serial: ${serial_number}"

      for spec in ${attributes//,/ }; do
        # Topics/unique_id always use the bare attribute id.
        local attr_id="${spec%%:*}"
        local attr_name device_class ha_device_class unit

        if [[ "$spec" == *:* ]]; then
          # Config-driven attribute: fields from the matched entry.
          # awk, not read: TSV fields can be empty and read with
          # IFS=$'\t' collapses consecutive tabs (whitespace IFS).
          local cfg_dc="" cfg_unit="" cfg_name=""
          local matched_tsv="${MATCHED_CONFIG_TSV[$drive_path]:-}"
          if [[ -n "$matched_tsv" ]]; then
            cfg_dc="$(awk -F'\t' -v id="$attr_id" \
              '$1 == id { print $4; exit }' <<< "$matched_tsv")"
            cfg_unit="$(awk -F'\t' -v id="$attr_id" \
              '$1 == id { print $5; exit }' <<< "$matched_tsv")"
            cfg_name="$(awk -F'\t' -v id="$attr_id" \
              '$1 == id { print $6; exit }' <<< "$matched_tsv")"
          fi
          attr_name="${cfg_name:-$attr_id}"
          ha_device_class="$cfg_dc"
          unit="$cfg_unit"
        else
          attr_name="${COMMON_ATTRS[$attr_id]:-}"
          [[ -z "$attr_name" ]] && continue

          # Look up device class and unit from mappings
          device_class="${ATTRS_CLASS_MAP[$attr_id]:-}"
          unit=""
          if [[ -n "$device_class" ]]; then
            unit="${CLASS_UOM_MAP[$device_class]:-}"
          fi

          # duration_h/duration_ms are internal unit variants of the HA
          # "duration" class: strip the unit suffix and let the unit carry
          # the scale. Internal classes without an HA equivalent (percent)
          # publish no device_class at all - HA rejects unknown classes,
          # a unit-only sensor is the valid representation.
          ha_device_class="$device_class"
          ha_device_class="${ha_device_class%_h}"
          ha_device_class="${ha_device_class%_ms}"
          case "$ha_device_class" in
            ""|temperature|duration|data_size) ;;
            *) ha_device_class="" ;;
          esac
        fi

        # Create different topics needed for state, availability and config
        local state_topic="${MQTT_DISCOVERY_BASE_TOPIC}/${drive_path}_${attr_id}/state"
        local avail_topic="${MQTT_DISCOVERY_BASE_TOPIC}/${drive_path}_${attr_id}/available"

        message=$(jq -n \
          --arg name "${drive_path} ${attr_name//_/ }" \
          --arg uid "${HOST_NAME}_${drive_path}_${attr_id}" \
          --arg st "${state_topic}" \
          --arg av "${avail_topic}" \
          --arg dc "$ha_device_class" \
          --arg uom "$unit" \
          --arg model "$model" \
          --arg serial_number "$serial_number" \
          --arg drive_path "$drive_path" \
          '{
            name: $name,
            unique_id: $uid,
            state_topic: $st,
            value_template: "{{ value_json.value }}",
            unit_of_measurement: $uom,
            device_class: $dc,
            state_class: "measurement",
            availability: [{topic: $av}],
            device: {
              identifiers: [$serial_number],
              name: ("Drive " + $drive_path),
              model: $model,
              serial: $serial_number
            }
          }')
        # Publish config as suffix relative to the base topic; the
        # state/availability topics inside the JSON payload stay absolute.
        publish_discovery "/${drive_path}_${attr_id}/config" "$message"
      done
    done
  }

  #######################################
  # Publish sensors which are not available anymore by setting their
  # availability topic as offline.
  # Globals:
  #   MQTT_DISCOVERY_BASE_TOPIC
  #   MISSING_DRIVES_RECORDS
  #   MISSING_ATTRS_BY_DRIVE
  # Arguments:
  #   None
  # Outputs:
  #   Writes status messages to STDERR.
  #   Publishes offline messages to MQTT availability topics.
  # Returns:
  #   None
  #######################################
  publish_unavailable_sensors() {
    for drive in "${MISSING_DRIVES_RECORDS[@]}"; do
      IFS='|' read -r drive_path _ _ _ _ attributes <<< "$drive"

      for spec in ${attributes//,/ }; do
        local attr_id="${spec%%:*}"
        publish_sensor_unavailable "/${drive_path}_${attr_id}/available"
        echo "${drive_path}_${attr_id} not available"
      done
    done

    # Handle missing attributes on existing drives
    for drive_path in "${!MISSING_ATTRS_BY_DRIVE[@]}"; do
      for attr_id in ${MISSING_ATTRS_BY_DRIVE[$drive_path]}; do
        publish_sensor_unavailable "/${drive_path}_${attr_id}/available"
        echo "${drive_path}_${attr_id} not available"
      done
    done
  }


  if ! discover_drives; then
    echo "ERROR: Drive discovery failed, skipping to next sensor type." >&2
    return 1
  fi
  detect_drive_types
  detect_smart_attributes
  detect_drive_changes
  publish_drive_discovery
  publish_unavailable_sensors
  printf '%s\n' "${CURRENT_DRIVES[@]}" > "$DRIVES_CACHE_FILE"
}


#######################################
# Main script execution.
# Orchestrates environment checks, broker verification,
# cache initialization, and drive handling.
# Globals:
#   All global variables defined above
# Arguments:
#   None (uses command-line arguments parsed earlier)
# Outputs:
#   Writes status/error messages to STDERR.
# Returns:
#   Exit status from the last command (typically 0 on success, 1 on failure).
#######################################

check_environment
check_MQTT_broker
init_caches
# Config must load before detection: it decides the attribute specs.
# Invalid config aborts loudly; the existing cache stays untouched.
load_sensor_config
handle_drives
