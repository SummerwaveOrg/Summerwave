#!/bin/bash

# tree_reinstall_test.bash
# Can a tree package still be installed when the target directory already has
# content?
#
# Required scenario: an install was interrupted halfway (network drop, Ctrl+C)
# and left half a tree in bin/<name>@<version>/; the user installs again.
# Previously mw_install_tree just ran `mv source/* target/`, which fails with
# `Directory not empty` when a non-empty directory is already there, so the
# package could never be installed again without manually deleting the tree.
#
# Tests the real functions in surfboard/depsmanager.sh by extracting their
# bodies and sourcing them into a temporary script instead of running the whole
# installer (which needs an index, artifacts and the network). If the function
# body cannot be extracted the test fails -- otherwise a rename would make this
# test "pass" with no meaning.
#
# Fully offline.

# Pin the language so wave speaks English instead of following the developer locale.
set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8


TEST_DIR="/tmp/sw_tree_reinstall_test"
RESULTS="$TEST_DIR/results/tree_reinstall_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
DEPSMANAGER="$REPO_DIR/surfboard/depsmanager.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

section "Extract mw_install_tree and mw_assert_inside"
{
    echo '#!/bin/bash'
    # Reuse the script's own output-prefix definitions so the extracted functions
    # run in the same environment as they do in production.
    sed -n '/^[A-Z][A-Z_]*=.*\\033/p' "$DEPSMANAGER"
    sed -n '/^mw_assert_inside()/,/^}/p' "$DEPSMANAGER"
    sed -n '/^mw_install_tree()/,/^}/p' "$DEPSMANAGER"
} > "$WORK/funcs.sh"

# PREFIX is passed through the environment: mw_assert_inside reads ${MW_PREFIX},
# and functions sourced this way cannot see this script's local variables.
export MW_PREFIX="$WORK/base"

for name in mw_assert_inside mw_install_tree; do
    if grep -q "^$name()" "$WORK/funcs.sh"; then
        pass "extracted $name"
    else
        fail "could not extract $name -- depsmanager.sh changed shape and this test needs updating"
    fi
done

BASE="$WORK/base"
mkdir -p "$BASE/bin"

install_tree() {
    local source="$1" target="$2" bin_name="$3"
    ( export MW_PREFIX="$BASE"; source "$WORK/funcs.sh"; mw_install_tree "$source" "$target" "$bin_name" )
}

make_source() {
    local dir="$1"
    mkdir -p "$dir/bin" "$dir/share/git-core"
    printf '#!/bin/sh\necho tree\n' > "$dir/bin/tool"
    printf 'template\n' > "$dir/share/git-core/template"
}

section "Target does not exist: installs normally"
SRC="$WORK/src1"; TARGET="$BASE/bin/tool@1.0"
make_source "$SRC"
if install_tree "$SRC" "$TARGET" tool; then
    pass "fresh install succeeds"
else
    fail "fresh install failed"
fi
[ -f "$TARGET/bin/tool" ] && pass "bin/tool is in place" || fail "bin/tool is missing"
[ -f "$TARGET/share/git-core/template" ] && pass "share/ is in place" || fail "share/ is missing"

section "Half-installed leftover (non-empty directory with the same name): the required scenario"
mkdir -p "$TARGET/share/git-core" "$TARGET/libexec"
printf 'leftover\n' > "$TARGET/share/git-core/leftover"
SRC="$WORK/src2"; make_source "$SRC"
if OUT=$(install_tree "$SRC" "$TARGET" tool 2>&1); then
    pass "install succeeds even with a leftover in the target directory"
else
    fail "reinstall failed: $(printf '%s' "$OUT" | tail -2)"
fi
[ -f "$TARGET/bin/tool" ] && pass "bin/tool is in place after reinstall" || fail "bin/tool is missing after reinstall"
if [ -e "$TARGET/share/git-core/leftover" ]; then
    fail "the previous leftover is still in the tree"
else
    pass "the previous leftover was removed"
fi
if [ -d "$TARGET/libexec" ]; then
    fail "the previous libexec/ is still in the tree"
else
    pass "the previous extra directory is gone too"
fi

section "Out-of-prefix target is still refused"
SRC="$WORK/src3"; make_source "$SRC"
OUT=$(install_tree "$SRC" "$WORK/outside" tool 2>&1) || true
if printf '%s' "$OUT" | grep -q 'Refusing to write outside'; then
    pass "writes outside the prefix are still refused"
else
    fail "writing outside the prefix was not blocked: $(printf '%s' "$OUT" | tail -2)"
fi

section "Upstream wraps the tree in a wrapper directory: descend one level before installing"
# The artifact root of nvim is nvim-macos-arm64/{bin,lib}; without recognising
# the wrapper directory it is judged "a tree package without bin/nvim" --
# random-test used to fail on this in CI.
WRAPPED="$WORK/src4"; make_source "$WRAPPED/nvim-macos-arm64"
printf '@loader_path\n' > "$WRAPPED/_RELOCATED"
TARGET4="$BASE/bin/tool@2.0"
if install_tree "$WRAPPED" "$TARGET4" tool; then
    pass "the wrapped tree installs"
else
    fail "the wrapped tree does not install"
fi
[ -f "$TARGET4/bin/tool" ] && pass "bin/tool is in place after descending" || fail "bin/tool is missing after descending"
[ -d "$TARGET4/nvim-macos-arm64" ] && fail "the wrapper directory itself was moved into the install tree" \
    || pass "the wrapper directory is not left in the install tree"

section "A package with only lib/ must not be treated as a wrapper directory"
LIBSRC="$WORK/src5"; mkdir -p "$LIBSRC/lib"; printf 'x\n' > "$LIBSRC/lib/libfoo.dylib"
TARGET5="$BASE/bin/lib@1.0"
install_tree "$LIBSRC" "$TARGET5" lib >/dev/null 2>&1 || true
[ -f "$TARGET5/lib/libfoo.dylib" ] && pass "lib/ stays as it is (not flattened)" \
    || fail "lib/ was flattened as a wrapper directory"

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [ "$FAILED" -eq 0 ]; then
    log "All tree-reinstall checks passed"
    exit 0
else
    log "tree-reinstall checks failed"
    exit 1
fi
