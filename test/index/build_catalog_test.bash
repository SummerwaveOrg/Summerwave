#!/bin/bash

# build_catalog_test.bash
# Offline regression for the `catalog.json` generator.
#
# Why this test matters: this file is the only index entry point for the client
# and the GUI. Errors there do not raise -- they just drop a field from
# `wave info`, a package from the GUI Browse page, or make the client re-download
# the whole index whenever the index changes (non-reproducible -> ETag fails).
#
# Covers four things:
#   1. shape: packages / versions / meta / deps arrays are correct;
#   2. filtering: versions without an artifact in the mirror must not be listed
#      (listing them means a 404 at download time);
#   3. reproducibility: two runs over the same index are byte-identical (even
#      when only generated_at differs);
#   4. --check: index changes must be reported, unchanged index must pass quietly.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"
GEN="$REPO_DIR/scripts/build_catalog.py"

TEST_DIR="/tmp/sw_build_catalog"
RESULTS="$TEST_DIR/results/build_catalog.log"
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

INDEX="$WORK/index"
MIRROR="$WORK/mirror"

# Two packages: foo has two platforms and two versions (one without an artifact
# in the mirror), bar only has metadata.
mkdir -p "$INDEX/foo" "$INDEX/bar" "$MIRROR/bottle/foo" "$MIRROR/deps/bar"
cat > "$INDEX/foo/_foo@common" <<'EOF'
kind: "pkg"
des: "Foo - a tool for testing"
hom: "https://example.invalid/foo"
lic: "MIT"
aut: "Nobody"
bin_name: "foo"
EOF
cat > "$INDEX/foo/_foo@1.0.macos-arm64" <<'EOF'
sha256: "1111111111111111111111111111111111111111111111111111111111111111"
file: "foo@1.0.macos-arm64.tar.bz2"
url: "https://example.invalid/foo-1.0.tar.gz"
min_os: "14.0"
relocated: "loader_path"
install: "tree"
EOF
cat > "$INDEX/foo/_foo@1.1.macos-arm64" <<'EOF'
sha256: "2222222222222222222222222222222222222222222222222222222222222222"
file: "foo@1.1.macos-arm64.tar.bz2"
url: "https://example.invalid/foo-1.1.tar.gz"
deps: "gmp@6.3.0"
      "openssl@3.6.5"
EOF
# The record exists but the mirror has no matching artifact -- must not enter catalog
cat > "$INDEX/foo/_foo@1.2.macos-arm64" <<'EOF'
sha256: "3333333333333333333333333333333333333333333333333333333333333333"
file: "foo@1.2.macos-arm64.tar.bz2"
url: "https://example.invalid/foo-1.2.tar.gz"
EOF
cat > "$INDEX/bar/_bar@common" <<'EOF'
kind: "deps"
des: "Bar - a library"
hom: "https://example.invalid/bar"
lic: "BSD-2-Clause"
aut: "Nobody"
EOF
cat > "$INDEX/bar/_bar@1.0.macos-arm64" <<'EOF'
sha256: "4444444444444444444444444444444444444444444444444444444444444444"
file: "bar@1.0.macos-arm64.tar.bz2"
url: "https://example.invalid/bar-1.0.tar.gz"
EOF
: > "$MIRROR/bottle/foo/foo@1.0.macos-arm64.tar.bz2"
: > "$MIRROR/bottle/foo/foo@1.1.macos-arm64.tar.bz2"
: > "$MIRROR/deps/bar/bar@1.0.macos-arm64.tar.bz2"

section "Generated shape"
RC=0
OUT="$("$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" \
        --out "$WORK/catalog.json" --generated-at "2026-12-03T00:00:00Z" 2>&1)" || RC=$?
check "generation succeeds (exit 0)" "$RC" "0"
[[ -f "$WORK/catalog.json" ]] && pass "wrote catalog.json" || fail "no catalog.json"
[[ -f "$WORK/catalog.sha256" ]] && pass "wrote catalog.sha256" || fail "no catalog.sha256"

probe() {  # probe <expression>
    "$PYTHON" - "$WORK/catalog.json" <<PYEOF
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
pkgs = doc["packages"]
$1
PYEOF
}

check "package count = 2"            "$(probe 'print(len(pkgs))')" "2"
check "versions without an artifact in the mirror are dropped" "$(probe 'print(sorted(pkgs["foo"]["versions"]))')" "['1.0.macos-arm64', '1.1.macos-arm64']"
check "meta carries the description" "$(probe 'print(pkgs["foo"]["meta"]["des"])')" "Foo - a tool for testing"
check "deps parsed into an array"    "$(probe 'print(pkgs["foo"]["versions"]["1.1.macos-arm64"]["deps"])')" "['gmp@6.3.0', 'openssl@3.6.5']"
check "latest is the highest version" "$(probe 'print(pkgs["foo"]["latest"])')" "1.1"
check "kind marks dependencies"      "$(probe 'print(pkgs["bar"]["versions"]["1.0.macos-arm64"]["kind"])')" "deps"
check "record fields are kept verbatim" "$(probe 'print(pkgs["foo"]["versions"]["1.0.macos-arm64"]["min_os"])')" "14.0"

section "Reproducible"
"$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" --out "$WORK/a.json" \
    --generated-at "2026-12-03T00:00:00Z" >/dev/null 2>&1 || true
"$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" --out "$WORK/b.json" \
    --generated-at "2026-12-03T00:00:00Z" >/dev/null 2>&1 || true
if cmp -s "$WORK/a.json" "$WORK/b.json"; then
    pass "two runs are byte-identical"
else
    fail "two runs differ -- ETag breaks and the client re-downloads every time"
fi

section "--check"
RC=0
CHECK_OUT="$("$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" \
             --out "$WORK/a.json" --check 2>&1)" || RC=$?
check "--check returns 0 for an unchanged index" "$RC" "0"
printf '%s' "$CHECK_OUT" | grep -q "up to date" && pass "--check reports up to date" || fail "--check did not report up to date: $CHECK_OUT"

cat > "$INDEX/foo/_foo@1.3.macos-arm64" <<'EOF'
sha256: "5555555555555555555555555555555555555555555555555555555555555555"
file: "foo@1.3.macos-arm64.tar.bz2"
url: "https://example.invalid/foo-1.3.tar.gz"
EOF
: > "$MIRROR/bottle/foo/foo@1.3.macos-arm64.tar.bz2"
RC=0
CHECK_OUT="$("$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" \
             --out "$WORK/a.json" --check 2>&1)" || RC=$?
check "--check returns 1 for a stale file" "$RC" "1"
printf '%s' "$CHECK_OUT" | grep -q "changed: foo" && pass "--check names the changed package" || fail "--check did not say which package changed: $CHECK_OUT"

section "No partially written output"
# Generation writes a temp file and renames it: no .tmp should be left behind
"$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" --out "$WORK/c.json" >/dev/null 2>&1 || true
leftover=$(find "$WORK" -name "*.tmp" | wc -l | tr -d ' ')
check "no leftover .tmp" "$leftover" "0"

echo
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ "$FAILED" -eq 0 ]] || exit 1
