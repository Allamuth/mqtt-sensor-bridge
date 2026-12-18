#!/bin/bash
# Unit tests for the sensor config functions in lib/sensor_config_logic.sh
# (validate_sensor_config, load_sensor_config, match_drive_config).
# Standalone - no broker, no mocks needed.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck disable=SC1091  # path is built at runtime via ${REPO}
source "${REPO}/lib/transforms.sh"
# shellcheck disable=SC1091  # path is built at runtime via ${REPO}
source "${REPO}/lib/sensor_config_logic.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
check() { [[ "$2" == "$3" ]] || fail "$1: expected [$3] got [$2]"; echo "PASS: $1"; }

# 1. valid example config passes
if ! validate_sensor_config "${REPO}/config/sensors_config.example.json" 2>"$T/e1"; then
  fail "example config rejected: $(cat "$T/e1")"
fi
echo "PASS: example config accepted"

# 2. missing version rejected
echo '{"drives":[]}' > "$T/noversion.json"
validate_sensor_config "$T/noversion.json" 2>"$T/e2" && fail "missing version accepted"
grep -q "version must be 1 (found missing)" "$T/e2" || fail "wrong error: $(cat "$T/e2")"
echo "PASS: missing version rejected"

# 3. wrong version rejected
echo '{"version":2,"drives":[]}' > "$T/v2.json"
validate_sensor_config "$T/v2.json" 2>"$T/e3" && fail "version 2 accepted"
grep -q "found 2" "$T/e3" || fail "wrong error: $(cat "$T/e3")"
echo "PASS: version 2 rejected"

# 4. drives not an array rejected
echo '{"version":1,"drives":{}}' > "$T/baddrives.json"
validate_sensor_config "$T/baddrives.json" 2>"$T/e4" && fail "drives object accepted"
grep -q "drives must be an array" "$T/e4" || fail "wrong error: $(cat "$T/e4")"
echo "PASS: non-array drives rejected"

# 5. root not an object rejected
echo '["nope"]' > "$T/rootarr.json"
validate_sensor_config "$T/rootarr.json" 2>"$T/e5" && fail "array root accepted"
grep -q "must be a JSON object" "$T/e5" || fail "wrong error: $(cat "$T/e5")"
echo "PASS: non-object root rejected"

# 6. invalid JSON rejected with distinct message
echo '{"version":1,' > "$T/broken.json"
validate_sensor_config "$T/broken.json" 2>"$T/e6" && fail "broken JSON accepted"
grep -q "not valid JSON" "$T/e6" || fail "wrong error: $(cat "$T/e6")"
echo "PASS: invalid JSON rejected"

# 7. missing file rejected
validate_sensor_config "$T/does-not-exist.json" 2>"$T/e7" && fail "missing file accepted"
grep -q "not found" "$T/e7" || fail "wrong error: $(cat "$T/e7")"
echo "PASS: missing file rejected"

# 8. match-object checks (2b)
echo '{"version":1,"drives":[{"match":{"firmware":"x"},"attributes":{}}]}' > "$T/unkkey.json"
validate_sensor_config "$T/unkkey.json" 2>"$T/e8" && fail "unknown match key accepted"
grep -q 'unknown key "firmware"' "$T/e8" || fail "wrong error: $(cat "$T/e8")"
echo "PASS: unknown match key rejected"

echo '{"version":1,"drives":[{"match":{},"attributes":{}}]}' > "$T/emptymatch.json"
validate_sensor_config "$T/emptymatch.json" 2>"$T/e9" && fail "empty match accepted"
grep -q "define at least one of serials, model, family" "$T/e9" || fail "wrong error: $(cat "$T/e9")"
echo "PASS: empty match rejected"

echo '{"version":1,"drives":[{"match":"sda","attributes":{}}]}' > "$T/matchstr.json"
validate_sensor_config "$T/matchstr.json" 2>"$T/e10" && fail "string match accepted"
grep -q ".match: must be an object" "$T/e10" || fail "wrong error: $(cat "$T/e10")"
echo "PASS: non-object match rejected"

echo '{"version":1,"drives":[{"match":{"model":["a","b"]},"attributes":{}}]}' > "$T/modellist.json"
validate_sensor_config "$T/modellist.json" 2>"$T/e11" || fail "valid model list rejected: $(cat "$T/e11")"
echo "PASS: model list accepted"

