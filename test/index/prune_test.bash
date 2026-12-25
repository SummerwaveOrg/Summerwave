#!/bin/bash

# prune_test.bash
# Declarative convergence for `install.sh`: files that are not in the manifest but
# sit in a manifest-managed directory must be deleted.
#
# Why a dedicated test: `sync_tree` only overwrites and adds, never deletes. When
# upgrading to a version whose file set shrinks (module renamed, file split,
# directory moved), old files stay behind -- an old module left in lib/ means two
# copies of the same code, and a sys.path change runs the old code. Such failures
# show up as "upgrade succeeded but had no effect", much harder to diagnose than
# a failed install.
#
# Boundaries are pinned too: only delete files inside manifest-managed
# directories, never touch Shore/ (installed packages), var/ (state), venv/,
# python/, downloads/.
#
# Fully offline: only the two functions are extracted from install.sh; no install,
# no network.

set -eEuo pipefail
set -x

# Pin the language: wave switches to Chinese from locale / system preference, so
# English assertions would drift with the developer's system language (all red on
# a Chinese Mac). The language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
INSTALL_SH="$REPO_DIR/lib/install.sh"

TEST_DIR="/tmp/sw_prune"
RESULTS="$TEST_DIR/results/prune.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

if [[ ! -f "$INSTALL_SH" ]]; then
    log "FAIL: install.sh not found at $INSTALL_SH"
    exit 1
fi

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# Only extract prune_tree and the directory allow-list; running install.sh at top
# level would start a real install.
extract() {
    sed -n "/^$1() {/,/^}/p" "$INSTALL_SH"
}
PRUNE_BODY="$(extract prune_tree || true)"
ROOTS_LINE="$(grep -m1 '^MANAGED_ROOTS=' "$INSTALL_SH" || true)"

if [[ -z "$PRUNE_BODY" || -z "$ROOTS_LINE" ]]; then
    log "FAIL: could not extract prune_tree / MANAGED_ROOTS from install.sh"
    exit 1
fi

# Build a tree plus a manifest, run prune_tree, then report what was deleted.
run_prune() {
    local tree="$1" manifest="$2" dry="$3"
    DRY="$dry" PREFIX="$tree" MANIFEST_TMP="$manifest" /bin/bash -c '
        PREFIX="$PREFIX"; MANIFEST_TMP="$MANIFEST_TMP"
        mw_say() { printf "%s\n" "$1"; }
        mw_plan() { printf "%s\n" "$1"; }
        # Per-line manifest output is --verbose (mw_detail) in install.sh; treat it
        # as --verbose here too, otherwise the "dry run says what it would remove"
        # assertion is swallowed by the output layering.
        mw_detail() { printf "%s\n" "$1"; }
        mw_dry_run() { [[ "$DRY" == "1" ]]; }
        install_failure_notice() { printf "FAILURE-NOTICE\n"; }
        '"$ROOTS_LINE"'
        '"$PRUNE_BODY"'
        prune_tree
    ' _ 2>&1
}

DRY=0

# -------------------- files outside the manifest are removed --------------------

section "Files outside the manifest are removed"

TREE="$WORK/t1"; mkdir -p "$TREE"/{lib,cli,net}
printf 'keep\n'  > "$TREE/lib/keep.py"
printf 'stale\n' > "$TREE/lib/stale.py"
printf 'gone\n'  > "$TREE/cli/removed.py"
MANIFEST="$WORK/m1"
printf 'lib/keep.py 0 %s\n' "$(printf keep | shasum -a 256 | cut -d' ' -f1)" > "$MANIFEST"

OUT="$(run_prune "$TREE" "$MANIFEST" 0)"
if [[ ! -e "$TREE/lib/stale.py" && ! -e "$TREE/cli/removed.py" ]]; then
    pass "files outside the manifest are removed (lib/stale.py, cli/removed.py)"
else
    fail "files outside the manifest still exist: $(ls "$TREE/lib" "$TREE/cli" 2>/dev/null | tr '\n' ' ')"
fi
if [[ -f "$TREE/lib/keep.py" ]]; then
    pass "files in the manifest are kept"
