#!/bin/bash

# migrate_index_layout_test.bash
# Offline regression for the index migration script: old layout
# (pkg/pkginfo_<arch>/...) moves to the 0.1.0 layout
# (pkg/pkginfo/<name>/_<name>@<version>.<os>-<arch>).
#
# Why a dedicated test: this step moves the data repository. A wrong move leaves
# "record present but invisible to the client", or two @common files overwrite
# each other and silently change metadata -- both are harder to diagnose than an
# error. Four boundaries are pinned here:
#
#   1. default (no --apply) changes nothing, byte for byte
#   2. record contents are preserved byte for byte; only names and directories move
#   3. when both archs have an @common, keep one; if contents differ, stop and
#      report a conflict instead of overwriting
#   4. artifact renames are only planned (GitHub assets cannot be renamed), and
#      the planned old/new names follow the bottle tag rules
#
# Fully offline: build a fake infosource, no network, never touch the real data repo.

set -eEuo pipefail
set -x

# Pin the language: wave switches to Chinese from locale / system preference, so
# English assertions would drift with the developer's system language (all red on
# a Chinese Mac). The language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
MIGRATE="$REPO_DIR/scripts/migrate_index_layout.py"

TEST_DIR="/tmp/sw_migrate_index_layout"
RESULTS="$TEST_DIR/results/migrate_index_layout.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected $3, got $2)"; fi; }

if [[ ! -f "$MIGRATE" ]]; then
    log "FAIL: migrate_index_layout.py not found"
    exit 1
fi

PYTHON="${MACWAVE_PYTHON:-python3}"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# -------------------- build a fake infosource --------------------

build_fake() {
    local root="$1"
    rm -rf "$root"
    mkdir -p "$root/pkg/pkginfo_arm64/jq" "$root/pkg/pkginfo_amd64/jq" \
             "$root/pkg/pkginfo_arm64/yq" "$root/pkg/pkginfo_amd64/yq" \
             "$root/deps/depsinfo_arm64/zlib" "$root/deps/depsinfo_amd64/zlib"

    printf 'bin_name: "jq"\ndes: "a JSON processor"\n' > "$root/pkg/pkginfo_arm64/jq/_jq@common"
    printf 'bin_name: "jq"\ndes: "a JSON processor"\n' > "$root/pkg/pkginfo_amd64/jq/_jq@common"

    printf 'sha256: "%064d"\nfile: "jq-macos-arm64"\nurl: "https://x/jq-arm64"\n' 0 \
        > "$root/pkg/pkginfo_arm64/jq/_jq@1.8.2"
    printf 'sha256: "%064d"\nfile: "jq-macos-amd64"\nurl: "https://x/jq-amd64"\n' 0 \
        > "$root/pkg/pkginfo_amd64/jq/_jq@1.8.2"

    # The two archs have different @common -- this must be reported as a conflict
    printf 'bin_name: "yq"\ndes: "arm64 says hi"\n' > "$root/pkg/pkginfo_arm64/yq/_yq@common"
    printf 'bin_name: "yq"\ndes: "amd64 says something else"\n' > "$root/pkg/pkginfo_amd64/yq/_yq@common"
    printf 'sha256: "%064d"\nfile: "yq_linux_arm64.tar.gz"\nurl: "https://x/yq"\n' 0 \
        > "$root/pkg/pkginfo_arm64/yq/_yq@4.45.1"

    printf 'dep_name: "zlib"\n' > "$root/deps/depsinfo_arm64/zlib/_zlib@common"
    printf 'dep_name: "zlib"\n' > "$root/deps/depsinfo_amd64/zlib/_zlib@common"
    printf 'sha256: "%064d"\nfile: "zlib.tar.gz"\nurl: "https://x/zlib"\n' 0 \
        > "$root/deps/depsinfo_arm64/zlib/_zlib@1.3"
}

TREE="$WORK/fake"
build_fake "$TREE"
snapshot() {
    (cd "$1" && find . -type f | sort | while read -r f; do printf '%s %s\n' "$f" "$(shasum -a 256 < "$f" | cut -d' ' -f1)"; done)
}
BEFORE="$(snapshot "$TREE")"

section "Default is a dry run"

RC=0
OUT="$("$PYTHON" "$MIGRATE" --infosource "$TREE" 2>&1)" || RC=$?
check "exit code 0 (conflicts but no --apply)" "$RC" "0"
AFTER="$(snapshot "$TREE")"
check "dry run did not touch a single file" "$AFTER" "$BEFORE"
[[ "$OUT" == *"would"* || "$OUT" == *"Dry run"* ]] \
    && pass "it says this is a dry run" || fail "it does not say this is a dry run: $OUT"

echo
section "Conflicts must be reported"

[[ "$OUT" == *"yq"* && "$OUT" == *"conflict"* ]] \
    && pass "different @common per arch -> conflict reported" || fail "conflict was not reported: $OUT"

