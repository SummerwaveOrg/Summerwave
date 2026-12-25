#!/bin/bash

# downloads_test.bash
# Stale .partial files in downloads/tmp must be cleaned up during install /
# uninstall.
#
# Why this is needed: a .partial file has only two normal fates -- renamed when
# the download completes, or deleted when the command fails. An interruption
# (Ctrl-C, network drop, closing the lid) leaves one behind for `-C` resume,
# but once the user stops retrying it keeps occupying hundreds of MB to a few
# GB, and it is neither in `wave list` nor on any uninstall path.
#
# The criterion is mtime only (7 days), so this creates old and new files with
# `touch -t`; the boundaries are 8 days and 6 days, not exactly 7, so a slightly
# slow machine does not flip the verdict.
#
# Fully offline: calls lib/downloads.py directly, no network, never touches a
# real install tree.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_downloads_test"
RESULTS="$TEST_DIR/results/downloads_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
# sandbox_prefix (install root per platform) comes from here
# shellcheck source=../scripts/components.sh
source "$REPO_DIR/scripts/components.sh"
PYTHON=${PYTHON:-python3}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/downloads_test.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0

log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

SANDBOX="$WORK/sandbox"
BASE="$(sandbox_prefix "$SANDBOX")"
TMP_DIR="$BASE/downloads/tmp"
mkdir -p "$SANDBOX/opt/macwave_config" "$BASE/bin" "$TMP_DIR"
printf '{"prefix": "%s"}' "$BASE" > "$SANDBOX/opt/macwave_config/config.json"
for component in cli config lib net pkg surfboard; do
    ln -sfn "$REPO_DIR/$component" "$BASE/$component"
done

# Create a file whose mtime is a given number of days in the past.
aged() {  # aged <path> <days>
    touch "$1"
    if [[ "$(uname)" == "Darwin" ]]; then
        touch -t "$(date -v-"$2"d +%Y%m%d%H%M)" "$1"
    else
        touch -d "$2 days ago" "$1"
    fi
}

sweep() {  # run one sweep in the sandbox, leaving output in OUT and exit code in RC
    RC=0
    OUT=$(MACWAVE_TEST="$SANDBOX" "$PYTHON" - "$REPO_DIR" <<'PY' 2>&1
import sys
repo = sys.argv[1]
sys.path[:0] = [repo + "/lib", repo + "/config", repo + "/cli", repo + "/net",
                repo + "/pkg", repo + "/surfboard"]
from downloads import sweep_stale_partials
removed = sweep_stale_partials()
print("REMOVED=" + ",".join(sorted(removed)))
PY
    ) || RC=$?
}

section "Only clean .partial files older than 7 days"

aged "$TMP_DIR/jq-1.8.2-arm64.tar.gz.partial" 8
aged "$TMP_DIR/yq-2.47.1-arm64.tar.gz.partial" 6
sweep
[[ "$RC" -eq 0 ]] && pass "the cleanup itself must not fail" || fail "sweep exited abnormally (rc=${RC}): $(printf '%.200s' "$OUT")"
[[ ! -e "$TMP_DIR/jq-1.8.2-arm64.tar.gz.partial" ]] && pass "an 8-day-old .partial is deleted" \
    || fail "the 8-day-old .partial is still there"
[[ -e "$TMP_DIR/yq-2.47.1-arm64.tar.gz.partial" ]] && pass "a 6-day-old .partial is kept (still resumable)" \
    || fail "the 6-day-old .partial was wrongly deleted"
[[ "$OUT" == *"REMOVED=jq-1.8.2-arm64.tar.gz.partial" ]] && pass "the return value names the deleted file" \
    || fail "wrong return value: $(printf '%.200s' "$OUT")"
[[ "$OUT" == *"Cleaned up 1 stale partial download(s)"* ]] && pass "a summary line is printed" \
    || fail "no summary line: $(printf '%.200s' "$OUT")"
[[ "$OUT" == *"untouched for 7+ days"* ]] && pass "the summary states the criterion (how long untouched)" \
    || fail "the summary does not state the criterion: $(printf '%.200s' "$OUT")"
[[ "$OUT" == *"downloads/tmp"* ]] && pass "the summary includes the directory (users know what got cleaned)" \
    || fail "the summary does not include the directory: $(printf '%.200s' "$OUT")"
