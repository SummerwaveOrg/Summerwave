#!/bin/bash

# latest_test.bash
# Regression for `wave latest`: the three comparison results, not installed, typo in a
# package name, missing list, the --all summary, the note when a link points at an older
# version, and argument validation.
#
# Fully offline: a fake index runs on localhost and a temporary HOME is the fake install
# dir. Never touches a real install, never makes outbound requests, never downloads assets.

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

TEST_DIR="/tmp/sw_latest"
RESULTS="$TEST_DIR/results/latest.log"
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

ARROW_RIGHT=$'\342\206\222'
ARROW_LEFT=$'\342\206\220'

# ok <description> <output> <fragment that should be present>
ok() {
    if [[ "$2" == *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 -- output does not contain \"$3\""
        printf '%s\n' "$2" | sed 's/^/      /'
    fi
}

# not_ok <description> <output> <fragment that should not appear>
not_ok() {
    if [[ "$2" != *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 -- output should not contain \"$3\""
    fi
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
ARCH=$(python3 -c 'import platform; m=platform.machine().lower(); print("arm64" if m in ("arm64","aarch64") else "amd64")')
set -x

# Install three packages: jq old (has a newer version), bat current, tree locally newer
for spec in "jq@1.7.1" "bat@0.26.1" "tree@2.2.1"; do
    mkdir -p "$BASE/Shore/${spec%@*}/${spec##*@}"
    : > "$BASE/Shore/${spec%@*}/${spec##*@}/${spec%@*}"
done
mkdir -p "$BASE/bin"
ln -s "../Shore/jq/1.7.1/jq"     "$BASE/bin/jq"
ln -s "../Shore/bat/0.26.1/bat"  "$BASE/bin/bat"
ln -s "../Shore/tree/2.2.1/tree" "$BASE/bin/tree"

# -------------------- fake index --------------------
#
# wget deliberately has a name but no version list -- used to tell "name not in the index"
# from "name exists but no list published", two very different failures.

MIRROR="$WORK/mirror"
INDEX="$MIRROR"
mkdir -p "$INDEX"/{jq,bat,tree}
printf 'bat\njq\ntree\nwget\n' > "$INDEX/versions"
# Record names carry the platform tag (`<version>.<os>-<arch>`), the real shape of
# `versions` on the mirror. This used to be written as bare versions like `jq@1.8.2`, so
# `lib/latest.py` could miss the platform filter and still pass -- while on a real machine
# that becomes a fake update like `26.06 -> 26.06.linux-amd64`.
set +x
TAG="$(PYTHONPATH="$REPO_DIR/lib:$REPO_DIR/config:$REPO_DIR/pkg:$REPO_DIR/net:$REPO_DIR/surfboard" \
       python3 -c 'import platforminfo; print(platforminfo.bottle_tag())' 2>/dev/null)"
set -x
if [[ -z "$TAG" ]]; then log "Error: cannot determine the bottle tag"; exit 1; fi
# A tag that belongs to the other OS: this machine must filter it out, or a 99.0
# built for another platform shows up as a fake update.
case "$TAG" in
    macos-*) OTHER_TAG="linux-amd64" ;;
    *)       OTHER_TAG="macos-arm64" ;;
esac
printf 'jq@1.8.2.%s\njq@1.7.1.%s\njq@99.0.%s\njq@common\n' "$TAG" "$TAG" "$OTHER_TAG" > "$INDEX/jq/versions"
printf 'bat@0.26.1.%s\nbat@common\n'  "$TAG" > "$INDEX/bat/versions"
printf 'tree@2.1.0.%s\ntree@common\n' "$TAG" > "$INDEX/tree/versions"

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

set +x
USER_SITE=$(python3 -c 'import site; print(site.getusersitepackages())')
set -x
if [[ -d "$USER_SITE" ]]; then export PYTHONPATH="$USER_SITE"; fi

wave() {
    env -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN \
        HOME="$HOME_DIR" \
        MACWAVE_TEST="$TEST_ROOT" \
        SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
        python3 "$BASE/lib/wave.py" "$@"
}

# Diagnostics: CI once saw "index readable, but no installed package recognized", which
# could not be reproduced locally. Print the key paths so a failure shows where it diverged.
section "Environment diagnostics"
log "HOME       = $HOME_DIR"
log "BASE       = $BASE"
log "ARCH       = $ARCH"
log "index port = $PORT"
set +x
PREFIX_OUT=$(HOME="$HOME_DIR" SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
  python3 -c "
import os, sys
sys.path[:0] = ['$BASE/' + name for name in os.environ['MACWAVE_COMPONENT_NAMES'].split()]
from configpaths import load_prefix
print(load_prefix())
" 2>&1 | tail -1) || true
BIN_OUT=$(ls "$BASE/bin" 2>/dev/null | tr '\n' ' ') || true
set -x
log "PREFIX resolved = $PREFIX_OUT"
log "bin/ contents   = $BIN_OUT"

section "The three comparison results"

set +x
out=$(wave latest jq) || true
set -x
if printf '%s' "$out" | grep -q "99.0"; then
    fail "a version for another platform was treated as newer (fake update)"
else
    pass "another platform's version is not newer (only this machine's tag counts)"
fi

ok "newer available: shows current version"  "$out" "1.7.1"
ok "newer available: shows remote latest"    "$out" "1.8.2"
ok "newer available: status visible at a glance" "$out" "update available"
ok "newer available: arrow points at the new version"  "$out" "$ARROW_RIGHT 1.8.2"

set +x
out=$(wave latest bat) || true
set -x
ok "up to date: both versions shown"   "$out" "0.26.1"
ok "up to date: status is up to date"  "$out" "up to date"

set +x
out=$(wave latest tree) || true
set -x
ok "local newer: status is local is newer" "$out" "local is newer"
ok "local newer: arrow points at the index copy"  "$out" "$ARROW_LEFT 2.1.0"

section "Not installed"

set +x
out=$(wave latest wget 2>&1) || true
set -x
ok "name in the index but no list: points at the mirror list" "$out" "no version list"

section "What it says when not found"

set +x
out=$(wave latest treee 2>&1) || true
set -x
ok "typo suggests a name"        "$out" 'did you mean `tree`?'
not_ok "does not suggest itself" "$out" 'did you mean `treee`'

if [[ -n "$out" ]]; then
    RC=0
    wave latest treee >/dev/null 2>&1 || RC=$?
    if [[ $RC -eq 1 ]]; then pass "exit code 1 when not found"; else fail "exit code should be 1 when not found"; fi
fi

set +x
out=$(wave latest wget 2>&1) || true
set -x
not_ok "missing list is not a spelling problem, no guessing" "$out" "did you mean"

section "--all"

set +x
out=$(wave latest --all) || true
set -x
ok "--all lists every installed package"   "$out" "bat"
ok "--all also includes jq"        "$out" "jq"
ok "--all summary counts updates" "$out" "1 of 3 package(s) have an update"
ok "--all points at the next command"   "$out" "wave upgrade <name>"

set +x
out=$(wave latest -a) || true
set -x
ok "-a is the short form of --all" "$out" "1 of 3 package(s) have an update"

# This case needs a root with nothing installed and must be separate from the main
# sandbox: MACWAVE_TEST is exported globally, so reusing the main test root would read
# the main sandbox tree and recognize all three package records as installed.
set +x
EMPTY_BASE="$(sandbox_prefix "$WORK/empty/root")"
set -x
mkdir -p "$WORK/empty/home" "$EMPTY_BASE/var"
copy_components "$EMPTY_BASE/"
printf "MACWAVE_VERSION='4.1.0'\n" > "$EMPTY_BASE/var/config.sh"
set +x
out=$(env HOME="$WORK/empty/home" MACWAVE_TEST="$WORK/empty/root" \
      SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
      PYTHONPATH="$USER_SITE" python3 "$EMPTY_BASE/lib/wave.py" latest --all 2>&1) || true
set -x
ok "--all says it clearly when nothing is installed" "$out" "No packages installed yet"

section "Note when a link points at an old version"

mkdir -p "$BASE/Shore/jq/1.8.2" && : > "$BASE/Shore/jq/1.8.2/jq"
set +x
out=$(env HOME="$HOME_DIR" SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
      PYTHONPATH="$USER_SITE" python3 "$BASE/lib/wave.py" latest jq 2>&1) || true
set -x
ok "newest installed: status is up to date" "$out" "up to date"
ok "but notes the old version actually running"     "$out" "(linked: 1.7.1)"
rm -rf "$BASE/Shore/jq/1.8.2"

section "Argument validation"

set +x
out=$(wave latest 2>&1) || true
set -x
ok "missing package name"                "$out" "Missing package name"
ok "shows both usages when package name is missing"  "$out" "wave latest --all"

set +x
out=$(wave latest jq@1.7.1 2>&1) || true
set -x
ok "rejects a version suffix and shows the fix" "$out" "wave latest jq"

set +x
out=$(wave latest -z jq 2>&1) || true
set -x
ok "unknown flag names which command" "$out" "illegal option -z for \`wave latest\`"

set +x
out=$(wave latest -a --max-time=bogus) || true
set -x
ok "errors on an invalid --max-time value" "$out" "cannot parse --max-time"

section "The command is visible in help"

set +x
out=$(wave --help) || true
set -x
ok "latest is in the command list"  "$out" "latest"
ok "description states its purpose"  "$out" "newer version available"

set +x
out=$(wave latest --help) || true
set -x
ok "latest --help has usage" "$out" "wave latest <package> | wave latest --all"
ok "latest --help lists -a" "$out" "-a, --all"

section "--json"

# Fixture: jq has 1.7.1 installed, index has 1.8.2 (update available); bat is 0.26.1 on
# both sides; tree has 2.2.1 installed, index has 2.1.0 (local is newer).
set +x
doc=$(wave latest --all --json) || true
set -x
if python3 -c "
import json,sys
rows = json.loads(sys.argv[1])
by = {r['name']: r for r in rows}
assert set(by) == {'jq', 'bat', 'tree'}, by
assert by['jq']['status'] == 'update-available', by['jq']
assert by['jq']['installed'] == '1.7.1' and by['jq']['latest'] == '1.8.2', by['jq']
assert by['bat']['status'] == 'up-to-date', by['bat']
assert by['tree']['status'] == 'local-is-newer', by['tree']
print('OK')
" "$doc" >/dev/null 2>&1; then
    pass "--all --json has correct statuses and fields on all three rows"
else
    fail "--all --json structure is wrong: $doc"
fi

section "outdated"

set +x
out=$(wave outdated) || true
set -x
ok "lists only the one with a newer version" "$out" "jq"
if printf '%s' "$out" | grep -q "up to date"; then
    fail "outdated also listed up-to-date rows"
else
    pass "outdated filtered out up-to-date rows"
fi

set +x
doc=$(wave outdated --json) || true
set -x
if python3 -c "
import json,sys
rows = json.loads(sys.argv[1])
assert [r['name'] for r in rows] == ['jq'], rows
assert rows[0]['status'] == 'update-available', rows[0]
print('OK')
" "$doc" >/dev/null 2>&1; then
    pass "outdated --json has only one update-available"
else
    fail "outdated --json is wrong: $doc"
fi

# When everything is current, give an explicit empty array instead of silence -- the GUI
# relies on it to tell "nothing to do" from "did not run"
printf 'jq@1.7.1.%s\n' "$TAG" > "$INDEX/jq/versions"
set +x
doc=$(wave outdated --json) || true
set -x
if [[ "$(printf '%s' "$doc" | tr -d '[:space:]')" == "[]" ]]; then
    pass "outputs an empty array when nothing is updatable"
else
    fail "output is not [] when nothing is updatable: $doc"
fi
set +x
out=$(wave outdated) || true
set -x
ok "text mode also says everything is up to date" "$out" "Everything is up to date"

set +x
out=$(wave outdated --help) || true
set -x
ok "outdated --help has usage"      "$out" "wave outdated [--json] [--all]"
ok "outdated --help explains status values" "$out" "update-available"

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All latest tests passed"