echo '{"version":1,"drives":[{"match":{"model":[]},"attributes":{}}]}' > "$T/emptylist.json"
validate_sensor_config "$T/emptylist.json" 2>"$T/e12" && fail "empty model list accepted"
grep -q "list must not be empty" "$T/e12" || fail "wrong error: $(cat "$T/e12")"
echo "PASS: empty match list rejected"

echo '{"version":1,"drives":[{"match":{"family":["a",7]},"attributes":{}}]}' > "$T/badelem.json"
validate_sensor_config "$T/badelem.json" 2>"$T/e13" && fail "non-string list element accepted"
grep -q "list elements must be strings" "$T/e13" || fail "wrong error: $(cat "$T/e13")"
echo "PASS: non-string list element rejected"

echo '{"version":1,"drives":[{"match":{"model":7},"attributes":{}}]}' > "$T/numkey.json"
validate_sensor_config "$T/numkey.json" 2>"$T/e14" && fail "numeric match key accepted"
grep -q "must be a string or a list of strings" "$T/e14" || fail "wrong error: $(cat "$T/e14")"
echo "PASS: numeric match key rejected"

# 9. attribute checks (2c)
echo '{"version":1,"drives":[{"match":{"model":"m"},"attributes":{"231":{"name":"x","source":"raw","transform":"my_own"}}}]}' > "$T/badtransform.json"
validate_sensor_config "$T/badtransform.json" 2>"$T/e15" && fail "unknown transform accepted"
grep -q 'unknown transform "my_own"' "$T/e15" || fail "wrong error: $(cat "$T/e15")"
echo "PASS: unknown transform rejected"
grep -q 'no function transform_my_own defined' "$T/e15" || fail "missing-function hint missing: $(cat "$T/e15")"
echo "PASS: unknown transform names missing function"

# 9b. transform function checks (2.3c)
echo '{"version":1,"drives":[{"match":{"model":"m"},"attributes":{"231":{"source":"raw","transform":"dummy_ok"}}}]}' > "$T/oktrans.json"
transform_dummy_ok() { printf '%s\n' "$1"; }
validate_sensor_config "$T/oktrans.json" 2>"$T/e25" || fail "declared transform rejected: $(cat "$T/e25")"
echo "PASS: declared transform accepted"

echo '{"version":1,"drives":[{"match":{"model":"m"},"attributes":{"231":{"source":"raw","transform":"Bad Name"}}}]}' > "$T/badname.json"
validate_sensor_config "$T/badname.json" 2>"$T/e26" && fail "invalid transform name accepted"
grep -q "invalid name" "$T/e26" || fail "wrong error: $(cat "$T/e26")"
echo "PASS: invalid transform name rejected"

cat > "$T/user.sh" <<'EOF'
transform_mycheck() { printf '%s\n' "$1"; }
EOF
echo '{"version":1,"drives":[{"match":{"model":"m"},"attributes":{"231":{"source":"raw","transform":"mycheck"}}}]}' > "$T/uc.json"
REPO="$REPO" SENSOR_TRANSFORMS_FILE="$T/user.sh" bash -c '
  source "$REPO/lib/transforms.sh"
  source "$REPO/lib/sensor_config_logic.sh"
  validate_sensor_config "$1" 2>&1' _ "$T/uc.json" > "$T/e27" \
  || fail "user transform rejected: $(cat "$T/e27")"
echo "PASS: user transform file accepted"

cat > "$T/dup.sh" <<'EOF'
transform_hours_prefix() { :; }
EOF
REPO="$REPO" SENSOR_TRANSFORMS_FILE="$T/dup.sh" bash -c '
  source "$REPO/lib/transforms.sh"' 2>"$T/e28" && fail "duplicate transform accepted"
grep -q "duplicate transform 'hours_prefix'" "$T/e28" || fail "wrong error: $(cat "$T/e28")"
echo "PASS: duplicate transform rejected"

REPO="$REPO" SENSOR_TRANSFORMS_FILE="$T/does-not-exist.sh" bash -c '
  source "$REPO/lib/transforms.sh"' 2>"$T/e29" && fail "missing transforms file accepted"
grep -q "not found" "$T/e29" || fail "wrong error: $(cat "$T/e29")"
echo "PASS: missing transforms file rejected"

