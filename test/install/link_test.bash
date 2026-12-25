#!/bin/bash

# link_test.bash
# Regression for unversioned symlinks:
#   auto-link after install -> runs without a version -> link / unlink / linkquery
#   -> link -a / unlink -a -> uninstalling the highest version falls back
#   -> uninstall --no-link does not fall back -> install --no-link creates no link
#   -> removing the last version deletes the link

# Pin the language so wave speaks English instead of following the developer locale.
set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8


TEST_DIR="/tmp/sw_link_test"
RESULTS="$TEST_DIR/results/link_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

WAVE_MARK="$(printf '\360\237\214\212')"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
WAVE_BIN="$REPO_DIR/lib/wave.py"

if [[ ! -f "$WAVE_BIN" ]]; then
    log "FAIL: wave.py not found at $WAVE_BIN"
    exit 1
fi

# Sandbox: this test really installs and uninstalls, so it must run in its own
# tree instead of touching a real installation.
SANDBOX_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/link_test.XXXXXX")"
sandbox_install_tree "$SANDBOX_ROOT"
PREFIX="$SANDBOX_BASE"
PAYLOAD_DIR="$PREFIX/Shore"
BIN_DIR="$PREFIX/bin"
SBIN_DIR="$PREFIX/sbin"

PKG="test_bin_no_ext"
VER="1.0"
UNV="$BIN_DIR/$PKG"

# check <description> <actual> <expected>
check() {
    if [[ "$2" == "$3" ]]; then
        pass "$1"
    else
        fail "$1 (expected '$3', got '$2')"
    fi
}

