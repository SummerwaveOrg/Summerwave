#!/bin/bash

# build_installer_test.bash
# Offline regression for `scripts/build_installer.py` -- how the release install.sh
# is generated.
#
# Why a dedicated test: the output is the file users actually execute. A mistake
# does not fail in CI, it explodes on someone's machine: a missing manifest line
# means a missing file after install (wave will not start); an extra line is an
# unfetchable path; a broken heredoc and the script does not even parse.
#
# Pins these:
#   1. generated file is syntactically valid (bash -n), every manifest line is
#      `<path> <0|1> <64-char hash>`
#   2. manifest line count matches the 4.7 files.txt (same "what gets installed")
#   3. the three runtime-generated files are not in the manifest
#      (lib/wave / lib/install.sh / lib/uninstall.sh)
#   4. executable bit comes from git mode, no longer guessed from the `.sh` suffix
#   5. an invalid version, or using the generated file as a template, fails hard
#
# Fully offline: local git repo only, no network.

set -eEuo pipefail
set -x

# Pin the language: wave switches to Chinese from locale / system preference, so
# English assertions would drift with the developer's system language (all red on
# a Chinese Mac). The language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
BUILD="$REPO_DIR/scripts/build_installer.py"
LEGACY="$REPO_DIR/scripts/build_update_commands.py"
PYTHON="${MACWAVE_PYTHON:-python3}"

TEST_DIR="/tmp/sw_build_installer"
RESULTS="$TEST_DIR/results/build_installer.log"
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
OUT="$WORK/install.sh"
VERSION="9.9.9@2026-11-27T0900Z"

section "Generate + syntax"

gen() { "$PYTHON" "$BUILD" --version "$1" --ref HEAD --out "$2" 2>&1; }
RC=0
OUTPUT="$(gen "$VERSION" "$OUT")" || RC=$?
check "exit code 0" "$RC" "0"
check "file generated" "$([[ -f "$OUT" ]] && echo present || echo gone)" "present"
/bin/bash -n "$OUT" 2>/dev/null && pass "bash -n passes (heredoc not broken)" || fail "bash -n failed"
check "shebang matches the template" \
    "$(head -1 "$OUT")" "$(head -1 "$REPO_DIR/lib/install.sh")"
grep -qE '^# =+$' < <(sed -n '2p' "$OUT") \
    && pass "manifest block follows the shebang" || fail "line 2 is not the manifest opening rule: $(sed -n '2p' "$OUT")"
check "has the signal variable" "$(grep -c '^MACWAVE_MANIFEST_VERSION=1$' "$OUT" || true)" "1"
check "version written into the script" "$(grep -c "^MACWAVE_VERSION=\"$VERSION\"\$" "$OUT" || true)" "1"
check "heredoc terminator appears once" "$(grep -c '^MANIFEST_EOF$' "$OUT" || true)" "1"

echo
section "Manifest contents"

# Manifest = the text between the two MANIFEST_EOF markers
sed -n "/<<'MANIFEST_EOF'/,/^MANIFEST_EOF$/p" "$OUT" | sed '1d;$d' > "$WORK/manifest.txt"
LINES="$(wc -l < "$WORK/manifest.txt" | tr -d ' ')"
check "each line is <path> <0|1> <sha256>" \
    "$(grep -cvE '^[^ ]+ [01] [0-9a-f]{64}$' "$WORK/manifest.txt" || true)" "0"

# Align with the 4.7 files.txt: the same "what gets installed" must not change just
# because the generator was replaced
"$PYTHON" "$LEGACY" --version 9.9.9 --ref HEAD --out "$WORK/legacy/update_commands.sh" \
    >/dev/null 2>&1 || true
check "line count matches files.txt" "$LINES" "$(wc -l < "$WORK/legacy/files.txt" | tr -d ' ')"
# Use shasum instead of md5: md5 only ships on macOS, on Linux it is md5sum; when
# neither exists the command returns empty and both sides are empty -- the assertion
# would silently turn green.
check "path set matches files.txt" \
    "$(cut -d' ' -f1 "$WORK/manifest.txt" | sort | shasum -a 256 | cut -d' ' -f1)" \
    "$(cut -d' ' -f1 "$WORK/legacy/files.txt" | sort | shasum -a 256 | cut -d' ' -f1)"

for skipped in lib/wave lib/install.sh lib/uninstall.sh; do
    check "$skipped not in the manifest" "$(grep -c "^$skipped " "$WORK/manifest.txt" || true)" "0"
done

echo
section "Executable bit comes from git mode, not the suffix"

# These .sh files are 100644 in the repo (invoked by Python with bash); the suffix
# heuristic would mark them 1
check "pkg/unarchive.sh marked 0 (not 755 in git)" \
    "$(awk '$1=="pkg/unarchive.sh"{print $2}' "$WORK/manifest.txt")" "0"
check "pkg/tagger.py marked 0" \
    "$(awk '$1=="pkg/tagger.py"{print $2}' "$WORK/manifest.txt")" "0"

echo
section "Reject bad input"

RC=0
"$PYTHON" "$BUILD" --version "not a version" --ref HEAD --out "$WORK/bad.sh" >/dev/null 2>&1 || RC=$?
check "invalid version -> exit code 1" "$RC" "1"
RC=0
"$PYTHON" "$BUILD" --version "1.2.3-dev.1" --ref HEAD --out "$WORK/bad2.sh" >/dev/null 2>&1 || RC=$?
check "unknown channel (1.2.3-dev.1) -> exit code 1" "$RC" "1"
RC=0
"$PYTHON" "$BUILD" --version "$VERSION" --ref "refs/tags/does-not-exist" \
    --out "$WORK/bad3.sh" >/dev/null 2>&1 || RC=$?
check "missing ref -> nonzero" "$([[ $RC -ne 0 ]] && echo nonzero || echo zero)" "nonzero"
RC=0
"$PYTHON" "$BUILD" --version "$VERSION" --ref HEAD --template "$OUT" \
    --out "$WORK/bad4.sh" >/dev/null 2>&1 || RC=$?
check "using generated output as template -> rejected (no double manifest)" "$RC" "1"

echo ""
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ $FAILED -eq 0 ]] || exit 1
