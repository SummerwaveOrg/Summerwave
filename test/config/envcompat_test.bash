#!/bin/bash

# envcompat_test.bash
# Old and new environment variable names are aliases of each other
# (config/envcompat.py plus the shell copy in lib/install.sh).
#
# Why this file exists: user machines carry the old names
# (MACWAVE_API_DOMAIN, LINUXWAVE_BOTTLE_DOMAIN) while the code reads the new
# names (SUMMERWAVE_*). Renaming fails silently: an unread variable quietly
# falls back to the official source, package installs stall on GitHub and it
# looks like a network problem. So the alias rules are pinned:
#
#   1. only an old name  -> the new name is filled in (all three prefixes);
#   2. only a new name   -> both old names are filled in (sub-scripts still
#                           reading the old names keep working);
#   3. both set          -> the new name wins, the old name follows it (both
#                           names always hold the same value in one process);
#   4. idempotent        -> a second run changes nothing;
#   5. unrelated vars    -> none of them is touched;
#   6. shell version and Python version agree (install.sh / uninstall.sh do not
#      have Python available).

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8
export MACWAVE_ALLOW_UNSIGNED=1

TEST_DIR="/tmp/sw_envcompat_test"
RESULTS="$TEST_DIR/results/envcompat_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"

# Python side: pass the environment as a dict, never touch the real process env
py_apply() {
    "$PYTHON" - "$REPO_DIR" "$1" <<'PY'
import json, sys
from pathlib import Path

repo, payload = Path(sys.argv[1]), sys.argv[2]
sys.path.insert(0, str(repo / "config"))
import envcompat

env = dict(json.loads(payload).get("env") or {})
filled = envcompat.apply(env)
again = envcompat.apply(env)
print(json.dumps({"env": env, "filled": sorted(filled), "second": sorted(again)}))
PY
}

section "Only old names: the new names are filled in"

out=$(py_apply '{"env": {"MACWAVE_API_DOMAIN": "https://old.example", "PATH": "/bin"}}' ) || true
case "$out" in
    *'"SUMMERWAVE_API_DOMAIN": "https://old.example"'*) pass "MACWAVE_ -> SUMMERWAVE_" ;;
    *) fail "MACWAVE_ did not fill in SUMMERWAVE_: $out" ;;
esac
case "$out" in
    *'"LINUXWAVE_API_DOMAIN": "https://old.example"'*) pass "the other old name was filled in too" ;;
    *) fail "LINUXWAVE_ was not filled in: $out" ;;
esac

out=$(py_apply '{"env": {"LINUXWAVE_BOTTLE_DOMAIN": "https://linux.example"}}' ) || true
case "$out" in
    *'"SUMMERWAVE_BOTTLE_DOMAIN": "https://linux.example"'*) pass "LINUXWAVE_ -> SUMMERWAVE_" ;;
    *) fail "LINUXWAVE_ did not fill in SUMMERWAVE_: $out" ;;
esac

section "Only new names: the old names are filled in"

out=$(py_apply '{"env": {"SUMMERWAVE_TEST": "/tmp/sandbox"}}' ) || true
case "$out" in
    *'"MACWAVE_TEST": "/tmp/sandbox"'*'"LINUXWAVE_TEST": "/tmp/sandbox"'*) \
        pass "SUMMERWAVE_ -> both old names" ;;
    *) fail "the new name did not fill in the old names: $out" ;;
esac

section "Both set: the new name wins"

out=$(py_apply '{"env": {"SUMMERWAVE_API_DOMAIN": "https://new.example", "MACWAVE_API_DOMAIN": "https://old.example"}}' ) || true
case "$out" in
    *'"MACWAVE_API_DOMAIN": "https://new.example"'*) pass "old name aligned to the new value (one process never holds two values)" ;;
    *) fail "old name did not follow the new name: $out" ;;
esac

section "Idempotent"

out=$(py_apply '{"env": {"MACWAVE_CACERT": "/tmp/ca.pem"}}' ) || true
case "$out" in
    *'"second": []'*) pass "the second run changes nothing" ;;
    *) fail "the second run still changes things: $out" ;;