# check_contains <description> <actual> <expected substring>
check_contains() {
    if [[ "$2" == *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 (expected to contain '$3', got '$2')"
    fi
}

link_state() {
    if [[ -L "$1" ]]; then echo yes; else echo no; fi
}

unversioned_count() {
    ls "$BIN_DIR" 2>/dev/null | grep -v '@' | wc -l | tr -d ' ' || true
}

# Build an "already installed" package: bin/<name>@<version>/<name> plus the
# versioned symlink. Fully offline.
install_fake() {
    local version="$1"
    mkdir -p "$PAYLOAD_DIR/$PKG/$version"
    printf '#!/bin/sh\necho "Test Successful! (no-extension)"\n' > "$PAYLOAD_DIR/$PKG/$version/$PKG"
    chmod +x "$PAYLOAD_DIR/$PKG/$version/$PKG"
    ln -sfn "../Shore/$PKG/$version/$PKG" "$BIN_DIR/$PKG@$version"
}

# Build an "already installed" tree package: bin/<name>@<version>/bin/<name> plus
# the .is_a_tree marker. Its link target has one extra bin/ layer compared with a
# single-file package; the linker uses the marker to tell the two shapes apart.
install_fake_tree() {
    local version="$1"
    mkdir -p "$PAYLOAD_DIR/$PKG/$version/bin" "$PAYLOAD_DIR/$PKG/$version/share/templates"
    printf '#!/bin/sh\necho "Tree Successful!"\n' > "$PAYLOAD_DIR/$PKG/$version/bin/$PKG"
    chmod +x "$PAYLOAD_DIR/$PKG/$version/bin/$PKG"
    # A tree package has other commands besides the main one (dtc's fdtget,
    # testdisk's photorec, ...).
    printf '#!/bin/sh\necho "Tree Extra!"\n' > "$PAYLOAD_DIR/$PKG/$version/bin/$PKG-extra"
    chmod +x "$PAYLOAD_DIR/$PKG/$version/bin/$PKG-extra"
    : > "$PAYLOAD_DIR/$PKG/$version/.is_a_tree"
    # Installing creates one bin/<name>@<version> per executable in depsmanager.sh;
    # the ones besides the main command are the easiest to miss on uninstall --
    # reproduce them the same way here.
    ln -sfn "../Shore/$PKG/$version/bin/$PKG" "$BIN_DIR/$PKG@$version"
    ln -sfn "../Shore/$PKG/$version/bin/$PKG-extra" "$BIN_DIR/$PKG-extra@$version"
}

install_fake_sudo() {
    local version="$1"
    mkdir -p "$PAYLOAD_DIR/$PKG/$version/bin" "$SBIN_DIR"
    printf '#!/bin/sh\necho "Sudo Tool!"\n' > "$PAYLOAD_DIR/$PKG/$version/bin/$PKG"
    chmod +x "$PAYLOAD_DIR/$PKG/$version/bin/$PKG"
    : > "$PAYLOAD_DIR/$PKG/$version/.is_a_tree"
    : > "$PAYLOAD_DIR/$PKG/$version/.needs_sudo"
    ln -sfn "../Shore/$PKG/$version/bin/$PKG" "$SBIN_DIR/$PKG@$version"
}

cleanup() {
    rm -rf "${PAYLOAD_DIR:?}/${PKG:?}/${VER:?}" "$BIN_DIR/$PKG@2.0"
    rm -f "$BIN_DIR/$PKG@$VER" "$BIN_DIR/$PKG@2.0" "$UNV" "$BIN_DIR/$PKG-extra" \
        "$BIN_DIR/$PKG-extra@$VER" "$BIN_DIR/$PKG-extra@2.0" \
        "$SBIN_DIR/$PKG" "$SBIN_DIR/$PKG@4.0" "$SBIN_DIR/$PKG@$VER"
    # Remove the whole sandbox: this test runs in its own install tree now and
    # no longer touches the real installation.
    rm -rf "$SANDBOX_ROOT"
}

trap cleanup EXIT

# There used to be a `cleanup` call here: a leftover "clear last run" from when
# the test still ran in the real install tree. Now cleanup deletes the whole
# sandbox, so calling it right after creating the sandbox would tear the tree
# down and section 1 would fail with "No such file or directory". The sandbox
# is freshly created by mktemp and needs no pre-clean.

section "Create the unversioned link"
install_fake "$VER"
VERSIONED_LINK="$BIN_DIR/$PKG@$VER"
python3 "$WAVE_BIN" link "$PKG" </dev/null >/dev/null
check "after link, $UNV exists" "$(link_state "$UNV")" "yes"
check_contains "linkquery reports $PKG => $VER" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "$PKG => $VER"
RUN_OUTPUT=$("$UNV")
check "the unversioned link runs" "$([[ "$RUN_OUTPUT" == *"Test Successful! (no-extension)"* ]] && echo yes || echo no)" "yes"
check "the versioned link is unaffected" "$(link_state "$VERSIONED_LINK")" "yes"
# The versioned link may be missing (old install tree / deleted by hand):
# wave link must recreate it too.
rm -f "$VERSIONED_LINK"
python3 "$WAVE_BIN" link "$PKG" </dev/null >/dev/null
check "link recreates the versioned link" "$(link_state "$VERSIONED_LINK")" "yes"
check "the versioned link can be invoked directly" "$("$VERSIONED_LINK")" "Test Successful! (no-extension)"

section "unlink and link"
python3 "$WAVE_BIN" unlink "$PKG" >/dev/null
check "the link disappears after unlink" "$(link_state "$UNV")" "no"
python3 "$WAVE_BIN" link "$PKG" >/dev/null
check "the link comes back after link" "$(link_state "$UNV")" "yes"
check_contains "a repeat link does not change the target" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "$PKG => $VER"

section "-a / --all"
VERSIONED_BEFORE=$(ls "$BIN_DIR" | grep -c '@' || true)
python3 "$WAVE_BIN" unlink -a >/dev/null
check "unlink -a clears unversioned links" "$(unversioned_count)" "0"
check "unlink -a leaves versioned links alone" "$(ls "$BIN_DIR" | grep -c '@' || true)" "$VERSIONED_BEFORE"
# bin/wave is the client entry point (-> ../lib/wave), not a package link;
# unlink -a must not delete it.
ln -sfn ../lib/wave "$BIN_DIR/wave"
python3 "$WAVE_BIN" unlink -a >/dev/null
check "unlink -a does not delete bin/wave" "$(link_state "$BIN_DIR/wave")" "yes"
rm -f "$BIN_DIR/wave"
python3 "$WAVE_BIN" link -a >/dev/null
check_contains "link -a still points to $PKG => $VER" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "$PKG => $VER"
check "link -a leaves versioned links alone" "$(ls "$BIN_DIR" | grep -c '@' || true)" "$VERSIONED_BEFORE"

# Build a higher version of the same package (so the test does not depend on
# infosource actually having 2.0).
make_v2() {
    install_fake 2.0
}

section "Uninstalling the highest version falls back automatically"
make_v2
python3 "$WAVE_BIN" link "$PKG@2.0" >/dev/null
check_contains "linked to the highest version 2.0" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "$PKG => 2.0"
python3 "$WAVE_BIN" uninstall "$PKG@2.0" >/dev/null
check_contains "after uninstalling 2.0 it falls back to $VER" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "$PKG => $VER"

section "uninstall --no-link does not leave a broken link"
make_v2
python3 "$WAVE_BIN" link "$PKG@2.0" >/dev/null

# Deleting exactly the version the link points to must error and delete nothing.
set +e
python3 "$WAVE_BIN" uninstall "$PKG@2.0" --no-link >/dev/null 2>&1
UNLINK_EXIT=$?
set -e
check "uninstalling the linked version is refused" "$UNLINK_EXIT" "1"
check "the refused version is still there" "$([[ -d "$PAYLOAD_DIR/$PKG/2.0" ]] && echo yes || echo no)" "yes"
check_contains "the refused link is intact" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "$PKG => 2.0"

# Deleting a version the link does not point to is allowed; the link keeps
# pointing at 2.0.
python3 "$WAVE_BIN" uninstall "$PKG@$VER" --no-link >/dev/null
check_contains "--no-link still points to 2.0" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "$PKG => 2.0"

section "The installer accepts --no-link (offline)"
# Use a quoted heredoc, not `-c "..."`: the Python ("--no-link", "--unlink")
# would be treated by the shell as A"B"C", with quotes eaten before reaching
# Python -- it would actually run (--no-link, --unlink) and raise NameError,
# making the assertion always empty. Shellcheck's SC2140 catches this (CI runs
# with -S warning, which is a hard failure).
FLAG_CHECK=$(cd "$PREFIX" && MACWAVE_COMPONENT_NAMES="$(components)" python3 - <<'PYCODE'
import os
import sys
sys.path[:0] = os.environ['MACWAVE_COMPONENT_NAMES'].split()
import pkginstaller as p
# Both the canonical name and the new name are accepted; the old --unlink is an alias.
ok = all(f in p.ALLOWED_FLAGS for f in ("--no-link", "--unlink"))
ok = ok and '--no-link' in p.parse_flags('wave install test_bin_zip@1.0 --no-link')
ok = ok and '--unlink' in p.parse_flags('wave install test_bin_zip@1.0 --unlink')
print('yes' if ok else 'no')
PYCODE
)
check "6.1 --no-link is a valid install option (the old --unlink is accepted too)" "$FLAG_CHECK" "yes"

# "auto-link after install / install --no-link creates no link" needs a real
# download, so those assertions live in test/install/format_test.bash, which
# also does real installs.

# Rebuild an "installed" 2.0 for the next section.
make_v2
python3 "$WAVE_BIN" link "$PKG@2.0" </dev/null >/dev/null

section "Removing the last version removes the link"
python3 "$WAVE_BIN" uninstall "$PKG@2.0" >/dev/null
check "no version left to point to, so the link was deleted" "$(link_state "$UNV")" "no"

set +e
python3 "$WAVE_BIN" linkquery "$PKG" >/dev/null 2>&1
QUERY_EXIT=$?
set -e
check "linkquery exits 1 when not linked" "$QUERY_EXIT" "1"

section "Dangling links are detected"
# Offline: build a fake "installed version" and link it, then delete the
# directory so the link dangles.
mkdir -p "$PAYLOAD_DIR/$PKG/$VER"
ln -sfn "../Shore/$PKG/$VER/$PKG" "$BIN_DIR/$PKG@$VER"
python3 "$WAVE_BIN" link "$PKG" >/dev/null
check_contains "8.1 the link is created normally first" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "$PKG => $VER"
rm -rf "${PAYLOAD_DIR:?}/${PKG:?}/${VER:?}"
set +e
DANGLE_OUT=$(python3 "$WAVE_BIN" linkquery "$PKG" 2>&1)
DANGLE_EXIT=$?
set -e
check "8.2 a dangling link exits 1" "$DANGLE_EXIT" "1"
check "8.3 it reports that the target version is not installed" "$([[ "$DANGLE_OUT" == *"is not installed"* ]] && echo yes || echo no)" "yes"
# The dangling package directory is gone, so it is not in "installed package
# names" -- an -a that only walks package names would miss it.
set +e
ALL_DANGLE=$(python3 "$WAVE_BIN" linkquery -a 2>&1)
ALL_DANGLE_EXIT=$?
set -e
check "8.4 linkquery -a also finds the dangling link" \
    "$([[ "$ALL_DANGLE" == *"$PKG"*"is not installed"* ]] && echo yes || echo no)" "yes"
check "8.5 -a exits 1 when there is a dangling link" "$ALL_DANGLE_EXIT" "1"
python3 "$WAVE_BIN" unlink "$PKG" >/dev/null
check "8.6 unlink clears the dangling link" "$(link_state "$UNV")" "no"

section "Tree packages (.is_a_tree)"
install_fake_tree "$VER"
python3 "$WAVE_BIN" link "$PKG" >/dev/null
check_contains "9.1 linkquery reports $PKG => $VER" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "$PKG => $VER"
check "9.2 the link points at the executable under bin/" \
    "$(readlink "$UNV")" "../Shore/$PKG/$VER/bin/$PKG"
RUN_OUTPUT=$("$UNV")
check "9.3 the unversioned link runs" "$([[ "$RUN_OUTPUT" == *"Tree Successful!"* ]] && echo yes || echo no)" "yes"
check "9.4 the install directory is still bin/<name>@<version>" "$([[ -d "$PAYLOAD_DIR/$PKG/$VER" ]] && echo yes || echo no)" "yes"
EXTRA_UNV="$BIN_DIR/$PKG-extra"
check "9.5 the other commands got unversioned links too" "$(link_state "$EXTRA_UNV")" "yes"
check "9.6 the other command's link points into the same package's bin/" \
    "$(readlink "$EXTRA_UNV")" "../Shore/$PKG/$VER/bin/$PKG-extra"
check "9.7 the other command runs" "$("$EXTRA_UNV")" "Tree Extra!"
# This was reverted once: an extra command is not a package, so looking for
# {name}@{version} in bin/ by its name never finds anything, and -a on every
# machine with a tree package printed "is not linked" and exited 1.
check_contains "9.8 an extra command is answered by package name" \
    "$(python3 "$WAVE_BIN" linkquery "$PKG-extra")" "$PKG-extra => $PKG@$VER"
set +e
TREE_ALL=$(python3 "$WAVE_BIN" linkquery -a 2>&1)
TREE_ALL_EXIT=$?
set -e
check "9.9 linkquery -a does not misreport extra commands of tree packages" \
    "$([[ "$TREE_ALL" == *"(not linked)"* ]] && echo yes || echo no)" "no"
# With many packages -a prints two columns; the padding between name and
# version depends on the longest name -- so search in two parts: a line has both
# the name and the version, without counting the spaces in between.
check "9.10 linkquery -a includes ${PKG} => ${VER}" \
    "$(printf '%s\n' "$TREE_ALL" | grep -F "${PKG}" | grep -qF "=> ${VER}" && echo yes || echo no)" "yes"
check "9.11 -a exits 0 when everything is fine" "$TREE_ALL_EXIT" "0"
python3 "$WAVE_BIN" unlink "$PKG" >/dev/null
check "9.12 after unlink the main command link is gone" "$(link_state "$UNV")" "no"
check "9.13 after unlink the other command link is gone too" "$(link_state "$EXTRA_UNV")" "no"
check "9.13b unlink leaves versioned links alone" "$(link_state "$BIN_DIR/$PKG@$VER")" "yes"
check "9.13c the extra command's versioned link is still there" "$(link_state "$BIN_DIR/$PKG-extra@$VER")" "yes"
# Uninstall must remove them too. Only deleting "link name == package name"
# leaves dead links: the command becomes command not found, and `linkquery -a`
# reports it as an orphan (that is how random_test found it).
install_fake_tree "$VER"
python3 "$WAVE_BIN" link "$PKG" >/dev/null
check "9.14 after reinstalling, the extra command link is there" "$(link_state "$EXTRA_UNV")" "yes"
# --raw is the complete link table for scripts: one name@version per line,
# including extra commands, excluding unlinked packages.
RAW_OUT=$(python3 "$WAVE_BIN" linkquery --raw)
check "9.14b --raw includes ${PKG}@${VER}" \
    "$(printf '%s\n' "$RAW_OUT" | grep -qxF "${PKG}@${VER}" && echo yes || echo no)" "yes"
check "9.14c --raw includes the extra command" \
    "$(printf '%s\n' "$RAW_OUT" | grep -qxF "${PKG}-extra@${VER}" && echo yes || echo no)" "yes"
check "9.14d --raw carries no wave emoji" "$(printf '%s\n' "$RAW_OUT" | LC_ALL=C grep -c "$WAVE_MARK" || true)" "0"
python3 "$WAVE_BIN" uninstall "$PKG@$VER" >/dev/null 2>&1 || true
check "9.15 after uninstall the extra command link is gone too" "$(link_state "$EXTRA_UNV")" "no"
# The versioned set (bin/<name>@<version>) must be removed too. When they only
# covered the main command, random_test's "bin/ has no leftovers" went red on
# machines that had installed dtc / git.
check "9.16 after uninstall the extra command's versioned link is gone too" \
    "$(link_state "$BIN_DIR/$PKG-extra@$VER")" "no"
check "9.17 the main command's versioned link is gone too" "$(link_state "$BIN_DIR/$PKG@$VER")" "no"

section "relink: only adds newly appearing commands in the tree"
# Typical source is `pip install black`: scripts are written to
# Shore/<package>/<version>/bin/, while PATH only has <root>/bin -- without
# relinking the command is installed but cannot be found.
install_fake_tree "3.0"
python3 "$WAVE_BIN" link "$PKG@3.0" </dev/null >/dev/null
check "10.1 after link the main command has a link" "$(link_state "$BIN_DIR/$PKG")" "yes"

# Simulate pip writing another script into the tree: it did not exist at install time.
printf '#!/bin/sh\necho "New Tool!"\n' > "$PAYLOAD_DIR/$PKG/3.0/bin/$PKG-new"
chmod +x "$PAYLOAD_DIR/$PKG/3.0/bin/$PKG-new"
check "10.2 the new command has no link at first" "$(link_state "$BIN_DIR/$PKG-new")" "no"

RE_OUT=$(python3 "$WAVE_BIN" relink "$PKG" </dev/null)
check "10.3 after relink the new command has a link" "$(link_state "$BIN_DIR/$PKG-new")" "yes"
check "10.3b relink also adds a versioned link for the new command" "$(link_state "$BIN_DIR/$PKG-new@3.0")" "yes"
check "10.4 relink reports which command was added" \
    "$(printf '%s\n' "$RE_OUT" | grep -c "$PKG-new")" "1"

# Only fill gaps: existing links must not be touched (otherwise a user's
# wave unlink would be undone).
python3 "$WAVE_BIN" unlink "$PKG" </dev/null >/dev/null
RE_OUT=$(python3 "$WAVE_BIN" relink "$PKG" </dev/null)
check "10.5 an unlinked main command is not revived by relink" "$(link_state "$BIN_DIR/$PKG")" "no"
check "10.6 but unlinked commands in the same tree are still added" "$(link_state "$BIN_DIR/$PKG-new")" "yes"
# Run again: this time there is really nothing left to add.
RE_OUT=$(python3 "$WAVE_BIN" relink "$PKG" </dev/null)
check "10.7 says so plainly when there is nothing to relink" \
    "$(printf '%s\n' "$RE_OUT" | grep -c "Nothing to relink")" "1"

rm -f "$BIN_DIR/$PKG-new" "$BIN_DIR/$PKG-new@3.0"
rm -rf "${PAYLOAD_DIR:?}/${PKG:?}/3.0"

section "sudo packages link into sbin/"
# Simulate the old layout: 3.9 is still a normal package linked in bin/; 4.0
# declares sudo, so relinking must remove the old bare link.
mkdir -p "$PAYLOAD_DIR/$PKG/3.9/bin"
printf '#!/bin/sh\necho "Old Tool!"\n' > "$PAYLOAD_DIR/$PKG/3.9/bin/$PKG"
chmod +x "$PAYLOAD_DIR/$PKG/3.9/bin/$PKG"
ln -sfn "../Shore/$PKG/3.9/bin/$PKG" "$BIN_DIR/$PKG@3.9"
ln -sfn "../Shore/$PKG/3.9/bin/$PKG" "$BIN_DIR/$PKG"
install_fake_sudo "4.0"
python3 "$WAVE_BIN" link "$PKG@4.0" </dev/null >/dev/null
check "11.0 the old bare bin/ link is removed" "$(link_state "$BIN_DIR/$PKG")" "no"
check "11.1 the sudo package's main link is in sbin/" "$(link_state "$SBIN_DIR/$PKG")" "yes"
check "11.2 the sudo package is no longer in bin/" "$(link_state "$BIN_DIR/$PKG")" "no"
check_contains "11.3 linkquery still shows the version" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "$PKG => 4.0"
python3 "$WAVE_BIN" unlink "$PKG" </dev/null >/dev/null
check "11.4 unlink removes the sbin/ link" "$(link_state "$SBIN_DIR/$PKG")" "no"
check "11.4b unlink leaves versioned links alone" "$(link_state "$SBIN_DIR/$PKG@4.0")" "yes"
python3 "$WAVE_BIN" link "$PKG" </dev/null >/dev/null
check "11.5 link recreates it in sbin/" "$(link_state "$SBIN_DIR/$PKG")" "yes"
rm -rf "${PAYLOAD_DIR:?}/${PKG:?}/4.0" "${PAYLOAD_DIR:?}/${PKG:?}/3.9"
rm -f "$SBIN_DIR/$PKG" "$SBIN_DIR/$PKG@4.0" "$BIN_DIR/$PKG@3.9"

section "After an upgrade, links to old extra commands are removed"
# The real symptom of python3 3.15.2 -> 3.15.3: pyinstaller / pygmentize that
# pip had installed in the old bin/ no longer exist in the new version, yet the
# unversioned link still pointed at the deleted old directory (doctor reported
# dead links).
TREE="tree_swap"
mkdir -p "$PAYLOAD_DIR/$TREE/5.0/bin"
printf '#!/bin/sh\necho main5\n' > "$PAYLOAD_DIR/$TREE/5.0/bin/$TREE"
printf '#!/bin/sh\necho extra5\n' > "$PAYLOAD_DIR/$TREE/5.0/bin/$TREE-extra"
chmod +x "$PAYLOAD_DIR/$TREE/5.0/bin/$TREE" "$PAYLOAD_DIR/$TREE/5.0/bin/$TREE-extra"
: > "$PAYLOAD_DIR/$TREE/5.0/.is_a_tree"
ln -sfn "../Shore/$TREE/5.0/bin/$TREE" "$BIN_DIR/$TREE@5.0"
ln -sfn "../Shore/$TREE/5.0/bin/$TREE-extra" "$BIN_DIR/$TREE-extra@5.0"
python3 "$WAVE_BIN" link "$TREE" </dev/null >/dev/null
check "12.0 the old extra command has a link" "$(link_state "$BIN_DIR/$TREE-extra")" "yes"

mkdir -p "$PAYLOAD_DIR/$TREE/5.1/bin"
printf '#!/bin/sh\necho main51\n' > "$PAYLOAD_DIR/$TREE/5.1/bin/$TREE"
chmod +x "$PAYLOAD_DIR/$TREE/5.1/bin/$TREE"
: > "$PAYLOAD_DIR/$TREE/5.1/.is_a_tree"
rm -rf "${PAYLOAD_DIR:?}/${TREE:?}/5.0"
python3 "$WAVE_BIN" link "$TREE" </dev/null >/dev/null
check "12.1 the main command now points to 5.1" \
    "$(readlink "$BIN_DIR/$TREE")" "../Shore/$TREE/5.1/bin/$TREE"
check "12.2 the extra command link no longer provided by the new version is removed" "$(link_state "$BIN_DIR/$TREE-extra")" "no"
check "12.3 the old version's leftover versioned link is removed too" "$(link_state "$BIN_DIR/$TREE-extra@5.0")" "no"

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -gt 0 ]]; then
    exit 1
fi

exit 0