# 9c. sector_size entry checks (2.5)
cat > "$T/ss_ok.json" <<'EOF'
{ "version": 1, "drives": [ { "match": { "model": "m" }, "sector_size": 512,
  "attributes": { "241": { "source": "raw", "transform": "lba_to_bytes" } } } ] }
EOF
validate_sensor_config "$T/ss_ok.json" 2>"$T/e30" || fail "valid sector_size rejected: $(cat "$T/e30")"
echo "PASS: valid sector_size accepted"

for bad in 0 -512 '"512"' 512.5 true; do
  cat > "$T/ss_bad.json" <<EOF
{ "version": 1, "drives": [ { "match": { "model": "m" }, "sector_size": $bad,
  "attributes": { "241": { "source": "raw" } } } ] }
EOF
  validate_sensor_config "$T/ss_bad.json" 2>"$T/e31" \
    && fail "invalid sector_size accepted: $bad"
  grep -q "sector_size: must be a positive integer" "$T/e31" \
    || fail "wrong error for $bad: $(cat "$T/e31")"
done
echo "PASS: invalid sector_size values rejected"

# 9d. unknown-key checks at root, entry and attribute level (2.6)
cat > "$T/uk_root.json" <<'EOF'
{ "version": 1, "extraneous": true, "drives": [ { "match": { "model": "m" },
  "attributes": { "5": {} } } ] }
EOF
validate_sensor_config "$T/uk_root.json" 2>"$T/e32" \
  && fail "unknown root key accepted"
grep -q 'root: unknown key "extraneous" (allowed: version, drives)' "$T/e32" \
  || fail "wrong error: $(cat "$T/e32")"
echo "PASS: unknown root key rejected"

cat > "$T/uk_entry.json" <<'EOF'
{ "version": 1, "drives": [ { "match": { "model": "m" }, "sector": 512,
  "attributes": { "5": {} } } ] }
EOF
validate_sensor_config "$T/uk_entry.json" 2>"$T/e33" \
  && fail "unknown entry key accepted"
grep -q 'drives\[0\]: unknown key "sector" (allowed: comment, match, sector_size, attributes)' "$T/e33" \
  || fail "wrong error: $(cat "$T/e33")"
echo "PASS: unknown entry key rejected"

cat > "$T/uk_attr.json" <<'EOF'
{ "version": 1, "drives": [ { "match": { "model": "m" },
  "attributes": { "5": { "source": "raw", "uom": "%" } } } ] }
EOF
validate_sensor_config "$T/uk_attr.json" 2>"$T/e34" \
  && fail "unknown attribute key accepted"
grep -q 'drives\[0\].attributes\[5\]: unknown key "uom" (allowed: name, source, transform, device_class, unit)' "$T/e34" \
  || fail "wrong error: $(cat "$T/e34")"
echo "PASS: unknown attribute key rejected"

echo '{"version":1,"drives":[{"match":{"model":"m"},"attributes":{"231":{"source":"banana"}}}]}' > "$T/badsource.json"
validate_sensor_config "$T/badsource.json" 2>"$T/e16" && fail "bad source accepted"
grep -q ".source: must be raw or normalized" "$T/e16" || fail "wrong error: $(cat "$T/e16")"
echo "PASS: bad source rejected"

echo '{"version":1,"drives":[{"match":{"model":"m"},"attributes":{"ssd_life":{"source":"raw"}}}]}' > "$T/badid.json"
validate_sensor_config "$T/badid.json" 2>"$T/e17" && fail "non-numeric attr id accepted"
grep -q "attribute id must be numeric" "$T/e17" || fail "wrong error: $(cat "$T/e17")"
echo "PASS: non-numeric attribute id rejected"

echo '{"version":1,"drives":[{"match":{"model":"m"},"attributes":{"231":7}}]}' > "$T/badval.json"
validate_sensor_config "$T/badval.json" 2>"$T/e18" && fail "non-object attr accepted"
grep -q "must be an object" "$T/e18" || fail "wrong error: $(cat "$T/e18")"
echo "PASS: non-object attribute rejected"

echo '{"version":1,"drives":[{"match":{"model":"m"},"attributes":{"231":{"device_class":7}}}]}' > "$T/baddc.json"
validate_sensor_config "$T/baddc.json" 2>"$T/e19" && fail "non-string device_class accepted"
grep -q ".device_class: must be a string" "$T/e19" || fail "wrong error: $(cat "$T/e19")"
echo "PASS: non-string device_class rejected"

