#!/usr/bin/env bash
# Validates nomad-pocket-id.nomad.hcl offline. No Nomad agent is needed.
#
#   - nomad fmt -check
#   - nomad and wander job validate (NOMAD_ADDR points at a closed port, so
#     validation stays local)
#   - nomad job run -output renders the parsed job as JSON for each variant;
#     content assertions grep that JSON and the raw HCL.
#
# All failures are reported; the script exits non-zero if there were any.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
JOB="$ROOT/nomad-pocket-id.nomad.hcl"
export NOMAD_ADDR="http://127.0.0.1:1"
export PATH="$HOME/go/bin:$PATH"

FAILS=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILS=$((FAILS + 1)); }

# check NAME COMMAND...  : passes when the command exits 0
check() {
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$name"; else fail "$name"; fi
}

# has NAME FILE PATTERN : fixed-string grep must match
has() {
  if grep -qF -- "$3" "$2"; then pass "$1"; else fail "$1 (missing: $3)"; fi
}

# lacks NAME FILE PATTERN : fixed-string grep must not match
lacks() {
  if grep -qF -- "$3" "$2"; then fail "$1 (found: $3)"; else pass "$1"; fi
}

# hasre NAME FILE REGEX : extended regex must match
hasre() {
  if LC_ALL=C grep -qE -- "$3" "$2"; then pass "$1"; else fail "$1 (no match: $3)"; fi
}

# lacksre NAME FILE REGEX : extended regex must not match
lacksre() {
  if LC_ALL=C grep -qE -- "$3" "$2"; then fail "$1 (found: $3)"; else pass "$1"; fi
}

if [ ! -f "$JOB" ]; then
  fail "job file exists ($JOB)"
  printf '\n%d failure(s)\n' "$FAILS"
  exit 1
fi
pass "job file exists"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# render NAME [-var ...] : writes parsed job JSON to $TMP/NAME.json
render() {
  local name="$1"; shift
  nomad job run -output "$@" "$JOB" >"$TMP/$name.json" 2>"$TMP/$name.err" \
    || { fail "render $name ($(head -c 300 "$TMP/$name.err"))"; : >"$TMP/$name.json"; }
}

# --- formatting and validation ---------------------------------------------
check "nomad fmt -check" nomad fmt -check "$JOB"

PG_VARS=(-var postgres_host=db.example.com)
TF_VARS=(-var traefik_host=id.example.com)
HOST_VARS=(-var volume_type=host -var volume_source=pocket-id-data)
CSI_VARS=(-var volume_type=csi -var volume_source=pocket-id-data)
ALL_VARS=("${PG_VARS[@]}" "${TF_VARS[@]}" "${HOST_VARS[@]}")

for bin in nomad wander; do
  check "$bin validate default"               "$bin" job validate "$JOB"
  check "$bin validate postgres"              "$bin" job validate "${PG_VARS[@]}" "$JOB"
  check "$bin validate traefik"               "$bin" job validate "${TF_VARS[@]}" "$JOB"
  check "$bin validate host volume"           "$bin" job validate "${HOST_VARS[@]}" "$JOB"
  check "$bin validate csi volume"            "$bin" job validate "${CSI_VARS[@]}" "$JOB"
  check "$bin validate postgres+traefik+host" "$bin" job validate "${ALL_VARS[@]}" "$JOB"
  check "$bin validate static port"           "$bin" job validate -var port=1411 "$JOB"
done

# Invalid input must be rejected by the variable validation blocks.
if nomad job validate -var volume_type=nfs "$JOB" >/dev/null 2>&1; then
  fail "rejects unknown volume_type"; else pass "rejects unknown volume_type"; fi
if nomad job validate -var app_url=https://id.example.com/auth "$JOB" >/dev/null 2>&1; then
  fail "rejects app_url with a path"; else pass "rejects app_url with a path"; fi

# --- raw HCL assertions ----------------------------------------------------
has    "HCL: ui block present"               "$JOB" 'ui {'
has    "HCL: encryption key from nomadVar"   "$JOB" 'ENCRYPTION_KEY={{ .encryption_key | toJSON }}'
has    "HCL: maxmind key guarded by printf"  "$JOB" '{{ with printf "%s" .maxmind_license_key }}MAXMIND_LICENSE_KEY={{ . | toJSON }}{{ end }}'
has    "HCL: postgres user url-encoded"      "$JOB" '(.postgres_user | urlquery | replaceAll "+" "%20")'
has    "HCL: postgres password url-encoded"  "$JOB" '(.postgres_password | urlquery | replaceAll "+" "%20")'
hasre  "HCL: required secrets fail when missing" "$JOB" 'error_on_missing_key[[:space:]]*=[[:space:]]*true'
lacksre "HCL: no bare with guards"           "$JOB" '\{\{ *with \.[a-z_]+'
lacksre "HCL: no bare secret references"     "$JOB" '\{\{ *\.[a-z_]+ *\}\}'
hasre  "HCL: auto_revert disabled"           "$JOB" 'auto_revert[[:space:]]*=[[:space:]]*false'
has    "HCL: bind_node constraint"           "$JOB" '$${node.unique.name}'
lacks  "HCL: no latest tag"                  "$JOB" ':latest'
lacksre "HCL: no floating major tag default" "$JOB" 'default[[:space:]]*=[[:space:]]*"v?[0-9]+"$'
lacksre "HCL: no hardcoded secret values"    "$JOB" '(ENCRYPTION_KEY|PASSWORD|LICENSE_KEY)[[:space:]]*=[[:space:]]*"[^"]+"'
lacksre "HCL: no non-ASCII characters"       "$JOB" '[^[:print:][:space:]]'

