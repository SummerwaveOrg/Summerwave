#!/bin/bash

# lock_test.bash
# Mutual exclusion lock for the install tree (lib/lock.py): only one wave that
# mutates the install tree is allowed at a time.
#
# Why this is needed: two concurrent waves collide on rm -rf+mv of
# Shore/<name>/<version>/, on bin/, on the .depped_* refcount (read-modify-write)
# and on the same-named .partial in downloads/tmp. The symptom is always "what
# the other command installed is wrong", while the error points somewhere else.
# Once the lock degrades to "always acquirable", that line of defense is gone
# and no other test would notice.
#
# Fully offline: the probe command is `wave install`, which takes the lock
# before downloading (the network will surely fail, but that does not affect
# whether the lock was acquired).

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_lock_test"
RESULTS="$TEST_DIR/results/lock_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}

# shellcheck source=../scripts/testlib.sh
source "$REPO_DIR/scripts/testlib.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/lock_test.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0

log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

SANDBOX="$WORK/sandbox"
BASE="$(test_prefix "$SANDBOX")"
mkdir -p "$BASE"/{bin,Shore,var}
printf "MACWAVE_VERSION='4.99.0'\n" > "$BASE/var/config.sh"
for component in cli config lib net pkg surfboard; do
    ln -sfn "$REPO_DIR/$component" "$BASE/$component"
done

LOCK_FILE="$BASE/var/lock/wave.lock"

wave() {
    RC=0
    OUT=$(MACWAVE_TEST="$SANDBOX" "$PYTHON" "$REPO_DIR/lib/wave.py" "$@" < /dev/null 2>&1) || RC=$?
}

# Probe: `wave install` takes the lock before sending its first network request,
# so the lock behavior is testable offline. It eventually fails because the
# index is unreachable -- all that matters here is whether the lock was taken.
lock_free() {
    [[ "$OUT" != *"another wave is running"* ]]
}

section "With no other wave it works as usual and leaves no lock behind"

wave install lock_probe@1.0
lock_free && pass "the lock can be acquired when there is no contention" \
    || fail "the normal path failed (rc=${RC}): $(printf '%.200s' "$OUT")"
[[ -f "$LOCK_FILE" ]] && pass "the lock file was created (${LOCK_FILE})" \
    || fail "the lock file was not created"

# Leaving the lock file is fine (the next run overwrites its content), but the
# pid inside must be in a "no one holds it, yet visible" state; the real
# criterion is that the next run can still acquire the lock.
wave install lock_probe@1.0
lock_free && pass "the lock is released after the previous run exits (can be re-acquired)" \
    || fail "the lock was not released (rc=${RC}): $(printf '%.200s' "$OUT")"

section "When someone else holds the lock it fails immediately and says who"

# Start a holder: acquire the lock, write its own pid and action, then sleep
MACWAVE_TEST="$SANDBOX" "$PYTHON" - "$REPO_DIR" "$BASE" <<'PY' &
import os, sys, time
repo, base = sys.argv[1], sys.argv[2]
sys.path[:0] = [repo + "/lib", repo + "/config", repo + "/cli", repo + "/net",
                repo + "/pkg", repo + "/surfboard"]
from lock import tree_lock
with tree_lock("install jq"):
    print("HOLDING", flush=True)
    time.sleep(30)
PY
HOLDER=$!

# Wait until it actually holds the lock (up to 10 seconds); otherwise the
# assertions below only test "no lock"
for _ in $(seq 1 100); do
    if [ -f "$LOCK_FILE" ] && grep -q "install jq" "$LOCK_FILE" 2> /dev/null; then
        break
    fi
    sleep 0.1
done
grep -q "install jq" "$LOCK_FILE" 2> /dev/null \
    && pass "the holder acquired the lock and wrote its action" \
    || fail "the holder could not acquire the lock ($(cat "$LOCK_FILE" 2> /dev/null))"

wave install lock_probe@1.0
[[ "$RC" -ne 0 ]] && pass "the command fails under contention" || fail "it still succeeded under contention (rc=${RC})"
[[ "$OUT" == *"another wave is running"* ]] \
    && pass "the error says it is 'another wave'" || fail "the error does not say why: $(printf '%.200s' "$OUT")"