echo '{"version":1,"drives":[{"match":{"model":"m"},"attributes":{"231":{"unit":[],"name":true}}}]}' > "$T/badstrs.json"
validate_sensor_config "$T/badstrs.json" 2>"$T/e20" && fail "non-string unit/name accepted"
grep -q ".unit: must be a string" "$T/e20" || fail "unit error missing: $(cat "$T/e20")"
grep -q ".name: must be a string" "$T/e20" || fail "name error missing: $(cat "$T/e20")"
echo "PASS: non-string unit and name rejected"

echo '{"version":1,"drives":[{"match":{"model":"m"},"attributes":{"231":{"name":"x","transform":"hours_prefix"}}}]}' > "$T/okattr.json"
validate_sensor_config "$T/okattr.json" 2>"$T/e21" || fail "valid attribute config rejected: $(cat "$T/e21")"
echo "PASS: transform + omitted fields accepted"

# 10. load_sensor_config (step 4)
unset SENSOR_CONFIG_FILE   # feature disabled
load_sensor_config || fail "load with no config failed"
check "no config: JSON empty" "$SENSOR_CONFIG_JSON" ""

export SENSOR_CONFIG_FILE="${REPO}/config/sensors_config.example.json"
load_sensor_config || fail "example config load failed"
[[ -n "$SENSOR_CONFIG_JSON" ]] || fail "SENSOR_CONFIG_JSON empty after load"
if [[ "$SENSOR_CONFIG_JSON" == *$'\n'* ]]; then fail "JSON not compact"; fi
echo "PASS: example config loads, JSON compact"

cat > "$T/badc.json" <<'EOF'
{ "version": 2, "drives": [] }
EOF
export SENSOR_CONFIG_FILE="$T/badc.json"
if load_sensor_config 2>"$T/e22"; then fail "invalid config load accepted"; fi
check "invalid load: JSON stays empty" "$SENSOR_CONFIG_JSON" ""
echo "PASS: invalid config aborts load"

cat > "$T/dcw.json" <<'EOF'
{ "version": 1, "drives": [ { "match": { "model": "m" },
  "attributes": { "231": { "name": "x", "source": "raw", "device_class": "banana" } } } ] }
EOF
export SENSOR_CONFIG_FILE="$T/dcw.json"
load_sensor_config 2>"$T/e23" || fail "load with unknown device_class failed"
check "unknown device_class: JSON loaded" "${SENSOR_CONFIG_JSON:+set}" "set"
if grep -q "Warning" "$T/e23"; then fail "unexpected warning: $(cat "$T/e23")"; fi
echo "PASS: unknown device_class accepted silently"

export SENSOR_CONFIG_FILE="$T/nonexistent.json"
if load_sensor_config 2>"$T/e24"; then fail "missing file load accepted"; fi
grep -q "not found" "$T/e24" || fail "wrong error: $(cat "$T/e24")"
echo "PASS: missing config file aborts load"

unset SENSOR_CONFIG_FILE

# 11. match_drive_config: selection + attribute TSV output
run_match() { # serial model family -> stdout=attr TSV, stderr in $T/merr
  match_drive_config "$1" "$2" "$3" 2>"$T/merr"
}

# serial beats model
cat > "$T/sel.json" <<'EOF'
{ "version": 1, "drives": [
  { "comment": "model entry", "match": { "model": "M1" },
    "attributes": { "9": { "name": "model-attr" } } },
  { "comment": "serial entry", "match": { "serials": "S1" },
    "attributes": { "10": { "name": "serial-attr" } } } ] }
EOF
SENSOR_CONFIG_JSON="$(jq -c . "$T/sel.json")"
check "serial beats model" "$(run_match S1 M1 F1)" $'10\traw\t\t\t\tserial-attr\t'
check "serial beats model (unknown serial)" "$(run_match XX M1 F1)" $'9\traw\t\t\t\tmodel-attr\t'

# model beats family
cat > "$T/sel2.json" <<'EOF'
{ "version": 1, "drives": [
  { "comment": "family entry", "match": { "family": "F1" },
    "attributes": { "11": { "name": "family-attr" } } },
  { "comment": "model entry", "match": { "model": "M1" },
    "attributes": { "12": { "name": "model-attr2" } } } ] }
