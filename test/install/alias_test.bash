#!/bin/bash

# alias_test.bash
# End-to-end regression for package aliases (`aliases` field / `ALIASES.toml` /
# `catalog.json`'s `meta.aliases`).
#
# Pins down:
#   - without a catalog snapshot, resolution goes through ALIASES.toml at the
#     index root; with a snapshot, through meta.aliases;
#   - `wave install <alias>` installs under the canonical package name
#     (Shore/<name>/), links use the canonical name too, and no
#     `Shore/<alias>` or `bin/<alias>` is created;
#   - several aliases per package, case-insensitive aliases, real names win
#     over aliases;
#   - `list` shows the installed name plus aliases (human output / --json),
#     `--raw` keeps only the real installed names;
#   - `info` / `search` / `latest` / `upgrade` / `reinstall` / `uninstall` /
#     `link` / `unlink` / `linkquery` all accept aliases;
#   - a broken ALIASES.toml is treated as "no aliases", it never crashes.
#
# Fully offline: local 127.0.0.1 fake index + fake payloads, install tree under
# a MACWAVE_TEST temporary root. Results go to $RESULTS, blocks separated by
# ===CONTENT===.

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -eEuo pipefail
set -x

TEST_DIR="/tmp/sw_alias_test"
RESULTS="$TEST_DIR/results/alias_test.log"

rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}

case "$(uname -m)" in
    arm64|aarch64) ARCH=arm64 ;;
    *) ARCH=amd64 ;;
esac

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

# shellcheck source=../scripts/components.sh
source "$REPO_DIR/scripts/components.sh"

BOTTLE_TAG="$(host_bottle_tag)"

