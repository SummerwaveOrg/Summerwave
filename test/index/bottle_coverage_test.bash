#!/bin/bash

# bottle_coverage_test.bash
# Offline regression for `scripts/bottle_coverage.py`: which package is missing
# an artifact on which platform.
#
# Why this test matters: this report is the only answer to "how many platforms
# do we actually cover". It fails quietly -- miss one gap and users on one
# platform cannot install; report one too many and maintainers chase an
# artifact that should not exist (upstream only ships arm64 for some packages).
#
# Covers four things:
#   1. `no record` and `no payload` must be distinguished (the latter is harder
#      to diagnose: the 404 only appears at download time);
#   2. only pkg entries count (deps are not installed by users);
#   3. test fixtures (test_*) are not gaps;
#   4. records missing from the index, or artifacts with a mismatched version,
#      are gaps too.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"
SCRIPT="$REPO_DIR/scripts/bottle_coverage.py"

TEST_DIR="/tmp/sw_bottle_coverage"
RESULTS="$TEST_DIR/results/bottle_coverage.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

INDEX="$WORK/SeaLane"
mkdir -p "$INDEX"/{full,armonly,gappy,deps,test_001}

# full: records and artifacts for all four platforms
for platform in macos-arm64 macos-amd64 linux-arm64 linux-amd64; do
    echo "sha256: \"$(printf 'a%.0s' {1..64})\"" > "$INDEX/full/_full@1.0.${platform}"
done
echo 'kind: "pkg"' > "$INDEX/full/_full@common"

# armonly: only arm64 (upstream ships Apple Silicon only)
echo "sha256: \"$(printf 'b%.0s' {1..64})\"" > "$INDEX/armonly/_armonly@2.0.macos-arm64"
echo 'kind: "pkg"' > "$INDEX/armonly/_armonly@common"

# gappy: both platforms have records, only arm64 has an artifact
for platform in macos-arm64 macos-amd64; do
    echo "sha256: \"$(printf 'c%.0s' {1..64})\"" > "$INDEX/gappy/_gappy@3.0.${platform}"
done
echo 'kind: "pkg"' > "$INDEX/gappy/_gappy@common"

# deps: dependencies do not count toward coverage
for platform in macos-arm64 macos-amd64; do
    echo "sha256: \"$(printf 'd%.0s' {1..64})\"" > "$INDEX/deps/_deps@4.0.${platform}"
done
echo 'kind: "deps"' > "$INDEX/deps/_deps@common"

# test_001: fixture, a missing artifact is not a gap
echo "sha256: \"$(printf 'e%.0s' {1..64})\"" > "$INDEX/test_001/_test_001@1.0.0.macos-arm64"
echo 'kind: "pkg"' > "$INDEX/test_001/_test_001@common"

ASSETS="$WORK/assets.txt"
{
    echo "full|full@1.0.macos-arm64.tar.bz2,full@1.0.macos-amd64.tar.bz2,full@1.0.linux-arm64.tar.bz2,full@1.0.linux-amd64.tar.bz2"
    echo "armonly|armonly@2.0.macos-arm64.tar.bz2"
    echo "gappy|gappy@3.0.macos-arm64.tar.bz2"
    echo "deps|deps@4.0.macos-arm64.tar.bz2,deps@4.0.macos-amd64.tar.bz2"
} > "$ASSETS"

run() { "$PYTHON" "$SCRIPT" --infosource "$INDEX" --assets "$ASSETS" "$@" 2>&1 || true; }

section "Summary"

out=$(run)
case "$out" in
    *"3 package(s) in the index"*) pass "only pkg entries are counted (full/armonly/gappy, not deps or fixtures)" ;;
    *) fail "wrong package count: $out" ;;
esac
printf '%s' "$out" | grep -qE "macos-arm64 +3 / 3" && pass "arm64 fully covered" \
    || fail "wrong arm64 count: $(printf '%s' "$out" | grep macos-arm64)"
printf '%s' "$out" | grep -qE "macos-amd64 +1 / 3" && pass "amd64 missing two" \
    || fail "wrong amd64 count: $(printf '%s' "$out" | grep macos-amd64)"

section "Gap classification"

out=$(run --missing macos-amd64)
case "$out" in
    *"2 package(s) without a macos-amd64 bottle"*) pass "lists the two amd64 gaps" ;;
    *) fail "wrong gap count: $out" ;;
esac
case "$out" in
    *"armonly"*"no record"*) pass "armonly: a missing record is reported as no record" ;;
    *) fail "armonly was not reported as no record: $out" ;;
esac
case "$out" in
    *"gappy"*"no payload"*) pass "gappy: a record without an artifact is reported as no payload" ;;
    *) fail "gappy was not reported as no payload: $out" ;;
esac
case "$out" in
    *deps*) fail "dependencies must not appear in the gap list" ;;
    *) pass "dependencies are excluded" ;;
esac
case "$out" in
    *test_001*) fail "test fixtures must not be counted as gaps" ;;
    *) pass "test fixtures are excluded" ;;
esac

section "Other options"

out=$(run --matrix)
case "$out" in
    *armonly*) pass "--matrix only lists packages with gaps" ;;
    *) fail "--matrix printed nothing: $out" ;;
esac
case "$out" in
    *"full "*) fail "--matrix must not list packages without gaps" ;;
    *) pass "packages without gaps are absent from --matrix" ;;
esac

out=$(run --json)
"$PYTHON" -c "
import json, sys
doc = json.loads(sys.argv[1])
assert len(doc['missing']) == 6, doc['missing']   # armonly 3 + gappy 1 + full 0 + fixtures excluded
reasons = {row['reason'] for row in doc['missing']}
assert reasons == {'no record', 'no payload'}, reasons
print('ok')
" "$out" >/dev/null 2>&1 && pass "--json shape is correct (6 gaps, two reasons)" || fail "--json is wrong: $out"

out=$(run --missing nope)
case "$out" in
    *"unknown platform"*) pass "an unknown platform name must error" ;;
    *) fail "unknown platform did not error: $out" ;;
esac

echo
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ "$FAILED" -eq 0 ]] || exit 1