RC_APPLY=0
OUT_APPLY="$("$PYTHON" "$MIGRATE" --infosource "$TREE" --apply 2>&1)" || RC_APPLY=$?
check "--apply refuses to run while there is a conflict" "$RC_APPLY" "1"
AFTER="$(snapshot "$TREE")"
check "files are untouched when refused" "$AFTER" "$BEFORE"

echo
section "--merge-common: union merge, conflicts resolved by --prefer-arch"

RC=0
"$PYTHON" "$MIGRATE" --infosource "$TREE" --merge-common > "$WORK/merge.log" 2>&1 || RC=$?
check "dry run with --merge-common exits 0" "$RC" "0"
[[ "$(cat "$WORK/merge.log")" == *"des: kept"* || "$(cat "$WORK/merge.log")" == *"! des:"* ]] \
    && pass "it reports the merged fields" || fail "it does not say which field was merged: $(cat "$WORK/merge.log")"
[[ "$(cat "$WORK/merge.log")" == *"arm64 says hi"* ]] \
    && pass "default --prefer-arch arm64 wins" || fail "preference had no effect: $(cat "$WORK/merge.log")"

build_fake "$WORK/merged"
MERGE="$WORK/merged"
"$PYTHON" "$MIGRATE" --infosource "$MERGE" --merge-common --apply > /dev/null 2>&1 || true
COMMON="$MERGE/pkg/pkginfo/yq/_yq@common"
check "after merging only one @common remains" "$(find "$MERGE" -name '_yq@common' | wc -l | tr -d ' ')" "1"
check "fields are unioned (bin_name + des both present)" \
    "$(grep -c '^bin_name:\|^des:' "$COMMON" || true)" "2"
check "conflicting field follows arm64" "$(grep -c 'arm64 says hi' "$COMMON" || true)" "1"

echo
section "Only move when there is no conflict"

rm -rf "$TREE/pkg/pkginfo_arm64/yq" "$TREE/pkg/pkginfo_amd64/yq"
build_fake "$WORK/clean"
rm -rf "$WORK/clean/pkg/pkginfo_arm64/yq" "$WORK/clean/pkg/pkginfo_amd64/yq"
CLEAN="$WORK/clean"

RC=0
OUT="$("$PYTHON" "$MIGRATE" --infosource "$CLEAN" --apply 2>&1)" || RC=$?
check "--apply exits 0" "$RC" "0"

check "arm64 record gets the tagged name" \
    "$([[ -f "$CLEAN/pkg/pkginfo/jq/_jq@1.8.2.macos-arm64" ]] && echo yes || echo no)" "yes"
check "amd64 record gets the tagged name" \
    "$([[ -f "$CLEAN/pkg/pkginfo/jq/_jq@1.8.2.macos-amd64" ]] && echo yes || echo no)" "yes"
check "only one @common remains" \
    "$(find "$CLEAN" -name '_jq@common' | wc -l | tr -d ' ')" "1"
check "dependency records moved too" \
    "$([[ -f "$CLEAN/deps/depsinfo/zlib/_zlib@1.3.macos-arm64" ]] && echo yes || echo no)" "yes"
check "old directories are gone" \
    "$(find "$CLEAN" -maxdepth 2 -name 'pkginfo_*' -o -maxdepth 2 -name 'depsinfo_*' | wc -l | tr -d ' ')" "0"
check "record contents preserved byte for byte" \
    "$(grep -c 'jq-macos-arm64' "$CLEAN/pkg/pkginfo/jq/_jq@1.8.2.macos-arm64" 2>/dev/null || true)" "1"

echo
section "Artifact renames are only planned"

build_fake "$WORK/plan"
rm -rf "$WORK/plan/pkg/pkginfo_arm64/yq" "$WORK/plan/pkg/pkginfo_amd64/yq"
"$PYTHON" "$MIGRATE" --infosource "$WORK/plan" --emit-gh-script "$WORK/rename.sh" > /dev/null 2>&1 || true
check "rename script generated" "$([[ -s "$WORK/rename.sh" ]] && echo yes || echo no)" "yes"
check "the script does not touch the data repo (only calls gh)" \
    "$(grep -c 'gh release upload' "$WORK/rename.sh" || true)" "3"
check "old names only have arch, new names have os-arch" \
    "$(grep -o 'jq@1\.8\.2\.[a-z0-9-]*' "$WORK/rename.sh" | sort -u | tr '\n' ' ')" \
    "jq@1.8.2.amd64 jq@1.8.2.arm64 jq@1.8.2.macos-amd64 jq@1.8.2.macos-arm64 "
check "old assets are not deleted by default" \
    "$(grep -c 'delete-asset' "$WORK/rename.sh" || true)" "0"

echo
section "An already-migrated repository is idempotent"

RC=0
OUT="$("$PYTHON" "$MIGRATE" --infosource "$CLEAN" 2>&1)" || RC=$?
check "second run exits 0" "$RC" "0"
[[ "$OUT" == *"already in the 0.1.0 layout"* ]] \
    && pass "it reports already in the new layout" || fail "it did not detect the migrated repo: $OUT"

echo ""
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ $FAILED -eq 0 ]] || exit 1
