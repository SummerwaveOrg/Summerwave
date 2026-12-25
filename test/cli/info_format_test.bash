#!/bin/bash

# info_format_test.bash
# Regression for the four output formats of `wave info`:
#   --json / --yaml / --toml are isomorphic and readable by real parsers;
#   --raw is the literal @common text from the index, not a reformatted result;
#   mutual exclusion and unknown flags must error, default output must be unaffected.
#
# Fully offline: a fake index runs on localhost and a temporary HOME is the fake install dir.

# Language: wave switches to Chinese based on locale / system preferred language, so
# English assertions drift with the developer's system language (everything goes red on
# a Chinese Mac). Pin it to English here; uilang_test.bash explicitly sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
WAVE_SRC="$REPO_DIR/lib/wave.py"

TEST_DIR="/tmp/sw_info_format"
RESULTS="$TEST_DIR/results/info_format.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

if [[ ! -f "$WAVE_SRC" ]]; then
    log "Error: wave.py not found at $WAVE_SRC"
    exit 1
fi

FAILED=0
PASSED=0

pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

ok() {
    if [[ "$2" == *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 -- output does not contain \"$3\""
        printf '%s\n' "$2" | sed 's/^/      /'
    fi
}

not_ok() {
    if [[ "$2" != *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 -- output should not contain \"$3\""
    fi
}

# Run a python snippet over a payload and return its stdout/stderr.
json_expr() {
    local payload="$1" expr="$2" result
    set +x
    result=$(printf '%s' "$payload" | python3 -c "$expr" 2>&1) || true
    set -x
    printf '%s' "$result"
}

# -------------------- sandbox --------------------

set +x
WORK=$(mktemp -d)
set -x
HTTP_PID=""
cleanup() {
    if [[ -n "$HTTP_PID" ]]; then
        kill "$HTTP_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

HOME_DIR="$WORK/home"
TEST_ROOT="$WORK/root"

# The install root is fixed at /opt/macwave; MACWAVE_TEST maps it into the test root.
export MACWAVE_TEST="$TEST_ROOT"
set +x
BASE="$(sandbox_prefix "$TEST_ROOT")"
set -x
mkdir -p "$HOME_DIR" "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='4.1.0'\n" > "$BASE/var/config.sh"

set +x
BOTTLE_TAG="$(host_bottle_tag)"
set -x

mkdir -p "$BASE/Shore/jq/1.7.1" "$BASE/bin"
: > "$BASE/Shore/jq/1.7.1/jq"
ln -s "../Shore/jq/1.7.1/jq" "$BASE/bin/jq"

# -------------------- fake index --------------------

MIRROR="$WORK/mirror"
INDEX="$MIRROR"
mkdir -p "$INDEX/jq" "$INDEX/bare"
printf 'jq\nbare\n' > "$INDEX/versions"
printf '_jq@1.8.2.%s\n_jq@1.7.1.%s\n_jq@common\n' "$BOTTLE_TAG" "$BOTTLE_TAG" > "$INDEX/jq/versions"
printf '_bare@1.0.%s\n' "$BOTTLE_TAG" > "$INDEX/bare/versions"

# Write the raw text in a shape the client understands, plus a field the client does not
# parse on purpose, to prove --raw is the literal text and not "the recognized fields
# reprinted".
cat > "$INDEX/jq/_jq@common" <<'EOF'
sha256: "a89ed5a26d1098102144326ca845b025246b46445b85e6ff83495a3c97198ffb"
file: "jq-macos-arm64"
url: "https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-macos-arm64"
aut: "jqlang"
des: "Command-line JSON processor"
hom: "https://jqlang.github.io/jq/"
lic: "MIT"
bin_name: "jq"
note: "only-visible-in-raw"
EOF

# Version record: url / file / sha256 / min_os / deps live in the version record, not
# @common. This record deliberately uses a different url from @common to pin "the version
# record wins".
cat > "$INDEX/jq/_jq@1.8.2.$BOTTLE_TAG" <<EOF
sha256: "deadbeef"
file: "jq@1.8.2.$BOTTLE_TAG.tar.bz2"
url: "https://example.invalid/jq-1.8.2"
min_os: "14.0"
deps: "oniguruma@6.9.9"
      "liblzma@5.8.3"
EOF

set +x
PORT=$(python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)
set -x
( cd "$MIRROR" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
HTTP_PID=$!

for _ in {1..40}; do
    if curl -sf -o /dev/null "http://127.0.0.1:$PORT/versions"; then break; fi
    sleep 0.1
done

# Append rather than overwrite: locally one may want to add a directory that has the
# parsers (e.g. to verify --yaml can be read back by PyYAML)
set +x
USER_SITE=$(python3 -c 'import site; print(site.getusersitepackages())')
set -x
if [[ -d "$USER_SITE" ]]; then
    export PYTHONPATH="${PYTHONPATH:+$PYTHONPATH:}$USER_SITE"
fi

wave() {
    env -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN \
        HOME="$HOME_DIR" \
        MACWAVE_TEST="$TEST_ROOT" \
        SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
        python3 "$BASE/lib/wave.py" "$@"
}

section "Default output is unchanged"

set +x
out=$(wave info jq) || true
set -x
ok "default is still the human-readable labeled line" "$out" "Name:               jq"
ok "default includes author"             "$out" "Author:"
ok "default includes installed version"  "$out" "Installed versions: 1.7.1"
not_ok "default has no JSON braces"      "$out" '{'

section "--json"

set +x
out=$(wave info jq --json) || true
set -x
ok "parses as JSON" "$(json_expr "$out" 'import json,sys; print("ok" if json.load(sys.stdin)["name"]=="jq" else "bad")')" "ok"
ok "includes latest"    "$out" '"latest": "1.8.2"'
ok "includes installed" "$out" '"installed"'
ok "includes license"   "$out" '"license": "MIT"'
ok "includes bin_name"  "$out" '"bin_name": "jq"'
ok "includes deps"      "$out" '"deps"'
ok "deps come from the version record" "$out" 'oniguruma@6.9.9'
ok "version record url wins" "$out" '"url": "https://example.invalid/jq-1.8.2"'

section "--toml"

set +x
out=$(wave info jq --toml) || true
set -x
ok "parses with tomllib" "$(json_expr "$out" '
import sys, tomllib
d = tomllib.loads(sys.stdin.read())
print("ok" if d["name"] == "jq" and d["latest"] == "1.8.2" else "bad")
')" "ok"
ok "arrays are TOML arrays" "$out" 'available = ["1.8.2", "1.7.1"]'

section "--yaml"

set +x
out=$(wave info jq --yaml) || true
set -x
ok "scalars are quoted"   "$out" 'name: "jq"'
ok "lists use - items"    "$out" '  - "1.8.2"'

# Only parse for real when PyYAML is installed (CI does not install it; skipping is not a failure)
if python3 -c 'import yaml' 2>/dev/null; then
    ok "parses with PyYAML" "$(json_expr "$out" '
import sys, yaml
d = yaml.safe_load(sys.stdin)
print("ok" if d["name"] == "jq" and d["latest"] == "1.8.2" else "bad")
')" "ok"
else
    log "SKIP: PyYAML is not installed, skipping YAML round-trip parse"
fi

section "--raw is the literal text"

set +x
out=$(wave info jq --raw) || true
set -x
ok "has sha256 line"              "$out" 'sha256: "a89ed5a2'
ok "has url line"                 "$out" 'url: "https://github.com/jqlang/jq'
ok "has field the client does not parse" "$out" 'note: "only-visible-in-raw"'
not_ok "is not the formatted label line" "$out" "Name:"
not_ok "is not JSON"             "$out" '{'

section "Argument validation"

set +x
out=$(wave info jq --json --yaml 2>&1) || true
set -x
ok "errors when two formats are combined" "$out" "mutually exclusive"
RC=0
wave info jq --json --yaml >/dev/null 2>&1 || RC=$?
if [[ $RC -eq 1 ]]; then pass "exit code 1 on mutual exclusion"; else fail "exit code should be 1 on mutual exclusion"; fi

set +x
out=$(wave info jq --bogus 2>&1) || true
set -x
ok "unknown flag errors"          "$out" "unknown option --bogus"
ok "and lists the available formats" "$out" "--json, --yaml, --toml or --raw"

set +x
out=$(wave info --json 2>&1) || true
set -x
ok "errors when package name is missing" "$out" "Missing package name"

section "When there is no @common record"

set +x
out=$(wave info bare --raw 2>&1) || true
set -x
ok "--raw says there is no record" "$out" "has no @common record"
RC=0
wave info bare --raw >/dev/null 2>&1 || RC=$?
if [[ $RC -eq 1 ]]; then pass "exit code 1 when the record is missing"; else fail "exit code should be 1 when the record is missing"; fi

set +x
out=$(wave info bare --json 2>&1) || true
set -x
ok "--json still gives a structure" "$out" '"name": "bare"'
ok "--json sets unknown fields to null" "$out" '"author": null'
ok "--json still lists available versions" "$out" '"1.0"'

section "Nonexistent package"

set +x
out=$(wave info nosuchpkg 2>&1) || true
set -x
ok "nonexistent package says it is not in the index" "$out" "nosuchpkg is not in the index"
not_ok "no longer just prints Installed versions: None" "$out" "Installed versions: None"
ok "hints how to search" "$out" "wave search"
RC=0
wave info nosuchpkg >/dev/null 2>&1 || RC=$?
if [[ $RC -eq 1 ]]; then pass "exit code 1 for a nonexistent package"; else fail "exit code should be 1 for a nonexistent package"; fi

set +x
out=$(wave info jqq 2>&1) || true
set -x
ok "a typo suggests the closest name" "$out" 'did you mean `jq`?'
ok "and gives a runnable command"     "$out" "try: wave info jq"

set +x
out=$(wave info nosuchpkg --json 2>&1) || true
set -x
ok "--json still gives a structure for a nonexistent package" "$out" '"name": "nosuchpkg"'

section "Help"

set +x
out=$(wave info --help) || true
set -x
ok "usage lists the four formats" "$out" "wave info <package> [--json|--yaml|--toml|--raw]"
ok "explains what --raw is" "$out" "as stored"

section "search --all / --json"

set +x
out=$(wave search jq) || true
set -x
ok "keyword matches"           "$out" "- jq"
not_ok "keyword does not match bare" "$out" "- bare"

set +x
out=$(wave search --all) || true
set -x
ok "--all needs no keyword"    "$out" "- jq"
ok "--all also lists bare"     "$out" "- bare"

set +x
out=$(wave search --all --json) || true
set -x
ok "JSON parses and all=true" "$(json_expr "$out" '
import json, sys
d = json.load(sys.stdin)
print("ok" if d["all"] is True and "jq" in d["packages"] and "bare" in d["packages"] else "bad")
')" "ok"

set +x
out=$(wave search jq --json) || true
set -x
ok "query field is echoed as is" "$out" '"query": "jq"'

set +x
out=$(wave search --json 2>&1) || true
set -x
ok "errors when keyword is missing" "$out" "Missing search query"

set +x
out=$(wave search --help) || true
set -x
ok "help mentions --all"       "$out" "--all"

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All info format tests passed"
