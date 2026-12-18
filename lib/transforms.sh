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
# STUB until 2.5: pass the value through unchanged.
# Real implementation: treat the raw value as a hour count.
# Arguments:
#   $1 - attribute value
# Outputs:
#   The unmodified value on STDOUT.
#######################################
transform_hours_prefix() {
  local value="$1"
  printf '%s\n' "$value"
}

#######################################
# STUB until 2.5: pass the value through unchanged.
# Real implementation: convert LBA counts to bytes using the entry's
# sector_size.
# Arguments:
#   $1 - attribute value
# Outputs:
#   The unmodified value on STDOUT.
#######################################
transform_lba_to_bytes() {
  local value="$1"
  printf '%s\n' "$value"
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
