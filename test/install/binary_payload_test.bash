#!/bin/bash

# binary_payload_test.bash
# How to pick "which file is the executable" from a single-file artifact.
#
# Required scene (a user actually hit this on 2026-12-03):
#   `wave install trollrestore` printed
#       Warning: No file named 'trollrestore' found, using the first one.
#   After installing, running `trollrestore` reported
#       `line 1: @loader_path: command not found` -- what got installed was the
#   13-byte _RELOCATED marker left behind by repackaging, not the 51 MB binary.
#   The same artifact also showed a second pitfall: upstream calls it
#   TrollRestore while the index says trollrestore.
#
# Tests the real functions in surfboard/depsmanager.sh directly: the function
# bodies are extracted and sourced into a temporary script, without running the
# whole installer (which would need an index, artifacts and network). If the
# function bodies cannot be extracted, that is a failure -- otherwise a rename
# would make this test "pass" meaninglessly.
#
# Fully offline.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_binary_payload_test"
RESULTS="$TEST_DIR/results/binary_payload_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
DEPSMANAGER="$REPO_DIR/surfboard/depsmanager.sh"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/binary_payload_test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

section "Extract mw_looks_like_program and mw_extract_binary"
{
    echo '#!/bin/bash'
    sed -n '/^mw_looks_like_program()/,/^}/p' "$DEPSMANAGER"
    sed -n '/^mw_extract_binary()/,/^}/p' "$DEPSMANAGER"
} > "$WORK/funcs.sh"

for name in mw_looks_like_program mw_extract_binary; do
    if grep -q "^$name()" "$WORK/funcs.sh"; then
        pass "extracted $name"
    else
        fail "could not extract $name -- the shape of the functions in depsmanager.sh changed and this test needs updating"
    fi
done

# The extracted function bodies reference the colour variables defined at the
# top of depsmanager.sh. They are left undefined (and the subshell below runs
# with set +u), so no ANSI escapes are ever produced.

# The extraction script's positional arguments match pkg/unarchive.sh: $1 is the
# archive, $2 is where to extract it.
cat > "$WORK/unzip.sh" <<'UNZIP'
#!/bin/bash
tar -xf "$1" -C "$2"
UNZIP

# Run in a subshell: the function does `exit 1` internally, which would take
# the test itself down if called directly. Output is split in two: stdout is the
# chosen path (that is how production calls it, via $(...)), stderr is the
# messages. Both are kept for assertions.
extract() {
    local archive="$1" bin_name="$2"
    local dir="$WORK/x.$RANDOM$RANDOM"
    local errfile="$WORK/err"
    set +x
    RC=0
    OUT=$( ( set +eu; source "$WORK/funcs.sh"; mw_extract_binary "$archive" "$dir" "$WORK/unzip.sh" "$bin_name" ) 2>"$errfile" ) || RC=$?
    ERR=$(cat "$errfile")
    set -x
}

# Build a tar.bz2: put the given "member:kind" entries in order; kind program
# writes a Mach-O magic, the rest are plain text. tar member order is the
# packing order -- exactly the order the old "use the first one" path tripped on.
make_archive() {
    local archive="$1"; shift
    local stage="$WORK/stage.$RANDOM$RANDOM"
    mkdir -p "$stage"
    local spec name kind
    for spec in "$@"; do
        name="${spec%%:*}"
        kind="${spec##*:}"
        if [[ "$kind" == "program" ]]; then
            printf '\xcf\xfa\xed\xfe\x07\x00\x00\x01' > "$stage/$name"
        elif [[ "$kind" == "script" ]]; then
            printf '#!/bin/sh\necho hi\n' > "$stage/$name"
        else
            printf '@loader_path\n' > "$stage/$name"
        fi
    done
    tar -cjf "$archive" -C "$stage" .
}

section "Same-name file: use it directly, without a word"
make_archive "$WORK/a1.tbz2" "tool:program" "README:junk"
extract "$WORK/a1.tbz2" tool
if [[ "$RC" -eq 0 && "$(basename "$OUT")" == "tool" ]]; then
    pass "picked the same-name file"