# --- rendered job: default (SQLite, no Traefik, bind mount) -----------------
render default
D="$TMP/default.json"
has    "default: image pinned"               "$D" 'ghcr.io/pocket-id/pocket-id:v3.2.0'
has    "default: bridge mode"                "$D" '"Mode": "bridge"'
has    "default: http port label"            "$D" '"Label": "http"'
has    "default: container port 1411"        "$D" '"To": 1411'
has    "default: app url"                    "$D" '"APP_URL": "http://localhost:1411"'
has    "default: trust proxy off"            "$D" '"TRUST_PROXY": "false"'
has    "default: bind mount of data dir"     "$D" '/opt/pocket-id/data:/app/data'
lacks  "default: no postgres connection"     "$D" 'postgres://'
lacks  "default: no traefik tags"            "$D" 'traefik.enable'
has    "default: healthz check"              "$D" '"Path": "/healthz"'
has    "default: encryption key templated"   "$D" 'ENCRYPTION_KEY='
lacks  "default: no node constraint"         "$D" 'node.unique.name'
has    "default: job name"                   "$D" '"Name": "pocket-id"'

# --- rendered job: static port ----------------------------------------------
render static -var port=1411
has    "static: host port 1411"              "$TMP/static.json" '"Value": 1411'
has    "static: container port 1411"         "$TMP/static.json" '"To": 1411'

# --- rendered job: postgres --------------------------------------------------
render postgres "${PG_VARS[@]}" -var postgres_sslmode=require
P="$TMP/postgres.json"
has    "postgres: connection string host"    "$P" '@db.example.com:5432/pocket_id?sslmode=require'
has    "postgres: connection string scheme"  "$P" 'postgres://%s:%s@'

# --- rendered job: traefik -------------------------------------------------
render traefik "${TF_VARS[@]}"
T="$TMP/traefik.json"
has    "traefik: enable tag"                 "$T" 'traefik.enable=true'
has    "traefik: host rule"                  "$T" 'Host(`id.example.com`)'
has    "traefik: entrypoint"                 "$T" 'traefik.http.routers.pocket-id.entrypoints=https'
has    "traefik: tls"                        "$T" 'traefik.http.routers.pocket-id.tls=true'
has    "traefik: https app url"              "$T" '"APP_URL": "https://id.example.com"'
has    "traefik: trust proxy on"             "$T" '"TRUST_PROXY": "true"'

render trustcidr "${TF_VARS[@]}" -var trust_proxy=10.0.0.0/8
has    "trust_proxy: explicit value wins"    "$TMP/trustcidr.json" '"TRUST_PROXY": "10.0.0.0/8"'

# --- rendered job: extra_env ------------------------------------------------
render extra -var 'extra_env={"LOG_JSON":"true"}'
has    "extra_env: merged into env"          "$TMP/extra.json" '"LOG_JSON": "true"'

# --- rendered job: bind_node ------------------------------------------------
render pinned -var bind_node=client-1
has    "bind_node: constraint value"         "$TMP/pinned.json" '"RTarget": "client-1"'
render pinnedhost -var bind_node=client-1 "${HOST_VARS[@]}"
lacks  "bind_node: ignored for host volumes" "$TMP/pinnedhost.json" 'node.unique.name'

# --- rendered job: host and csi volumes ------------------------------------
render host "${HOST_VARS[@]}"
H="$TMP/host.json"
has    "host: group volume"                  "$H" '"Type": "host"'
has    "host: volume source"                 "$H" '"Source": "pocket-id-data"'
has    "host: volume_mount destination"      "$H" '"Destination": "/app/data"'
lacks  "host: no docker bind"                "$H" ':/app/data"'

render csi "${CSI_VARS[@]}"
C="$TMP/csi.json"
has    "csi: group volume"                   "$C" '"Type": "csi"'
has    "csi: access mode"                    "$C" '"AccessMode": "single-node-writer"'
has    "csi: volume_mount destination"       "$C" '"Destination": "/app/data"'

# --- repo-wide hygiene -----------------------------------------------------
FILES=$(cd "$ROOT" && find . -type f -not -path './.git/*' -not -path './prds/*' -not -path './.claude/*' -not -name LICENSE -not -path './tests/validate.sh')
hyg() { (cd "$ROOT" && printf '%s\n' "$FILES" | xargs grep -lE "$1" 2>/dev/null); }
if [ -n "$(hyg 'unpkg\.com|cdnjs|jsdelivr')" ]; then fail "no CDN links in repo"; else pass "no CDN links in repo"; fi
if [ -n "$(cd "$ROOT" && printf '%s\n' "$FILES" | LC_ALL=C xargs grep -lE '[^[:print:][:space:]]' 2>/dev/null)" ]; then
  fail "no non-ASCII (emoji) in repo files"; else pass "no non-ASCII (emoji) in repo files"; fi
if [ -n "$(hyg ':latest')" ]; then fail "no :latest tags in repo"; else pass "no :latest tags in repo"; fi
has    "README: documents nomad var put"     "$ROOT/README.md" 'nomad var put'
has    "README: documents uid 65532"         "$ROOT/README.md" '65532'

printf '\n'
if [ "$FAILS" -gt 0 ]; then
  printf '%d failure(s)\n' "$FAILS"
  exit 1
fi
printf 'all checks passed\n'
