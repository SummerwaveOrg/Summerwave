#!/bin/bash

# envfile_test.bash
# User-level settings file and `wave mirror set / unset / get` (config/envfile.py).
#
# Why this file exists: mirror addresses and credentials used to live only in
# the shell environment, and GUI apps started from Finder get no shell
# variables -- double-clicking always fell back to the official default address.
#
# Pins five things:
#   1. location: on macOS ~/Library/Application Support/Summerwave/env.sh with
#      mode 0600;
#   2. effect: values in the file need no export; every command reads them
#      (even child curl processes);
#   3. precedence: a real environment variable beats the file;
#   4. validation: invalid addresses are not stored (storing one would break
#      every later command, far away from where the mistake was made);
#   5. honesty: `unset` says so when it removes something and says so when
#      nothing was set; passwords are always masked in output.

set -eEuo pipefail
set -x

# Language: English assertions, pinned locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_envfile_test"
RESULTS="$TEST_DIR/results/envfile_test.log"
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
source "$REPO_DIR/scripts/components.sh"
PYTHON="${MACWAVE_PYTHON:-python3}"

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

# The whole test runs inside the test root: configpaths moves HOME into $ROOT
# when it sees it, so the settings file lands under $ROOT/Users/<you>/... and
# the real home directory is untouched.
export MACWAVE_TEST="$ROOT"

# MACWAVE_TEST moves HOME into the test root (configpaths' rule: test root plus
# the relative path of the real HOME), so the settings file is at
# $ROOT/Users/<you>/Library/Application Support/Summerwave/env.sh
if [[ "$(uname -s)" == "Darwin" ]]; then
    FILE="$ROOT${HOME}/Library/Application Support/Summerwave/env.sh"
else
    FILE="$ROOT${XDG_CONFIG_HOME:-$HOME/.config}/summerwave/env.sh"
fi

# Clear every variable: the outer shell may have them set (mirror addresses are
# common on dev machines); without clearing we could not tell whether the file
# took effect or an environment variable did.
run_wave() {
    env -u SUMMERWAVE_API_DOMAIN -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN \
        -u SUMMERWAVE_CORE_DOMAIN -u SUMMERWAVE_PYTHON_DOMAIN -u SUMMERWAVE_RELEASE_DOMAIN \
        -u MACWAVE_PIP_INDEX \
        "$PYTHON" "$BASE/lib/wave.py" "$@"
}

section "When no file exists yet"

set +x
out=$(run_wave mirror 2>&1) || true
set -x
case "$out" in
    *"api      default"*) pass "without a file everything uses the built-in defaults" ;;
    *) fail "defaults are wrong: $(printf '%s' "$out" | head -4)" ;;
esac
if [[ -f "$FILE" ]]; then
    fail "a file was written even though nothing was set"
else
    pass "no file and no error"
fi

section "set writes the file and takes effect immediately"

set +x
out=$(run_wave mirror set api "https://mirror.example.cn/Summerwave/sealane/HEAD" 2>&1) || true
set -x
case "$out" in
    *"api is now"*) pass "set states what it changed" ;;
    *) fail "set output is wrong: ${out}" ;;
esac
if [[ -f "$FILE" ]]; then
    pass "the file was written"
else
    fail "the file was not written: $FILE"
fi

# GNU stat first: on Linux `stat -f` means "file system status" and prints a block of
# filesystem data on stdout before failing over, which is not a mode string.
perms=$(stat -c "%a" "$FILE" 2>/dev/null || stat -f "%Sp" "$FILE" 2>/dev/null || true)
case "$perms" in
    -rw-------|600) pass "mode is 0600 (it may hold credentials)" ;;
    *) fail "mode is ${perms}, should be owner read/write only" ;;
esac

set +x
out=$(run_wave mirror 2>&1) || true
set -x
case "$out" in
    *"api      file"*) pass "no export needed; the command reads it itself" ;;
    *) fail "the value in the file did not take effect: $(printf '%s' "$out" | head -4)" ;;
esac

# A child process (the bash stage's curl) must see it too: the file's values are
# injected into the environment, not only used inside Python.
RESULT=$("$PYTHON" - "$BASE" <<'PY'
import os, subprocess, sys
from pathlib import Path

base = Path(sys.argv[1])
sys.path[:0] = [str(base / name) for name in
                ("lib", "config", "pkg", "net", "cli", "surfboard")]
import envfile
# Use a clean environment: the outer shell may already set this variable, in
# which case apply() should not override it anyway.
clean = {}
applied = envfile.apply(clean)
child = subprocess.run(["/bin/sh", "-c", 'printf %s "$SUMMERWAVE_API_DOMAIN"'],
                       capture_output=True, text=True, env=clean)
print("ok" if child.stdout.startswith("https://mirror.example.cn") else
      "child saw %r (applied=%s)" % (child.stdout, applied))
PY
) || RESULT=""
if [[ "$RESULT" == "ok" ]]; then
    pass "a child process (shell stage) can read it too"
else
    fail "$RESULT"
fi

section "The environment variable beats the file"

out=$(env -u SUMMERWAVE_BOTTLE_DOMAIN SUMMERWAVE_API_DOMAIN="https://env.example.cn/api" \
      "$PYTHON" "$BASE/lib/wave.py" mirror 2>&1) || true
case "$out" in
    *"env.example.cn"*) pass "a real environment variable takes precedence" ;;
    *) fail "the environment variable was overridden by the file: $(printf '%s' "$out" | head -4)" ;;
esac

section "Invalid addresses are rejected"

set +x
RC=0
out=$(run_wave mirror set bottle "not-a-url" 2>&1) || RC=$?
set -x
rc=$RC
if [[ "$rc" -ne 0 ]]; then
    pass "an invalid address is rejected"
