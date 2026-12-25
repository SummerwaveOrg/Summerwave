#!/bin/bash

# fill_missing_artifacts_test.bash
# Offline regression for `scripts/fill_missing_artifacts.py`: only artifacts that
# really uploaded successfully are written back to the index.
#
# Why this is pinned: when a platform build/upload fails, the old implementation
# skipped the whole upload step but still wrote the built tsv back to the index
# -- a record pointing at a sha256 that was never uploaded. The client gets a
# 404 at download time while the index looks perfectly healthy.
#
# Fully offline: only pure functions and tsv filtering, no network, no gh.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"

TEST_DIR="/tmp/sw_fill_missing_artifacts"
RESULTS="$TEST_DIR/results/fill_missing_artifacts.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected $3, got $2)"; fi; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

TSV="$WORK/rows.tsv"
cat > "$TSV" <<'EOF'
pkg	alpha	1.0	arm64	alpha@1.0.macos-arm64.tar.bz2	aaaa
pkg	beta	2.0	arm64	beta@2.0.macos-arm64.tar.bz2	bbbb
pkg	alpha	1.0	amd64	alpha@1.0.linux-amd64.tar.bz2	cccc
EOF

section "Uploaded row filter"
RESULT="$("$PYTHON" - "$REPO_DIR/scripts" "$TSV" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
import fill_missing_artifacts as f

tsv = Path(sys.argv[2])
uploaded = {"alpha@1.0.macos-arm64.tar.bz2", "alpha@1.0.linux-amd64.tar.bz2"}
rows, skipped = f.filter_uploaded_rows(tsv, uploaded)
kept = sorted(row.split("\t")[1] + ":" + row.split("\t")[3] for row in rows)
print(len(rows), skipped, ",".join(kept))
PY
)"

check "only uploaded rows are kept" "$RESULT" "2 1 alpha:amd64,alpha:arm64"

echo
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ $FAILED -eq 0 ]] || exit 1
