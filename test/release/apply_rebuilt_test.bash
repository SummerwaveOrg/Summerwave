#!/bin/bash

# apply_rebuilt_test.bash
# Offline regression for `scripts/apply_rebuilt_records.py`: write rebuilt
# file / sha256 values back to the index.
#
# Why a dedicated test: rebuilding necessarily changes bytes, so the sha256 in
# the index goes stale immediately. A mismatch between "upload assets" and
# "write back the index" means users get bytes that fail verification and see
# "install failed halfway", while the index itself looks perfectly healthy --
# only a tool reconciling both sides can find such drift.
#
# Four things pinned:
#   1. default only reports, writes nothing
#   2. file / sha256 / relocated are updated, all other fields (deps, min_os)
#      preserved verbatim
#   3. install shape is decided by the archive's real shape: bin/ -> tree;
#      single file -> drop the install field
#   4. dependency records do not touch install (the deps installer always uses
#      tree, nobody reads that field)
#
# Fully offline: fake SeaLane, fake tsv, real tar.bz2.

set -eEuo pipefail
set -x

# Pin the language: wave switches to Chinese from locale / system preference, so
# English assertions would drift with the developer's system language (all red on
# a Chinese Mac). The language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
APPLY="$REPO_DIR/scripts/apply_rebuilt_records.py"
PYTHON="${MACWAVE_PYTHON:-python3}"

TEST_DIR="/tmp/sw_apply_rebuilt"
RESULTS="$TEST_DIR/results/apply_rebuilt.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected $3, got $2)"; fi; }

# Artifact tag and arch follow the host: index record names are `<version>.<os>-<arch>`,
# hard-coding macos-arm64 would give a Linux runner records the tool can find but
# the test looks for a different one.
# shellcheck source=./testlib.sh
source "$REPO_DIR/scripts/testlib.sh"
TAG="$(host_bottle_tag)"
ARCH="$(host_arch)"

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

INFO="$WORK/infosource"
PRE="$WORK/prebuilt"
mkdir -p "$INFO/tree-pkg" "$INFO/single" \
         "$INFO/zlib" "$PRE"

# Build three archives: a whole tree (with bin/), a single file (one file at root),
# and a dependency tree
mkdir -p "$WORK/stage/bin"
printf '#!/bin/sh\nexit 0\n' > "$WORK/stage/bin/tree-pkg"
tar cjf "$PRE/tree-pkg@1.0.$TAG.tar.bz2" -C "$WORK/stage" bin
printf '#!/bin/sh\nexit 0\n' > "$WORK/onefile"
tar cjf "$PRE/single@2.0.$TAG.tar.bz2" -C "$WORK" onefile
mkdir -p "$WORK/dstage/lib"
printf 'x' > "$WORK/dstage/lib/libz.dylib"
tar cjf "$PRE/zlib@1.3.$TAG.tar.bz2" -C "$WORK/dstage" lib

# Records: deliberately old file/sha256, plus other fields that must be preserved
printf 'kind: "pkg"\nbin_name: "tree-pkg"\ndes: "tree"\n' > "$INFO/tree-pkg/_tree-pkg@common"
printf 'sha256: "%064d"\nfile: "old"\nurl: "https://x/y"\nmin_os: "15.0"\ndeps: "zlib@1.3"\n' 0 \
    > "$INFO/tree-pkg/_tree-pkg@1.0.$TAG"
printf 'sha256: "%064d"\nfile: "old"\ninstall: "tree"\n' 0 \
    > "$INFO/single/_single@2.0.$TAG"
printf 'sha256: "%064d"\nfile: "old"\n' 0 > "$INFO/zlib/_zlib@1.3.$TAG"

sha_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
TSV="$WORK/rows.tsv"
{
    printf 'kind\tname\tversion\tarch\tfile\tsha256\n'
    printf 'pkg\ttree-pkg\t1.0\t%s\ttree-pkg@1.0.%s.tar.bz2\t%s\n' "$ARCH" "$TAG" "$(sha_of "$PRE/tree-pkg@1.0.$TAG.tar.bz2")"
    printf 'pkg\tsingle\t2.0\t%s\tsingle@2.0.%s.tar.bz2\t%s\n' "$ARCH" "$TAG" "$(sha_of "$PRE/single@2.0.$TAG.tar.bz2")"
    printf 'deps\tzlib\t1.3\t%s\tzlib@1.3.%s.tar.bz2\t%s\n' "$ARCH" "$TAG" "$(sha_of "$PRE/zlib@1.3.$TAG.tar.bz2")"
} > "$TSV"

snapshot() {
    (cd "$1" && find . -type f | sort | while read -r f; do printf '%s %s\n' "$f" "$(shasum -a 256 < "$f" | cut -d' ' -f1)"; done)
}
BEFORE="$(snapshot "$INFO")"

section "Report only by default"
RC=0
OUT="$("$PYTHON" "$APPLY" --tsv "$TSV" --prebuilt "$PRE" --infosource "$INFO" 2>&1)" || RC=$?
check "exit code 0" "$RC" "0"
AFTER="$(snapshot "$INFO")"
check "not a single byte was written" "$AFTER" "$BEFORE"
[[ "$OUT" == *"would update 3"* ]] && pass "reported 3 pending updates" || fail "wrong count: $OUT"

