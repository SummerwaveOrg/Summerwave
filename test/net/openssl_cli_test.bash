#!/bin/bash

# openssl_cli_test.bash
# Three contracts for the bundled openssl (<install root>/libexec/openssl):
#
#   1. it is the **only** hash and signature verification source: once it is
#      installed, no PATH lookup is consulted;
#   2. when none exists it **fails clearly**, never silently passes and never
#      raises a Python traceback;
#   3. the hard-coded checksums in install.sh agree with config/runtime.toml
#      (drift test).
#
# Fully offline: signatures are made with keys generated on the spot, no
# network is touched.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_openssl_cli_test"
RESULTS="$TEST_DIR/results/openssl_cli_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected $3, got $2)"; fi; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"
source "$REPO_DIR/scripts/components.sh"

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var" "$BASE/libexec"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

section "Checksums agree with the mirror table"
if "$PYTHON" "$REPO_DIR/scripts/check_runtime_shas.py" >/dev/null 2>&1; then
    pass "runtime.toml and the 4 platform checksums in install.sh agree"
else
    fail "runtime.toml and install.sh disagree: $( "$PYTHON" "$REPO_DIR/scripts/check_runtime_shas.py" 2>&1 | head -3 || true )"
fi

section "The bundled openssl is preferred when present"
# Use the system one as a sample: /usr/bin/openssl only links libSystem
# (LibreSSL). Do not use `command -v openssl` -- on a machine with the SeaLane
# openssl package it points at /opt/macwave/bin/openssl, which is dynamically
# linked and will not start outside Shore/'s lib/.
SYSTEM_OPENSSL="/usr/bin/openssl"
if [[ -z "$SYSTEM_OPENSSL" ]]; then
    fail "no openssl on this machine; cannot prepare a sample (skipping this section)"
else
    # Symlink instead of copy: on Apple Silicon copying /usr/bin/openssl
    # elsewhere gets SIGKILLed by AMFI (the signature follows the path). A
    # symlink still points at that signed file, valid for `os.access(X_OK)` and
    # execution -- this section verifies "which one is chosen", not "copying".
    ln -sf "$SYSTEM_OPENSSL" "$BASE/libexec/openssl"
    chosen=$(MACWAVE_TEST="$ROOT" "$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/net', '$BASE/pkg', '$BASE/cli', '$BASE/surfboard']
import selfupdate
print(selfupdate.openssl_executable()[0])
" 2>&1) || true
    check "selfupdate picks libexec/openssl" "$chosen" "$BASE/libexec/openssl"

    # End to end: sign a sample with the bundled copy, then verify it through
    # selfupdate._verify. PATH deliberately holds only an empty directory --
    # proving this path never falls back to system openssl.
    printf 'signed payload\n' > "$WORK/doc"
    "$BASE/libexec/openssl" genrsa -out "$WORK/key.pem" 2048 >/dev/null 2>&1 || true
    "$BASE/libexec/openssl" rsa -in "$WORK/key.pem" -pubout -out "$WORK/pub.pem" >/dev/null 2>&1 || true
    "$BASE/libexec/openssl" dgst -sha256 -sign "$WORK/key.pem" -out "$WORK/doc.sig" "$WORK/doc" || true
    ABS_PYTHON="$(command -v "$PYTHON")"
    verdict=$(mkdir -p "$WORK/emptybin" && PATH="$WORK/emptybin" MACWAVE_TEST="$ROOT" "$ABS_PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/net', '$BASE/pkg', '$BASE/cli', '$BASE/surfboard']
import selfupdate
print('good', selfupdate._verify('$WORK/doc', '$WORK/doc.sig', '$WORK/pub.pem'))
open('$WORK/doc', 'w').write('tampered payload\n')
print('bad ', selfupdate._verify('$WORK/doc', '$WORK/doc.sig', '$WORK/pub.pem'))
" 2>&1) || true
    check "bundled openssl verification: good passes, tampered fails" \
        "$(echo "$verdict" | tr '\n' ' ' | sed 's/ *$//')" "good True bad  False"
fi

section "With no openssl at all it fails clearly"
out=$(MACWAVE_TEST="$ROOT" "$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/net', '$BASE/pkg', '$BASE/cli', '$BASE/surfboard']
import selfupdate
# Simulate 'this machine has no openssl at all': report every candidate as
# non-executable.
import os
real_access = os.access
os.access = lambda path, mode: False if 'openssl' in str(path) else real_access(path, mode)
import shutil
shutil.which = lambda name, *a, **k: None
try:
    selfupdate._verify('$WORK/doc', '$WORK/doc.sig', '$WORK/pub.pem')
    print('NOT-RAISED')
except SystemExit as exit_code:
    print('EXIT', exit_code.code)
" 2>&1) || true
if [[ "$out" == *"EXIT 1"* && "$out" == *"no openssl to verify"* ]]; then
    pass "no openssl -> clear reason and exit 1, not a traceback"
else
    fail "behaviour without openssl is wrong: $(echo "$out" | tail -3 | tr '\n' ' ' || true)"
fi

section "install.sh's hash tool selection"
# Extract the two functions and run them: install.sh runs main at the end, so
# it cannot be sourced directly.
{
    sed -n '/^mw_sha256_pick()/,/^}/p' "$BASE/lib/install.sh"
    sed -n '/^mw_sha256()/,/^}/p' "$BASE/lib/install.sh"
} > "$WORK/hashfn.sh"
check "mw_sha256 prefers libexec/openssl" \
    "$(LIBEXEC_DIR="$BASE/libexec" bash -c "
        source '$WORK/hashfn.sh'
        printf 'summerwave\n' > '$WORK/f'
        # Call directly and redirect output to a file: \$(mw_sha256 ...) opens a
        # subshell, where _MW_SHA256_KIND is set and not visible outside.
        mw_sha256 '$WORK/f' > '$WORK/digest'
        printf '%s %s\n' \"\$_MW_SHA256_KIND\" \"\$(cat '$WORK/digest')\"
    " 2>&1)" \
    "openssl $(printf 'summerwave\n' | "$BASE/libexec/openssl" dgst -sha256 -r | awk '{print $1}')"

check "falls back to an absolute path when the bundled one is absent (not empty)" \
    "$(LIBEXEC_DIR="$WORK/nonexistent" bash -c "
        source '$WORK/hashfn.sh'
        printf 'summerwave\n' > '$WORK/f'
        printf '%s\n' \"\$(mw_sha256 '$WORK/f')\"
    " 2>&1)" \
    "$(printf 'summerwave\n' | shasum -a 256 | awk '{print $1}')"

# Do not simulate "none at all" by clearing PATH: awk is on PATH too and would
# fail first, so the branch under test would not be exercised. Make the pick
# function report "not found" directly instead.
set +x
RC=0
out=$(LIBEXEC_DIR="$WORK/nonexistent" bash -c "
    source '$WORK/hashfn.sh'
    mw_sha256_pick() { return 1; }
    mw_sha256 '$WORK/f'
" 2>&1) || RC=$?
set -x
out="$out
rc=$RC"
if [[ "$out" == *"no sha256 tool"* && "$out" == *"rc=1"* ]]; then
    pass "with no tool at all it reports clearly and exits 1"
else
    fail "output when no tool is available is wrong: $(echo "$out" | tail -2 | tr '\n' ' ' || true)"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -eq 0 ]]; then
    log "All bundled openssl tests passed"
    exit 0
fi
exit 1