WORK=$(mktemp -d)
PORT=$((20000 + RANDOM % 1000))
SERVER_PID=""
cleanup() {
    [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

MIRROR="$WORK/mirror"
ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"

mkdir -p "$MIRROR/infosource" "$MIRROR/bottle" "$BASE/var"
copy_components "$BASE/" >/dev/null
printf "MACWAVE_VERSION='4.5.0'\n" > "$BASE/var/config.sh"

# make_pkg <name> <version> [alias...]
make_pkg() {
    local name="$1" version="$2" dir
    shift 2
    local aliases=("$@")
    dir="$WORK/src-$name-$version"
    mkdir -p "$dir" "$MIRROR/bottle/$name" "$MIRROR/infosource/$name"
    printf '#!/bin/sh\necho "%s %s"\n' "$name" "$version" > "$dir/$name"
    chmod 755 "$dir/$name"
    tar cjf "$MIRROR/bottle/$name/$name@$version.$BOTTLE_TAG.tar.bz2" -C "$dir" "$name"

    local sha
    sha=$("$PYTHON" -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' \
        "$MIRROR/bottle/$name/$name@$version.$BOTTLE_TAG.tar.bz2")
    cat > "$MIRROR/infosource/$name/_$name@common" <<EOF
bin_name: "$name"
des: "alias probe $name"
hom: "https://example.invalid/$name"
lic: "MIT"
aut: "probe"
EOF
    if [ "${#aliases[@]}" -gt 0 ]; then
        local first=1
        for alias in "${aliases[@]}"; do
            if [ "$first" -eq 1 ]; then
                printf 'aliases: "%s"\n' "$alias" >> "$MIRROR/infosource/$name/_$name@common"
                first=0
            else
                printf '         "%s"\n' "$alias" >> "$MIRROR/infosource/$name/_$name@common"
            fi
        done
    fi
    cat > "$MIRROR/infosource/$name/_$name@$version.$BOTTLE_TAG" <<EOF
sha256: "$sha"
file: "${name}@$version.$BOTTLE_TAG.tar.bz2"
url: "http://127.0.0.1:$PORT/bottle/$name/$name%40$version.$BOTTLE_TAG.tar.bz2"
min_os: "12.0"
EOF
}

section "Build a local index (aliases + multiple versions + a name collision)"
make_pkg rg 1.0 ripgrep rgi
make_pkg aria2c 1.0 aria2
make_pkg aria2c 2.0 aria2
make_pkg jq 1.0
# this package's alias deliberately collides with the real name jq: resolution
# must prefer the real name
make_pkg other 1.0 jq

"$PYTHON" "$REPO_DIR/scripts/build_versions_index.py" \
    --infosource "$MIRROR/infosource" --mirror "$MIRROR" >/dev/null 2>&1

if [ -f "$MIRROR/infosource/ALIASES.toml" ] \
   && grep -q '^ripgrep = "rg"$' "$MIRROR/infosource/ALIASES.toml" \
   && grep -q '^aria2 = "aria2c"$' "$MIRROR/infosource/ALIASES.toml"; then
    pass "generator writes aliases into ALIASES.toml"
else
    fail "ALIASES.toml was not generated correctly: $(cat "$MIRROR/infosource/ALIASES.toml" 2>&1)"
fi
if grep -q '^jq = "other"$' "$MIRROR/infosource/ALIASES.toml"; then
    fail "generator must not write an alias that collides with a real name (jq = other)"
else
    pass "generator skips aliases that collide with real names"
fi

(cd "$MIRROR" && exec "$PYTHON" -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) &
SERVER_PID=$!
sleep 1
if curl -s -o /dev/null -w '%{http_code}' \
        "http://127.0.0.1:$PORT/infosource/ALIASES.toml" | grep -q 200; then
    pass "local mirror is up (port ${PORT})"
else
    fail "local mirror did not start; later cases would be false failures"
    exit 1
fi

export MACWAVE_TEST="$ROOT"
export SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT/infosource"
export SUMMERWAVE_BOTTLE_DOMAIN="http://127.0.0.1:$PORT/bottle"

run_wave() { "$PYTHON" "$REPO_DIR/lib/wave.py" "$@" </dev/null; }

section "No catalog snapshot: install through ALIASES.toml"
RC=0
OUT=$(run_wave install aria2 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "wave install aria2 resolves to aria2c and installs"
else
    fail "installing via alias failed (rc=${RC}): $(printf '%s' "$OUT" | tail -4)"
fi
if [ -d "$BASE/Shore/aria2c/2.0" ] && [ -L "$BASE/bin/aria2c" ]; then
    pass "installed under the canonical dir Shore/aria2c/2.0 (highest), link is bin/aria2c"
else
    fail "canonical dir or link is wrong: $(ls "$BASE/Shore" 2>&1)"
fi
if [ -e "$BASE/Shore/aria2" ] || [ -e "$BASE/bin/aria2" ]; then
    fail "an alias must not produce a second directory or command"
else
    pass "no Shore/aria2 and no bin/aria2 (an alias is not a command)"
fi

RC=0
OUT=$(run_wave install "ripgrep@1.0" 2>&1) || RC=$?
if [ "$RC" -eq 0 ] && [ -d "$BASE/Shore/rg/1.0" ]; then
    pass "alias with @version works (ripgrep@1.0 -> rg@1.0)"
else
    fail "alias with a version failed (rc=${RC}): $(printf '%s' "$OUT" | tail -4)"
fi
if [ -e "$BASE/bin/ripgrep" ] || [ -e "$BASE/bin/rgi" ]; then
    fail "aliases must not create command links under bin/"
else
    pass "none of the aliases creates a link under bin/"
fi

section "list: shows aliases, --raw keeps only real installed names"
RC=0
LIST_OUT=$(run_wave list 2>&1) || RC=$?
case "$LIST_OUT" in
    *"aria2c@2.0 (alias: aria2)"*) pass "list shows a single alias (alias: aria2)" ;;
    *) fail "list is missing the single-alias annotation: $LIST_OUT" ;;
esac
case "$LIST_OUT" in
    *"rg@1.0 (aliases: rgi, ripgrep)"*) pass "list shows multiple aliases (sorted)" ;;
    *) fail "list is missing the multi-alias annotation: $LIST_OUT" ;;