echo
section "--apply writes back, other fields preserved"
"$PYTHON" "$APPLY" --tsv "$TSV" --prebuilt "$PRE" --infosource "$INFO" --apply > /dev/null 2>&1 || true

REC="$INFO/tree-pkg/_tree-pkg@1.0.$TAG"
check "file is replaced with the new artifact name" "$(grep -c "^file: \"tree-pkg@1.0.$TAG.tar.bz2\"" "$REC" || true)" "1"
check "sha256 is replaced with the real value" \
    "$(grep -c "^sha256: \"$(sha_of "$PRE/tree-pkg@1.0.$TAG.tar.bz2")\"" "$REC" || true)" "1"
check "relocated is added" "$(grep -c '^relocated: "loader_path"' "$REC" || true)" "1"
check "min_os preserved verbatim" "$(grep -c '^min_os: "15.0"' "$REC" || true)" "1"
check "deps edge preserved verbatim" "$(grep -c '^deps: "zlib@1.3"' "$REC" || true)" "1"
check "url preserved verbatim" "$(grep -c '^url: "https://x/y"' "$REC" || true)" "1"

echo
section "Install shape decided by archive shape"
check "package with bin/ -> install: tree" "$(grep -c '^install: "tree"' "$REC" || true)" "1"
SINGLE="$INFO/single/_single@2.0.$TAG"
check "single-file package -> install field dropped" "$(grep -c '^install:' "$SINGLE" || true)" "0"
DEP="$INFO/zlib/_zlib@1.3.$TAG"
check "dependency record gets no install field" "$(grep -c '^install:' "$DEP" || true)" "0"
check "dependency record's sha256 is still updated" \
    "$(grep -c "^sha256: \"$(sha_of "$PRE/zlib@1.3.$TAG.tar.bz2")\"" "$DEP" || true)" "1"

echo
section "Idempotent + reconciliation"
OUT="$("$PYTHON" "$APPLY" --tsv "$TSV" --prebuilt "$PRE" --infosource "$INFO" --apply 2>&1 || true)"
[[ "$OUT" == *"already current 3"* ]] && pass "a second run reports all already current" || fail "not idempotent: $OUT"

# A sha mismatch must be reported (a typical upload/write-back drift symptom)
printf 'kind\tname\tversion\tarch\tfile\tsha256\npkg\ttree-pkg\t1.0\t%s\ttree-pkg@1.0.%s.tar.bz2\t%s\n' \
    "$ARCH" "$TAG" "$(printf 'b%.0s' {1..64})" > "$WORK/bad.tsv"
RC=0
OUT="$("$PYTHON" "$APPLY" --tsv "$WORK/bad.tsv" --prebuilt "$PRE" --infosource "$INFO" 2>&1)" || RC=$?
check "exit code 1 on sha mismatch" "$RC" "1"
[[ "$OUT" == *"does not match the tsv"* ]] && pass "it names the sha256 mismatch" || fail "it did not explain why: $OUT"

echo
section "Two platforms on the same arch: both records updated"
# Artifact names are `<name>@<version>.<os>-<arch>.tar.bz2`: the same arch has both
# macos and linux variants. The old rows key was (kind, name, version, arch), missing
# os -- the two overwrote each other, later writing won, and the other half never
# updated (worse, it could write the wrong platform's file/sha256 into the record).
DUO="$WORK/duo"
mkdir -p "$DUO/infosource/duopkg" "$DUO/prebuilt"
for t in macos linux; do
    printf '#!/bin/sh\nexit 0\n' > "$WORK/duo-$t"
    tar cjf "$DUO/prebuilt/duopkg@2.0.$t-$ARCH.tar.bz2" -C "$WORK" "duo-$t"
    printf 'sha256: "%064d"\nfile: "old"\n' 0 \
        > "$DUO/infosource/duopkg/_duopkg@2.0.$t-$ARCH"
done
printf 'kind: "pkg"\nbin_name: "duopkg"\n' > "$DUO/infosource/duopkg/_duopkg@common"
{
    printf 'kind\tname\tversion\tarch\tfile\tsha256\n'
    for t in macos linux; do
        printf 'pkg\tduopkg\t2.0\t%s\tduopkg@2.0.%s-%s.tar.bz2\t%s\n' \
            "$ARCH" "$t" "$ARCH" \
            "$(sha_of "$DUO/prebuilt/duopkg@2.0.$t-$ARCH.tar.bz2")"
    done
} > "$DUO/rows.tsv"
"$PYTHON" "$APPLY" --tsv "$DUO/rows.tsv" --prebuilt "$DUO/prebuilt" --infosource "$DUO/infosource" --apply > /dev/null 2>&1 || true
for t in macos linux; do
    rec="$DUO/infosource/duopkg/_duopkg@2.0.$t-$ARCH"
    check "$t record names its own platform's artifact" \
        "$(grep -c "^file: \"duopkg@2.0.$t-$ARCH.tar.bz2\"" "$rec" || true)" "1"
    check "$t record has its own sha256" \
        "$(grep -c "^sha256: \"$(sha_of "$DUO/prebuilt/duopkg@2.0.$t-$ARCH.tar.bz2")\"" "$rec" || true)" "1"
done

echo ""
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ $FAILED -eq 0 ]] || exit 1