else
    fail "a file in the manifest was deleted by mistake"
fi
if [[ "$OUT" == *"Removed 2 file"* ]]; then
    pass "the count is correct (2)"
else
    fail "wrong count: $OUT"
fi

# -------------------- never cross the boundary --------------------

section "Never cross the boundary"

TREE="$WORK/t2"
mkdir -p "$TREE"/{lib,Shore/jq/1.0,var,venv/bin,python/3.14/bin,downloads/tmp}
printf 'x\n' > "$TREE/lib/old.py"
printf 'pkg\n' > "$TREE/Shore/jq/1.0/jq"
printf "MACWAVE_VERSION='1'\n" > "$TREE/var/config.sh"
printf 'py\n' > "$TREE/venv/bin/python3"
printf 'py\n' > "$TREE/python/3.14/bin/python3"
printf 'part\n' > "$TREE/downloads/tmp/x.partial"
MANIFEST="$WORK/m2"; : > "$MANIFEST"

OUT="$(run_prune "$TREE" "$MANIFEST" 0)"
if [[ ! -e "$TREE/lib/old.py" ]]; then
    pass "extra files in a manifest-managed directory are deleted"
else
    fail "extra files under lib/ were not deleted"
fi
if [[ -f "$TREE/Shore/jq/1.0/jq" ]]; then
    pass "Shore/ (installed packages) is untouched"
else
    fail "prune deleted an installed package -- this would destroy the user's software"
fi
if [[ -f "$TREE/var/config.sh" && -f "$TREE/venv/bin/python3" \
      && -f "$TREE/python/3.14/bin/python3" && -f "$TREE/downloads/tmp/x.partial" ]]; then
    pass "var/, venv/, python/ and downloads/ are untouched"
else
    fail "prune crossed the boundary and deleted state or runtime directories"
fi

# -------------------- rename: the old directory is removed entirely --------------------
#
# This is what prune actually solves: after lib/ is renamed to core/, lib/ is no
# longer in the new manifest and cannot be derived from it; only the hard-coded
# allow-list can remove it.

section "Rename: the old directory is removed entirely"

TREE="$WORK/t3"
mkdir -p "$TREE"/{lib,core}
printf 'old\n' > "$TREE/lib/help.py"
printf 'new\n' > "$TREE/core/help.py"
MANIFEST="$WORK/m3"; printf 'core/help.py 0 -\n' > "$MANIFEST"
OUT="$(run_prune "$TREE" "$MANIFEST" 0)"
if [[ ! -e "$TREE/lib/help.py" && -f "$TREE/core/help.py" ]]; then
    pass "rename case: old directory files are removed, new directory kept"
else
    fail "rename case did not converge cleanly"
fi

# -------------------- --dry-run deletes nothing --------------------

section "--dry-run deletes nothing"

TREE="$WORK/t4"; mkdir -p "$TREE/lib"
printf 'stale\n' > "$TREE/lib/stale.py"
MANIFEST="$WORK/m4"; : > "$MANIFEST"
OUT="$(run_prune "$TREE" "$MANIFEST" 1)"
if [[ -f "$TREE/lib/stale.py" ]]; then
    pass "--dry-run does not delete files"
else
    fail "--dry-run deleted a file"
fi
if [[ "$OUT" == *"would remove lib/stale.py"* ]]; then
    pass "--dry-run says what it would remove"
else
    fail "--dry-run reported nothing: $OUT"
fi

# -------------------- escaped spaces in the manifest --------------------

section "Escaped spaces in the manifest"

TREE="$WORK/t5"; mkdir -p "$TREE/lib"
printf 'a\n' > "$TREE/lib/a b.py"
MANIFEST="$WORK/m5"; printf 'lib/a\\ b.py 0 -\n' > "$MANIFEST"
OUT="$(run_prune "$TREE" "$MANIFEST" 0)"
if [[ -f "$TREE/lib/a b.py" ]]; then
    pass "escaped spaces in the manifest are restored, file is not deleted"
else
    fail "a file with a space was deleted by mistake"
fi

echo
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ "$FAILED" -eq 0 ]] || exit 1