esac

RC=0
RAW_OUT=$(run_wave list --raw 2>&1) || RC=$?
if printf '%s\n' "$RAW_OUT" | grep -q '^aria2c@2\.0$' \
   && printf '%s\n' "$RAW_OUT" | grep -q '^rg@1\.0$' \
   && ! printf '%s' "$RAW_OUT" | grep -q 'alias\|aria2@'; then
    pass "list --raw carries only real installed names, no aliases"
else
    fail "list --raw is wrong: $RAW_OUT"
fi

# the JSON document must be parsed as a whole; keep set -x trace out of it
set +x
JSON_DOC=$(run_wave list --json 2>&1) || RC=$?
set -x
JSON_OK=$(OUT_JSON="$JSON_DOC" "$PYTHON" - <<'PY'
import json, os
doc = json.loads(os.environ["OUT_JSON"])
by = {p["name"]: p for p in doc["packages"]}
assert by["aria2c"]["aliases"] == ["aria2"], by["aria2c"]
assert by["rg"]["aliases"] == ["rgi", "ripgrep"], by["rg"]
print("ok")
PY
) || JSON_OK=""
if [ "$JSON_OK" = "ok" ]; then
    pass "list --json carries an aliases array per package"
else
    fail "list --json aliases are wrong: $JSON_DOC"
fi

section "Real names win; aliases are case-insensitive"
RC=0
OUT=$(run_wave install jq 2>&1) || RC=$?
if [ "$RC" -eq 0 ] && [ -d "$BASE/Shore/jq/1.0" ] && [ ! -d "$BASE/Shore/other" ]; then
    pass "real package name jq wins over other's alias jq"
else
    fail "name-collision resolution is wrong (rc=${RC}): $(printf '%s' "$OUT" | tail -4)"
fi

# hand-write an alias that collides with a real name (stale/hand-edited
# ALIASES): resolution must still prefer the real name
cp "$MIRROR/infosource/ALIASES.toml" "$WORK/ALIASES.taken"
printf 'jq = "other"\n' >> "$MIRROR/infosource/ALIASES.toml"
rm -f "$BASE/var/cache/index/aliases"
RC=0
OUT=$(run_wave info jq --json 2>&1) || RC=$?
case "$OUT" in
    *'"name": "jq"'*) pass "real name still wins under a hand-written colliding alias" ;;
    *) fail "hand-written colliding alias misrouted the real name: $OUT" ;;
esac
cp "$WORK/ALIASES.taken" "$MIRROR/infosource/ALIASES.toml"
rm -f "$BASE/var/cache/index/aliases"

RC=0
OUT=$(run_wave info RIPGREP --json 2>&1) || RC=$?
case "$OUT" in
    *'"name": "rg"'*) pass "aliases are case-insensitive (RIPGREP -> rg)" ;;
    *) fail "uppercase alias was not resolved: $OUT" ;;
esac

section "A broken ALIASES.toml does not crash"
cp "$MIRROR/infosource/ALIASES.toml" "$WORK/ALIASES.bak"
printf 'this is [[[ not toml\n' > "$MIRROR/infosource/ALIASES.toml"
rm -f "$BASE/var/cache/index/aliases"
RC=0
OUT=$(run_wave install ripgrep 2>&1) || RC=$?
if [ "$RC" -ne 0 ] && printf '%s' "$OUT" | grep -q 'no package named'; then
    pass "a broken TOML counts as no aliases: reports no package named instead of crashing"
else
    fail "broken TOML was handled wrongly (rc=${RC}): $(printf '%s' "$OUT" | tail -4)"
fi
if printf '%s' "$OUT" | grep -q 'TOMLDecodeError\|Traceback'; then
    fail "broken TOML leaked a parse exception: $OUT"
else
    pass "broken TOML raises no traceback"
fi
cp "$WORK/ALIASES.bak" "$MIRROR/infosource/ALIASES.toml"
rm -f "$BASE/var/cache/index/aliases"