EOF
SENSOR_CONFIG_JSON="$(jq -c . "$T/sel2.json")"
check "model beats family" "$(run_match S1 M1 F1)" $'12\traw\t\t\t\tmodel-attr2\t'
check "family wins alone" "$(run_match S1 XX F1)" $'11\traw\t\t\t\tfamily-attr\t'

# list is OR
cat > "$T/sel3.json" <<'EOF'
{ "version": 1, "drives": [
  { "comment": "serial list", "match": { "serials": ["A1", "B2"] },
    "attributes": { "13": { "name": "list-attr" } } } ] }
EOF
SENSOR_CONFIG_JSON="$(jq -c . "$T/sel3.json")"
check "serial list OR match" "$(run_match B2 M F)" $'13\traw\t\t\t\tlist-attr\t'
check "serial list OR no match" "$(run_match C3 M F)" ""

# conjunction across keys
cat > "$T/sel4.json" <<'EOF'
{ "version": 1, "drives": [
  { "comment": "both", "match": { "serials": "S1", "model": "M1" },
    "attributes": { "14": { "name": "and-attr" } } } ] }
EOF
SENSOR_CONFIG_JSON="$(jq -c . "$T/sel4.json")"
check "keys are ANDed (both present)" "$(run_match S1 M1 F)" $'14\traw\t\t\t\tand-attr\t'
check "keys are ANDed (one missing)" "$(run_match S1 OTHER F)" ""

# full-field TSV: every column populated
cat > "$T/full.json" <<'EOF'
{ "version": 1, "drives": [
  { "comment": "intel", "match": { "model": "SSDSC2KW512G8" },
    "sector_size": 512,
    "attributes": { "232": { "name": "available_reserved_space",
      "source": "normalized", "device_class": "data_size", "unit": "%" } } } ] }
EOF
SENSOR_CONFIG_JSON="$(jq -c . "$T/full.json")"
check "full-field TSV" "$(run_match S SSDSC2KW512G8 F)" \
  $'232\tnormalized\t\tdata_size\t%\tavailable_reserved_space\t512'

# ambiguity: two serial entries, first wins, warning names both comments
cat > "$T/amb.json" <<'EOF'
{ "version": 1, "drives": [
  { "comment": "first", "match": { "serials": "S1" },
    "attributes": { "20": { "name": "first-attr" } } },
  { "comment": "second", "match": { "serials": ["S1", "S9"] },
    "attributes": { "21": { "name": "second-attr" } } } ] }
EOF
SENSOR_CONFIG_JSON="$(jq -c . "$T/amb.json")"
check "ambiguity: first wins" "$(run_match S1 M F)" $'20\traw\t\t\t\tfirst-attr\t'
grep -q "2 config entries match" "$T/merr" || fail "ambiguity warning missing: $(cat "$T/merr")"
{ grep -q "first" "$T/merr" && grep -q "second" "$T/merr"; } || fail "warning lacks comments"
echo "PASS: ambiguity warning names competitors"

# winning entry without attributes
cat > "$T/noattrs.json" <<'EOF'
{ "version": 1, "drives": [
  { "comment": "empty", "match": { "serials": "S1" }, "attributes": {} } ] }
EOF
SENSOR_CONFIG_JSON="$(jq -c . "$T/noattrs.json")"
check "winner without attributes: empty" "$(run_match S1 M F)" ""

# no match / no config
SENSOR_CONFIG_JSON="$(jq -c . "$T/sel.json")"
check "no matching entry: empty" "$(run_match ZZ ZZ ZZ)" ""
SENSOR_CONFIG_JSON=""
check "config disabled: empty" "$(run_match S1 M1 F1)" ""

# jq crash guard: malformed JSON must not be silently accepted as no-match
SENSOR_CONFIG_JSON='{"version":1,'
run_match S1 M1 F1 >"$T/mout" 2>"$T/merr" && fail "crash guard: rc 0 on bad JSON"
grep -q "matching crashed (jq rc=" "$T/merr" || fail "crash guard message missing: $(cat "$T/merr")"
echo "PASS: jq crash guard"

echo "ALL CONFIG LIB TESTS PASSED"
