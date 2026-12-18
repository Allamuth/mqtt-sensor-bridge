#!/bin/bash
# lib/transforms.sh - Transform functions for device-specific attribute
# configuration. Sourced by the bridge scripts and the unit tests.

[[ -n "${_MQTT_SENSOR_TRANSFORMS_SOURCED:-}" ]] && return 0
readonly _MQTT_SENSOR_TRANSFORMS_SOURCED=1

#######################################
# Transform calling convention.
#
# A transform is any function named transform_<name>:
#   $1      - the attribute value to transform (raw or normalized,
#             as configured in the sensor config)
#   $2      - sector size in bytes from the matched drive entry's
#             sector_size field (empty if unset; required by transforms
#             that need it)
#   STDOUT  - the transformed value (exactly one line)
#   Returns - 0 on success; non-zero means the transform failed (the
#             reading is treated as an error by publish_sensors.sh)
#
# Transform names must match ^[a-z_][a-z0-9_]*$ (enforced by
# validate_sensor_config).
#
# Built-ins are defined below. Users add their own via
# SENSOR_TRANSFORMS_FILE (a path to a bash file), which is sourced once,
# after the built-ins. Redefining an already-defined transform_ function
# is a hard error - no silent shadowing.
# WARNING: sourcing SENSOR_TRANSFORMS_FILE executes arbitrary bash code;
# only point it at files you trust.
#######################################

#######################################
# Extract the leading hour count from power-on hours style values:
# "38317h+15m+44.145s" -> "38317". Input that does not start with
# <number>h is a transform failure (loud; the sensor goes offline).
# Arguments:
#   $1 - attribute value
# Outputs:
#   The hour count on STDOUT.
# Returns:
#   1 if the value does not match ^[0-9]+h.
#######################################
transform_hours_prefix() {
  local value="$1"
  if [[ "$value" =~ ^([0-9]+)h ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
    return 0
  fi
  echo "transform_hours_prefix: value '${value}' does not start with <number>h" >&2
  return 1
}

#######################################
# Convert an LBA count to bytes using the drive's sector size.
# Arguments:
#   $1 - attribute value (LBA count)
#   $2 - sector size in bytes (config entry's sector_size)
# Outputs:
#   The size in bytes on STDOUT.
# Returns:
#   1 if the value is not numeric or sector_size is missing/invalid.
#######################################
transform_lba_to_bytes() {
  local value="$1" sector_size="${2:-}"
  if [[ ! "$value" =~ ^[0-9]+$ ]]; then
    echo "transform_lba_to_bytes: value '${value}' is not numeric" >&2
    return 1
  fi
  if [[ ! "$sector_size" =~ ^[1-9][0-9]*$ ]]; then
    echo "transform_lba_to_bytes: sector_size not set or invalid; set \"sector_size\" in the drive's config entry" >&2
    return 1
  fi
  echo $(( value * sector_size ))
}

# User-defined transforms, loaded once at source time. Duplicates are a
# hard error so a user file can never silently shadow a built-in.
if [[ -n "${SENSOR_TRANSFORMS_FILE:-}" ]]; then
  if [[ ! -f "$SENSOR_TRANSFORMS_FILE" ]]; then
    echo "Error: SENSOR_TRANSFORMS_FILE not found: ${SENSOR_TRANSFORMS_FILE}" >&2
    exit 1
  fi
  declare -A _TRANSFORMS_SAVED=()
  while IFS= read -r _t; do
    _TRANSFORMS_SAVED["$_t"]="$(declare -f "$_t")"
  done < <(compgen -A function | grep '^transform_' || true)
  for _t in "${!_TRANSFORMS_SAVED[@]}"; do
    unset -f "$_t"
  done
  # shellcheck disable=SC1090  # user-provided file, path from env
  source "$SENSOR_TRANSFORMS_FILE"
  # With the built-ins unset, any pre-existing transform_ name that is
  # defined again must come from the user file: a duplicate.
  while IFS= read -r _t; do
    if [[ -n "${_TRANSFORMS_SAVED["$_t"]:-}" ]]; then
      echo "Error: duplicate transform '${_t#transform_}' in ${SENSOR_TRANSFORMS_FILE} (already defined)" >&2
      exit 1
    fi
  done < <(compgen -A function | grep '^transform_' || true)
  # Restore built-ins the user file did not define.
  for _t in "${!_TRANSFORMS_SAVED[@]}"; do
    eval "${_TRANSFORMS_SAVED["$_t"]}"
  done
  unset _TRANSFORMS_SAVED
fi