else
    fail "did not pick the same-name file (rc=$RC, out=${OUT})"
fi
if [[ -z "$ERR" ]]; then
    pass "no extra message"
else
    fail "there should be no message: ${ERR}"
fi

section "The trollrestore scene: case-only difference plus a _RELOCATED"
# This is the real regression from that day. In the old code, _RELOCATED also
# counted as "a file", so the path fell to "no same-name file, use the first
# one" -- and the first one was that 13-byte @loader_path line.
make_archive "$WORK/a2.tbz2" "TrollRestore:program" "_RELOCATED:junk"
extract "$WORK/a2.tbz2" trollrestore
if [[ "$RC" -eq 0 && "$(basename "$OUT")" == "TrollRestore" ]]; then
    pass "picked TrollRestore (a case-only difference is recognized)"
else
    fail "did not pick TrollRestore (rc=$RC, out=${OUT})"
fi
if [[ -z "$ERR" ]]; then
    pass "the marker file is excluded from candidates, no false 'multiple files'"
else
    fail "there should be no message: ${ERR}"
fi
if grep -q '@loader_path' "$OUT" 2>/dev/null; then
    fail "it still installed the marker file"
else
    pass "it installed the program itself, not the marker"
fi

section "Single candidate with a completely different name: use it, but warn"
make_archive "$WORK/a3.tbz2" "jq-macos-arm64:program" "_RELOCATED:junk"
extract "$WORK/a3.tbz2" jq
if [[ "$RC" -eq 0 && "$(basename "$OUT")" == "jq-macos-arm64" ]]; then
    pass "the only candidate is used"
else
    fail "the only candidate was not used (rc=$RC, out=${OUT})"
fi
if printf '%s' "$ERR" | grep -q "using jq-macos-arm64"; then
    pass "the message says which file was used"
else
    fail "the message does not say which file was used: ${ERR}"
fi

section "Among several candidates exactly one looks like a program: pick it"
make_archive "$WORK/a4.tbz2" "LICENSE:junk" "bin-x86_64:program" "README.md:junk"
extract "$WORK/a4.tbz2" binx
if [[ "$RC" -eq 0 && "$(basename "$OUT")" == "bin-x86_64" ]]; then
    pass "skipped LICENSE / README and picked the program"
else
    fail "did not pick the program (rc=$RC, out=${OUT})"
fi

section "A script counts as a program (shebang)"
make_archive "$WORK/a5.tbz2" "NOTES:junk" "wrapper:script"
extract "$WORK/a5.tbz2" wrapper-bin
if [[ "$RC" -eq 0 && "$(basename "$OUT")" == "wrapper" ]]; then
    pass "a script with a shebang is recognized"
else
    fail "a script with a shebang was not recognized (rc=$RC, out=${OUT})"
fi

section "Two look like programs and neither name matches: error rather than guessing"
make_archive "$WORK/a6.tbz2" "one:program" "two:program"
extract "$WORK/a6.tbz2" wanted
if [[ "$RC" -ne 0 ]]; then
    pass "install failed (exit ${RC})"
else
    fail "it actually installed something: $OUT"
fi
if printf '%s' "$ERR" | grep -q "Cannot tell which file is 'wanted'"; then
    pass "the message says 'cannot tell which file is wanted'"
else
    fail "the error does not say why: ${ERR}"
fi
if printf '%s' "$ERR" | grep -q "one" && printf '%s' "$ERR" | grep -q "two"; then
    pass "it lists the candidates"
else
    fail "it did not list the candidates: ${ERR}"
fi

section "Only marker files left: error, never install a marker"
make_archive "$WORK/a7.tbz2" "_RELOCATED:junk" ".DS_Store:junk"
extract "$WORK/a7.tbz2" something
if [[ "$RC" -ne 0 ]]; then
    pass "install failed (exit ${RC})"
else
    fail "it installed a marker file as the program: $OUT"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -eq 0 ]]; then
    log "All binary payload checks passed"
    exit 0
else
    log "Binary payload checks failed"
    exit 1
fi