[[ "$OUT" == *"jq-1.8.2-arm64.tar.gz.partial"* ]] && pass "the summary names the deleted file" \
    || fail "the summary does not name it: $(printf '%.200s' "$OUT")"

section "Leave other files alone"

aged "$TMP_DIR/ffmpeg-7.1-arm64.tar.gz" 30     # a finished archive that was not deleted
aged "$TMP_DIR/notes.txt" 30                   # an unrelated file
aged "$TMP_DIR/.hidden.partial" 30             # a dot-prefixed .partial counts too
mkdir -p "$TMP_DIR/subdir.partial"
aged "$TMP_DIR/subdir.partial/keep" 30         # a directory (must not recurse into it)
sweep
[[ -e "$TMP_DIR/ffmpeg-7.1-arm64.tar.gz" ]] && pass "a finished archive is not its business" \
    || fail "deleted a finished archive (that belongs to someone else)"
[[ -e "$TMP_DIR/notes.txt" ]] && pass "non-.partial files are untouched" || fail "deleted a non-.partial file"
[[ ! -e "$TMP_DIR/.hidden.partial" ]] && pass "a dot-prefixed .partial is cleaned too" \
    || fail "a dot-prefixed .partial was missed"
[[ -d "$TMP_DIR/subdir.partial" && -e "$TMP_DIR/subdir.partial/keep" ]] \
    && pass "directories are not recursed into or deleted" || fail "deleted a .partial directory with its contents"

section "Many files do not flood the output"

for index in 1 2 3 4 5 6; do
    aged "$TMP_DIR/many-$index-arm64.tar.gz.partial" 10
done
sweep
[[ "$OUT" == *"(+3)"* ]] && pass "beyond three only the first three are listed and the rest counted" \
    || fail "all names were listed: $(printf '%.300s' "$OUT")"
[[ ! -e "$TMP_DIR/many-6-arm64.tar.gz.partial" ]] && pass "the unlisted ones were really deleted" \
    || fail "only the listed ones were deleted"

section "No downloads/tmp does not error"

rm -rf "$TMP_DIR"
sweep
[[ "$RC" -eq 0 ]] && pass "quietly skips when the directory is absent" \
    || fail "errored when the directory is absent (rc=${RC}): $(printf '%.200s' "$OUT")"
[[ "$OUT" == *"REMOVED="* ]] && pass "returns an empty list" || fail "did not return a list"
mkdir -p "$TMP_DIR"

section "When a file cannot be deleted, skip it and do not fail the command"

aged "$TMP_DIR/locked.partial" 10
chmod 500 "$TMP_DIR"
sweep
chmod 755 "$TMP_DIR"
if [[ "$(id -u)" == "0" ]]; then
    log "      (root ignores directory permissions, skipping this group)"
else
    [[ "$RC" -eq 0 ]] && pass "a delete failure does not throw" \
        || fail "failing to delete made the command fail (rc=${RC}): $(printf '%.200s' "$OUT")"
    [[ -e "$TMP_DIR/locked.partial" ]] && pass "the undeletable file stays (try again later)" \
        || fail "claimed it could not be deleted yet it was?"
fi
rm -f "$TMP_DIR/locked.partial"

section "install and uninstall both hook into this"

grep -q "sweep_stale_partials" "$REPO_DIR/pkg/pkginstaller.py" \
    && pass "the install path calls the cleanup" || fail "the install path does not call the cleanup"
grep -q "sweep_stale_partials" "$REPO_DIR/pkg/uninstaller.py" \
    && pass "the uninstall path calls the cleanup" || fail "the uninstall path does not call the cleanup"
# Must be after the lock: another wave may be writing a .partial in downloads/tmp
python3 - "$REPO_DIR" <<'PY' && pass "the cleanup happens after acquiring the lock (install)" \
    || fail "the cleanup runs before acquiring the lock (would delete files others are writing)"
import sys, pathlib
text = pathlib.Path(sys.argv[1], "pkg", "pkginstaller.py").read_text()
lock_at = text.find('with tree_lock("install")')
sweep_at = text.find("sweep_stale_partials()", lock_at)
sys.exit(0 if lock_at != -1 and sweep_at > lock_at else 1)
PY

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -eq 0 ]]; then
    exit 0
else
    exit 1
fi
