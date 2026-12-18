#!/bin/bash
# lib/sensor_config_logic.sh - Device-specific attribute configuration:
# validation, loading and drive matching for the MQTT sensor bridge
# scripts. Standalone: needs jq on PATH, but no functions from common.sh.
#
# Expects the caller to have set (or accepted defaults of):
#   SENSOR_CONFIG_FILE (empty/unset = feature disabled)

[[ -n "${_SENSOR_CONFIG_LOGIC_SOURCED:-}" ]] && return 0
readonly _SENSOR_CONFIG_LOGIC_SOURCED=1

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
      ( select(($r|type) == "object")
        | $r | keys[] as $k
        | if $k == "version" or $k == "drives" then empty
          else "root: unknown key \"\($k)\" (allowed: version, drives)" end ),
      ( if (($r.version? // null) == 1) then empty
        else "root: version must be 1 (found \($r.version? // "missing"))" end ),
      ( if (($r.drives? // null) | type) == "array" then empty
        else "root: drives must be an array" end )
  ' "$config_file"
}

#######################################
# Validation chunk: per-entry checks (unknown entry keys, sector_size).
# Emits one error string per problem on STDOUT (empty output = valid).
# Arguments:
#   $1 - path to the config file
# Returns:
#   jq's exit code (nonzero = the chunk itself crashed).
#######################################
validate_config_entry_checks() {
  local config_file="$1"
  jq -r '
    . as $r
    | ($r.drives? // null) | select(type == "array") | to_entries[] as $e
    | ("drives[\($e.key)]") as $w
    | ( select(($e.value|type) == "object")
        | $e.value | keys[] as $k
        | if $k == "comment" or $k == "match" or $k == "sector_size"
            or $k == "attributes"
          then empty
          else "\($w): unknown key \"\($k)\" (allowed: comment, match, sector_size, attributes)"
          end ),
      ( if (($e.value.sector_size? // null) == null) then empty
        elif (($e.value.sector_size? | type) == "number"
              and ($e.value.sector_size? | floor) == $e.value.sector_size?
              and $e.value.sector_size? > 0) then empty
        else "\($w).sector_size: must be a positive integer (bytes per sector)" end )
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
# Only checks the transform's shape here (string, name pattern); whether
# a transform function of that name exists is checked by
# validate_sensor_config, which sees the loaded transform functions.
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
            | $a.value | keys[] as $k
            | if $k == "name" or $k == "source" or $k == "transform"
                or $k == "device_class" or $k == "unit"
              then empty
              else "\($aw): unknown key \"\($k)\" (allowed: name, source, transform, device_class, unit)"
              end ),
          ( select(($a.value|type) == "object")
            | if (($a.value.source? // "raw") == "raw"
                  or ($a.value.source? // "raw") == "normalized")
              then empty
              else "\($aw).source: must be raw or normalized" end ),
          ( select(($a.value|type) == "object")
            | ($a.value.transform? // null) as $t
            | if $t == null then empty
              elif ($t|type) == "string" then
                ( if ($t | test("^[a-z_][a-z0-9_]*$")) then empty
                  else "\($aw).transform: invalid name \"\($t | gsub("\\n"; " "))\" (must match ^[a-z_][a-z0-9_]*$)" end )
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
# Requires the transform functions to be defined already (source
# lib/transforms.sh first; it also loads SENSOR_TRANSFORMS_FILE).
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

  local errors="" chunk_out chunk_rc chunk
  for chunk in validate_config_root_checks validate_config_entry_checks \
               validate_config_match_checks \
               validate_config_attributes_checks; do
    chunk_out="$("$chunk" "$config_file")"
    chunk_rc=$?
    if (( chunk_rc != 0 )); then
      echo "Error: internal: config validation chunk '${chunk}' crashed (jq rc=${chunk_rc})" >&2
      return 1
    fi
    errors+="${chunk_out}"
  done

  # Transform existence checks run here, not in the jq chunks, because
  # they need the bash function table. Only reached when the structure
  # is otherwise valid.
  if [[ -z "$errors" ]]; then
    local tlist tlist_rc=0 tpath tname
    tlist="$(jq -r '
      (.drives? // null) | select(type == "array") | to_entries[] as $e
      | (($e.value.attributes? // null) | type) as $at
      | select($at == "object")
      | $e.value.attributes | to_entries[]
      | select((.value|type) == "object")
      | (.value.transform? // "") as $t
      | select($t != "")
      | "drives[\($e.key)].attributes[\(.key)]|\($t)"' \
      "$config_file")" || tlist_rc=$?
    if (( tlist_rc != 0 )); then
      echo "Error: internal: transform list extraction crashed (jq rc=${tlist_rc})" >&2
      return 1
    fi
    while IFS='|' read -r tpath tname; do
      [[ -n "$tpath" ]] || continue
      if ! declare -F "transform_${tname}" > /dev/null; then
        errors+="${tpath}: unknown transform \"${tname}\" (no function transform_${tname} defined)"$'\n'
      fi
    done <<< "$tlist"
  fi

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
# Arguments:
#   None
# Outputs:
#   Validation errors on STDERR.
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
#   attr<TAB>source<TAB>transform<TAB>device_class<TAB>unit<TAB>name<TAB>sector_size
#   (defaults: source "raw", transform/device_class/unit/sector_size
#   empty, name = id; sector_size is the entry-level value, the same on
#   every line).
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
    (.drives[$idx].sector_size? // "") as $ss
    | (.drives[$idx].attributes? // {}) | to_entries[]
    | [ .key,
        (.value.source? // "raw"),
        (.value.transform? // ""),
        (.value.device_class? // ""),
        (.value.unit? // ""),
        (.value.name? // .key),
        $ss ] | @tsv' \
    <<< "$SENSOR_CONFIG_JSON")" || rc=$?
  if (( rc != 0 )); then
    echo "Error: internal: config attribute extraction crashed (jq rc=${rc})" >&2
    return 1
  fi
  [[ -n "$attrs" ]] || return 0
  printf '%s\n' "$attrs"
}