[[ "$OUT" == *"install jq"* ]] \
    && pass "the error includes what the holder is doing" || fail "the error lacks holder info: $(printf '%.200s' "$OUT")"
[[ "$OUT" == *"do not delete"* ]] \
    && pass "it warns not to delete the lock file by hand" || fail "missing the 'do not delete the lock file' hint"

kill "$HOLDER" 2> /dev/null || true
wait "$HOLDER" 2> /dev/null || true

section "After the holder is killed with kill -9 the lock is released automatically"

MACWAVE_TEST="$SANDBOX" "$PYTHON" - "$REPO_DIR" <<'PY' &
import sys, time
repo = sys.argv[1]
sys.path[:0] = [repo + "/lib", repo + "/config", repo + "/cli", repo + "/net",
                repo + "/pkg", repo + "/surfboard"]
from lock import tree_lock
with tree_lock("uninstall yq"):
    print("HOLDING", flush=True)
    time.sleep(30)
PY
HOLDER=$!
for _ in $(seq 1 100); do
    if grep -q "uninstall yq" "$LOCK_FILE" 2> /dev/null; then
        break
    fi
    sleep 0.1
done
kill -9 "$HOLDER" 2> /dev/null || true
wait "$HOLDER" 2> /dev/null || true
sleep 0.3
wave install lock_probe@1.0
lock_free && pass "after kill -9 the lock can be re-acquired immediately (flock released by the kernel)" \
    || fail "the lock is still unavailable after kill -9 (rc=${RC}): $(printf '%.200s' "$OUT")"

section "The same process can re-enter (does not deadlock itself)"

RC=0
OUT=$(MACWAVE_TEST="$SANDBOX" "$PYTHON" - "$REPO_DIR" <<'PY' 2>&1
import sys
repo = sys.argv[1]
sys.path[:0] = [repo + "/lib", repo + "/config", repo + "/cli", repo + "/net",
                repo + "/pkg", repo + "/surfboard"]
from lock import tree_lock
with tree_lock("outer"):
    with tree_lock("inner"):
        with tree_lock("inner2"):
            print("NESTED-OK")
print("RELEASED")
PY
) || RC=$?
[[ "$RC" -eq 0 && "$OUT" == *"NESTED-OK"* && "$OUT" == *"RELEASED"* ]] \
    && pass "nested acquisition of the same lock does not deadlock" || fail "nested acquisition failed (rc=${RC}): $(printf '%.200s' "$OUT")"

section "The lock directory and file are group-writable even under umask 022"

# The shared install tree is group-writable (775 + admin group) so any admin in
# the group can use it. The lock is created under the caller's umask; 022 would
# yield 755/644 and the second admin would get Permission denied, degrading to
# "no mutual exclusion". Both must end up group-writable.
perm_of() {
    if stat -c %A "$1" >/dev/null 2>&1; then
        stat -c %A "$1"
    else
        stat -f %Sp "$1"
    fi
}
rm -rf "$BASE/var/lock"
( umask 022; wave install lock_probe@1.0 )
lock_dir="$BASE/var/lock"
file_perm=$(perm_of "$LOCK_FILE")
dir_perm=$(perm_of "$lock_dir")
[[ "${file_perm:5:1}" == "w" ]] \
    && pass "lock file is group-writable under umask 022 (${file_perm})" \
    || fail "lock file is not group-writable under umask 022 (${file_perm})"
[[ "${dir_perm:5:1}" == "w" ]] \
    && pass "lock directory is group-writable under umask 022 (${dir_perm})" \
    || fail "lock directory is not group-writable under umask 022 (${dir_perm})"

section "Every command that should take the lock does"

# prefix no longer modifies the tree (path is fixed and cannot be moved), and
# transferrer was removed -- neither should take the lock anymore.
for spec in "pkg/pkginstaller.py:install" "pkg/uninstaller.py:uninstall" \
            "pkg/upgrader.py:upgrade" "lib/selfupdate.py:selfupdate"; do
    file="${spec%%:*}"
    label="${spec##*:}"
    if grep -q "tree_lock" "$REPO_DIR/$file"; then
        pass "$label acquires the install lock"
    else
        fail "$file does not acquire the install lock (tree-mutating commands must be mutually exclusive)"
    fi
done

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -eq 0 ]]; then
    log "All lock tests passed"
    exit 0
else
    exit 1
fi