else
    fail "an invalid address was stored anyway"
fi
case "$out" in
    *"missing a scheme"*) pass "the error explains what is wrong" ;;
    *) fail "the error is unclear: $out" ;;
esac
if grep -q "bottle   .*not-a-url" < <(run_wave mirror 2>&1); then
    fail "the bad address got into the file"
else
    pass "the bad address was not written to the file"
fi

set +x
RC=0
out=$(run_wave mirror set bogus x 2>&1) || RC=$?
set -x
if [[ "$RC" -ne 0 ]]; then
    pass "an unknown setting name is rejected"
else
    fail "unknown setting unexpectedly succeeded"
fi

section "Password masking"

set +x
run_wave mirror set deps "https://user:secret@mirror.example.cn/deps" >/dev/null 2>&1 || true
out=$(run_wave mirror 2>&1) || true
set -x
case "$out" in
    *secret*) fail "the password was printed to the terminal" ;;
    *"user:******@mirror.example.cn"*) pass "password masked, username kept" ;;
    *) fail "masked shape is wrong: $(printf '%s' "$out" | grep deps || true)" ;;
esac
case "$(cat "$FILE")" in
    *secret*) pass "the file holds the real value (it has to work)" ;;
    *) fail "the file does not hold the real value, so it would not work" ;;
esac

section "unset"

set +x
out=$(run_wave mirror unset api 2>&1) || true
set -x
case "$out" in
    *"no longer set"*) pass "unset says it removed the value" ;;
    *) fail "unset output is wrong: $out" ;;
esac
set +x
out=$(run_wave mirror unset api 2>&1) || true
set -x
case "$out" in
    *"was not set"*) pass "it is honest when nothing was set" ;;
    *) fail "the second unset must not claim it removed something: $out" ;;
esac
set +x
out=$(run_wave mirror 2>&1) || true
set -x
case "$out" in
    *"api      default"*) pass "after unset the default is back" ;;
    *) fail "the default did not come back after unset: $(printf '%s' "$out" | head -4)" ;;
esac

section "set --all: one site address expands to seven entries"

# People who do not live in a terminal only need to remember one address.
# `--all` expands the site root into seven settings -- the site layout is ours
# (sealane/ bottle/ deps/ core/ release/ python/ runtime/), so it can be derived
# instead of typed one entry at a time.
set +x
out=$(run_wave mirror set --all "https://user:pw@mirror.example.cn/Summerwave" 2>&1) || true
set -x
case "$out" in
    *"Saved in"*) pass "set --all wrote the values" ;;
    *) fail "set --all failed: ${out}" ;;
esac

set +x
out=$(run_wave mirror --raw --only-set 2>&1) || true
set -x
for needle in "sealane/HEAD" "/Summerwave/bottle" "/Summerwave/deps" \
              "/Summerwave/core" "/Summerwave/release" "/Summerwave/python" \
              "/Summerwave/runtime"; do
    case "$out" in
        *"$needle"*) ;;
        *) fail "after set --all ${needle} is missing: $(printf '%s' "$out" | head -3)" ;;
    esac
done
pass "all seven addresses point at the same site"

# Feed the full api address to --all again; it must not become
# .../sealane/HEAD/bottle
set +x
out=$(run_wave mirror set --all "https://user:pw@mirror.example.cn/Summerwave/sealane/HEAD" 2>&1) || true
out=$(run_wave mirror --raw --only-set 2>&1) || true
set -x
case "$out" in
    *"sealane/HEAD/bottle"*) fail "set --all did not fall back to the site root: $(printf '%s' "$out" | grep bottle || true)" ;;
    *) pass "a known suffix falls back to the site root" ;;
esac

section "--json and help"

set +x
out=$(run_wave mirror get --json 2>&1) || true
set -x
if "$PYTHON" -c "
import json, sys
doc = json.loads(sys.argv[1])
rows = {row['name']: row for row in doc['mirrors']}
assert 'api' in rows and 'deps' in rows, rows.keys()
assert rows['deps']['source'] == 'file', rows['deps']
assert 'secret' not in json.dumps(doc), 'password appears in --json'
print('ok')
" "$out" >/dev/null 2>&1; then
    pass "get --json has the right shape and no plain-text password"
else
    fail "get --json is wrong: $out"
fi

set +x
out=$(run_wave mirror --help 2>&1) || true
set -x
case "$out" in
    *"m"*"set"*) pass "help mentions set" ;;
    *) fail "help does not mention set/unset" ;;
esac

section "Test root also isolates an explicit XDG_CONFIG_HOME"

# An explicit XDG_CONFIG_HOME is an absolute path outside HOME. Under a test root it
# must be mapped inside too, otherwise the file lands in the real config directory and
# every later process in the job reads those leftovers.
if [[ "$(uname -s)" != "Darwin" ]]; then
    XDG_OUTSIDE="$WORK/xdg-config"
    set +x
    XDG_PYTHONPATH="$BASE/lib:$BASE/config:$BASE/pkg:$BASE/net:$BASE/cli:$BASE/surfboard"
    out=$(XDG_CONFIG_HOME="$XDG_OUTSIDE" PYTHONPATH="$XDG_PYTHONPATH" "$PYTHON" -c '
import envfile
print(envfile.path())
' 2>&1) || true
    set -x
    case "$out" in
        "$ROOT$XDG_OUTSIDE"/*) pass "XDG_CONFIG_HOME is mapped under the test root" ;;
        *) fail "XDG_CONFIG_HOME escaped the test root: $out" ;;
    esac
else
    pass "XDG_CONFIG_HOME is not used on macOS"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -eq 0 ]]; then
    log "All envfile tests passed"
    exit 0
fi
exit 1