section "With a catalog snapshot: aliases come from meta.aliases"
"$PYTHON" "$REPO_DIR/scripts/build_catalog.py" \
    --infosource "$MIRROR/infosource" --mirror "$MIRROR" \
    --out "$MIRROR/infosource/catalog.json" >/dev/null 2>&1
if [ -f "$MIRROR/infosource/catalog.json" ]; then
    pass "catalog.json snapshot generated"
else
    fail "catalog.json was not generated"
fi

RC=0
OUT=$(run_wave info ripgrep --json 2>&1) || RC=$?
case "$OUT" in
    *'"name": "rg"'*) pass "info --json resolves the alias from the snapshot to rg" ;;
    *) fail "info --json alias is wrong: $OUT" ;;
esac
case "$OUT" in
    *'"aliases"'*'"ripgrep"'*) pass "info --json emits the aliases field" ;;
    *) fail "info --json is missing aliases: $OUT" ;;
esac

RC=0
OUT=$(run_wave info aria2 2>&1) || RC=$?
case "$OUT" in
    *"Name:               aria2c"*) pass "info human output shows the canonical Name" ;;
    *) fail "info human output is wrong: $(printf '%s' "$OUT" | head -3)" ;;
esac
case "$OUT" in
    *"Aliases:            aria2"*) pass "info human output lists the aliases" ;;
    *) fail "info human output is missing Aliases: $(printf '%s' "$OUT" | head -6)" ;;
esac

RC=0
OUT=$(run_wave search ripgrep 2>&1) || RC=$?
case "$OUT" in
    *"rg (alias: ripgrep)"*) pass "search matches by alias and annotates it" ;;
    *) fail "search alias output is wrong: $OUT" ;;
esac

RC=0
OUT=$(run_wave latest ripgrep 2>&1) || RC=$?
case "$OUT" in
    *rg*) pass "latest accepts the alias" ;;
    *) fail "latest alias output is wrong: $OUT" ;;
esac

section "Aliases work with upgrade / reinstall / link / uninstall"
run_wave uninstall aria2@2.0 >/dev/null 2>&1
RC=0
OUT=$(run_wave upgrade aria2 2>&1) || RC=$?
if [ "$RC" -eq 0 ] && [ -d "$BASE/Shore/aria2c/2.0" ]; then
    pass "upgrade accepts the alias (aria2 -> aria2c, up to 2.0)"
else
    fail "upgrade via alias failed (rc=${RC}): $(printf '%s' "$OUT" | tail -4)"
fi

RC=0
OUT=$(run_wave reinstall aria2 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "reinstall accepts the alias"
else
    fail "reinstall via alias failed (rc=${RC}): $(printf '%s' "$OUT" | tail -4)"
fi

run_wave unlink ripgrep >/dev/null 2>&1
RC=0
OUT=$(run_wave link ripgrep 2>&1) || RC=$?
if [ "$RC" -eq 0 ] && [ -L "$BASE/bin/rg" ]; then
    pass "link accepts the alias"
else
    fail "link via alias failed (rc=${RC}): $(printf '%s' "$OUT" | tail -4)"
fi
RC=0
OUT=$(run_wave linkquery ripgrep 2>&1) || RC=$?
case "$OUT" in
    *"rg => 1.0"*) pass "linkquery accepts the alias" ;;
    *) fail "linkquery alias output is wrong: $OUT" ;;
esac

RC=0
OUT=$(run_wave uninstall aria2 -a 2>&1) || RC=$?
if [ "$RC" -eq 0 ] && [ ! -d "$BASE/Shore/aria2c/2.0" ] && [ ! -d "$BASE/Shore/aria2c/1.0" ]; then
    pass "uninstall accepts the alias (-a removes every version)"
else
    fail "uninstall via alias failed (rc=${RC}): $(printf '%s' "$OUT" | tail -4)"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [ "$FAILED" -eq 0 ]; then
    log "All alias checks passed"
    exit 0
else
    log "alias checks failed"
    exit 1
fi