esac

section "Unrelated variables are left alone"

out=$(py_apply '{"env": {"PATH": "/bin", "MACWAVE_": "", "SUMMERWAVE_": ""}}' ) || true
case "$out" in
    *'"PATH": "/bin"'*) pass "PATH is preserved as is" ;;
    *) fail "PATH was modified: $out" ;;
esac
case "$out" in
    *'"MACWAVE_": ""'*'"SUMMERWAVE_": ""'*) pass "empty prefix is not expanded (no key basename)" ;;
    *) fail "empty prefix was expanded: $out" ;;
esac

section "Shell version (install.sh / uninstall.sh) agrees with the Python version"

# Pull the same function out of both scripts and run it -- they must be the
# same logic, otherwise install time and runtime reach different conclusions
# (which is the root of this whole bug class).
extract_fn() {
    "$PYTHON" - "$1" <<'PY'
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
start = text.index("summerwave_alias_env() {")
end = text.index("\nsummerwave_alias_env\n", start)
print(text[start:end])
PY
}

for script in lib/install.sh lib/uninstall.sh; do
    fn=$(extract_fn "$REPO_DIR/$script") || fn=""
    [ -n "$fn" ] || { fail "summerwave_alias_env not found in $script"; continue; }
    out=$(
        env -i PATH=/usr/bin:/bin MACWAVE_API_DOMAIN="https://shell.example" \
            /bin/bash -c "set -u
$fn
summerwave_alias_env
printf '%s|%s|%s' \"\${SUMMERWAVE_API_DOMAIN:-}\" \"\${MACWAVE_API_DOMAIN:-}\" \"\${LINUXWAVE_API_DOMAIN:-}\""
    ) || true
    case "$out" in
        "https://shell.example|https://shell.example|https://shell.example") \
            pass "the shell version in $script fills all three names" ;;
        *) fail "the shell version in $script gave the wrong result: $out" ;;
    esac
done

section "Run wave end to end: an old name also selects the mirror address"

# MACWAVE_API_DOMAIN points at a fake address and `wave mirror` should show it
# as active -- this goes through the full path (lib/wave.py's envcompat.apply
# -> envvar.raw), not the dictionary comparison above.
source "$REPO_DIR/scripts/components.sh"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
BASE="$(sandbox_prefix "$WORK/root")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

out=$(env -u SUMMERWAVE_API_DOMAIN -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
          -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN -u SUMMERWAVE_CORE_DOMAIN \
          -u SUMMERWAVE_PYTHON_DOMAIN -u SUMMERWAVE_RELEASE_DOMAIN \
          MACWAVE_TEST="$WORK/root" \
          MACWAVE_API_DOMAIN="https://legacy.example/Summerwave/sealane/HEAD" \
          "$PYTHON" "$BASE/lib/wave.py" mirror 2>&1) || true
case "$out" in
    *"https://legacy.example/Summerwave/sealane/HEAD"*env*) pass "old name MACWAVE_API_DOMAIN was recognised" ;;
    *) fail "the old name did not take effect: $(printf '%s' "$out" | head -6)" ;;
esac

# And the other way round: the new name works too (guards against a half
# compatibility implementation that only honours old names)
out=$(env -u SUMMERWAVE_API_DOMAIN -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
          -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN -u SUMMERWAVE_CORE_DOMAIN \
          -u SUMMERWAVE_PYTHON_DOMAIN -u SUMMERWAVE_RELEASE_DOMAIN \
          MACWAVE_TEST="$WORK/root" \
          SUMMERWAVE_API_DOMAIN="https://fresh.example/Summerwave/sealane/HEAD" \
          "$PYTHON" "$BASE/lib/wave.py" mirror 2>&1) || true
case "$out" in
    *"https://fresh.example/Summerwave/sealane/HEAD"*env*) pass "new name SUMMERWAVE_API_DOMAIN still works" ;;
    *) fail "the new name did not take effect: $(printf '%s' "$out" | head -6)" ;;
esac

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -eq 0 ]]; then
    log "All envcompat tests passed"
    exit 0
fi
exit 1
