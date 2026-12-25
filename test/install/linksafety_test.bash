#!/bin/bash

# linksafety_test.bash
# Symlinks in artifacts: escaping targets must be refused, system-library
# locations must be allowed.
#
# Why it exists: archives only filter `../` in member *names*, not in link
# *targets*. Measured with Python 3.15's tarfile, filter='tar' happily extracts
# `x -> /etc/hosts`; only filter='data' refuses (but it also rejects valid links
# conda packages need); unzip and the tar CLI ignore targets too. So this line
# of defence has to be built here.
#
# Harm goes both ways: a link to a private file -> bundled programs read what
# they should not; a link to a path Summerwave will later write (transfer.sh
# relocation rewrite, .part -> mv, uninstall rm -rf) -> write or delete outside
# the tree as the user. Rules and rationale: SECURITY.md and TECHNICAL-GUIDE 7.5.1.
#
# The third section is the only part that runs the real install pipeline: drop
# an artifact with an escaping link into downloads/tmp and let
# mw_install_artifact run through it (verify -> extract -> check); require it
# to refuse and to leave no half-installed directory -- "it errored but the
# files already landed" is worse than no check at all.
#
# Fully offline.

# Pin the language so wave speaks English instead of following the developer locale.
set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8


TEST_DIR="/tmp/sw_linksafety_test"
RESULTS="$TEST_DIR/results/linksafety_test.log"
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
PYTHON=${PYTHON:-python3}
CHECKER="$REPO_DIR/config/configpaths.py"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Run one check, echo its output, and leave the exit code in RC.
run_check() {  # run_check <directory> [description]
    RC=0
    OUT=$("$PYTHON" "$CHECKER" --check-links "$1" "${2:-test}" 2>&1) || RC=$?
}

expect_rc() {  # expect_rc <description> <expected exit code>
    if [[ "$RC" -eq "$2" ]]; then
        pass "$1"
    else
        fail "$1 (expected rc=$2, got ${RC}) output: $(printf '%.200s' "$OUT")"
    fi
}

expect_names() {  # expect_names <description> <name that must appear...>
    local label="$1"; shift
    local missing=()
    for name in "$@"; do
        [[ "$OUT" == *"$name"* ]] || missing+=("$name")
    done
    if [[ ${#missing[@]} -eq 0 ]]; then
        pass "$label"
    else
        fail "${label} (not in output: ${missing[*]})"
    fi
}

section "Classification: six link shapes each go to the right place"

TREE="$WORK/tree"
mkdir -p "$TREE/lib" "$TREE/sub" "$TREE/keep"
touch "$TREE/lib/local.dylib"

ln -s ./local.dylib "$TREE/lib/ok_relative"            # relative and inside the tree
ln -s "$TREE/lib/local.dylib" "$TREE/lib/ok_absolute"  # absolute but inside the tree
ln -s ./does-not-exist "$TREE/lib/ok_dangling"         # dangling but inside: harmless
ln -s /usr/bin/php "$TREE/lib/ok_system"               # exempt: /usr/bin
ln -s /usr/lib/libSystem.B.dylib "$TREE/lib/ok_usrlib" # exempt: /usr/lib
ln -s /System/Library/Frameworks/AppKit.framework/AppKit "$TREE/lib/ok_framework"
ln -s /Library/Apple/usr/lib/libc++.1.dylib "$TREE/lib/ok_apple"

run_check "$TREE" "tree with only valid links"
expect_rc "all valid links (in-tree, dangling, system locations) are allowed" 0
[[ -z "$OUT" ]] && pass "nothing is printed when allowed" || fail "there should be no output when allowed: $(printf '%.120s' "$OUT")"

section "Add escaping links one by one"

ln -s /etc/hosts "$TREE/lib/bad_absolute"
run_check "$TREE" "test"
expect_rc "absolute path outside the tree -> refused" 1
expect_names "the error names the escaping entry" "bad_absolute" "/etc/hosts"

ln -s ../../../../etc/passwd "$TREE/lib/bad_relative"
run_check "$TREE" "test"
expect_rc "relative path climbing outside the tree -> refused" 1
expect_names "relative escape is reported too" "bad_relative"

ln -s /Users/someone/.ssh/id_rsa "$TREE/lib/bad_private"
run_check "$TREE" "test"
expect_rc "pointing at a private file -> refused" 1

ln -s ../../etc "$TREE/sub/bad_directory"
run_check "$TREE" "test"
expect_rc "a link to a directory outside the tree is refused too" 1
expect_names "directory links are reported too" "bad_directory"

ln -s ./nothing-here "$TREE/lib/bad_dangling_outside"
# Dangling but inside the tree -> not escaping; swap for a lexically outside one.
rm -f "$TREE/lib/bad_dangling_outside"
ln -s /opt/macwave-nope/x "$TREE/lib/bad_dangling_outside"
run_check "$TREE" "test"
expect_rc "dangling but pointing outside -> refused (resolve does not require the target to exist)" 1

# Subdirectories of exempt locations must be allowed too; do not match only a
# prefix string.
mkdir -p "$WORK/fake_usr/bin"
ln -s "$WORK/fake_usr/bin/tool" "$TREE/lib/ok_nested"
run_check "$TREE" "test"
if [[ "$RC" -eq 1 ]] && [[ "$OUT" == *"ok_nested"* ]]; then
    pass "exemptions match by path segment: \$WORK/fake_usr is not /usr"
else
    fail "the exemption was treated as a string prefix (fake_usr taken for /usr)"
fi
rm -f "$TREE/lib/ok_nested"

section "Hardlinks: another name for the inode outside the tree must be refused"
#
# A hardlink has no target path to inspect (is_symlink() is False); afterwards
# only one clue remains: st_nlink being larger than the number of paths in the
# tree holding that inode means another link exists outside. The consequence is
# the same as an escaping symlink: later writes (relocation, uninstall) act on
# the original outside the tree.
HARD="$WORK/hard"; mkdir -p "$HARD/lib"
printf 'same inode\n' > "$HARD/lib/a"
ln "$HARD/lib/a" "$HARD/lib/b"                 # two names inside the tree: valid
run_check "$HARD" "tree with only in-tree hardlinks"
expect_rc "in-tree hardlink (one inode, two names) is allowed" 0

printf 'outside\n' > "$WORK/outside.txt"
ln "$WORK/outside.txt" "$HARD/lib/c"           # the other name is outside the tree
run_check "$HARD" "test"
expect_rc "a hardlink whose other name is outside -> refused" 1
expect_names "the error names that hardlink" "lib/c"

section "Output paths are enough to locate the problem"

run_check "$TREE" "pkg@1.0"
expect_names "the description is carried into the error verbatim" "pkg@1.0"
expect_names "the error explains the consequence" "private files"
expect_names "the error lists the exemption list" "/usr/bin"
expect_names "the error gives a next step" "Report it to the index maintainer"

section "Real install funnel: refused and no half-installed tree"

BASE="$WORK/base"
mkdir -p "$BASE"/{bin,links,deps,downloads/tmp}
# Build the component directories from components.txt: depsmanager.sh calls
# config/configpaths.py for the link safety check, so a missing config/ yields
# "cannot check links" instead of "check passed".
for dir in $(sed -e 's/#.*//' "$REPO_DIR/scripts/components.txt"); do
    mkdir -p "$BASE/$dir"
    cp -R "$REPO_DIR/$dir"/*.py "$REPO_DIR/$dir"/*.sh "$BASE/$dir"/ 2>/dev/null || true
done

mkdir -p "$WORK/craft/lib"
ln -s /Users/someone/.ssh/id_rsa "$WORK/craft/lib/evil"
ln -s ./ok.dylib "$WORK/craft/lib/fine"
touch "$WORK/craft/lib/ok.dylib"
tar --no-xattrs -czf "$BASE/downloads/tmp/evil-1.0.tar.gz" -C "$WORK/craft" . 2>/dev/null
SHA=$(shasum -a 256 "$BASE/downloads/tmp/evil-1.0.tar.gz" | awk '{print $1}')

RC=0
OUT=$(cd "$BASE" && /bin/bash -c "
    source ./surfboard/depsmanager.sh
    mw_install_artifact \"evil
1.0
$SHA
$BASE/deps/evil/evil@1.0
$BASE
evil

evil-1.0.tar.gz\" '' 'tree'
" 2>&1) || RC=$?

if [[ "$RC" -ne 0 ]]; then
    pass "an artifact with an escaping link is refused (rc=${RC})"
else
    fail "an artifact with an escaping link somehow installed successfully"
fi
expect_names "the refusal reason appears in the output" "evil@1.0"
# The install must say what it is doing: the check itself is silent, and without
# a hint install jumps from "extraction succeeded" straight to an error, which
# looks like it hung.
expect_names "install prints a 'Running security checks' line" "Running security checks"
if [[ "$OUT" == *"Extraction successful"*"Running security checks"*"Error:"* ]]; then
    pass "the hint line comes after 'Extraction successful' and before the error"
else
    fail "the hint line is in the wrong place (should be after extraction, before the error)"
fi
if [[ -d "$BASE/deps/evil/evil@1.0" ]]; then
    fail "refused but left an install directory behind (half-installed)"
else
    pass "no install directory left behind after refusal"
fi
if [[ -n "$(ls -A "$BASE/downloads/tmp" | grep -v '^evil-1.0.tar.gz$' || true)" ]]; then
    fail "extraction temp directory was not cleaned: $(ls -A "$BASE/downloads/tmp" | tr '\n' ' ')"
else
    pass "extraction temp directory was cleaned"
fi

section "Bare binary: no links to check, but it still says something"
# In 4.2.0 the whole section was silent when installing yq: an extensionless
# artifact is not extracted, $extract_dir does not exist, and the check function
# returned at ! -d without even printing "Running security checks". The user
# saw "Extracting package..." jump straight to "Successfully installed" and
# assumed nothing was checked.
printf 'not-a-real-binary' > "$BASE/downloads/tmp/plainbin-1.0"
PSHA=$(shasum -a 256 "$BASE/downloads/tmp/plainbin-1.0" | awk '{print $1}')

RC=0
OUT=$(cd "$BASE" && /bin/bash -c "
    source ./surfboard/depsmanager.sh
    mw_install_artifact \"plainbin
1.0
$PSHA
$BASE/bin/plainbin@1.0
$BASE
plainbin

plainbin-1.0\" '' 'binary'
" 2>&1) || RC=$?

if [[ "$RC" -eq 0 ]]; then
    pass "bare binary installs successfully"
else
    fail "bare binary install failed (rc=${RC}): $(printf '%.200s' "$OUT")"
fi
expect_names "bare binary also announces the security checks" "Running security checks"
expect_names "and explains there are no links to check" "Single-file payload"

section "Legitimate artifacts still install (no false positives)"
mkdir -p "$WORK/craft2/lib"
ln -s ./ok.dylib "$WORK/craft2/lib/fine"
touch "$WORK/craft2/lib/ok.dylib"
ln -s /usr/lib/libSystem.B.dylib "$WORK/craft2/lib/system"
tar --no-xattrs -czf "$BASE/downloads/tmp/good-1.0.tar.gz" -C "$WORK/craft2" . 2>/dev/null
SHA2=$(shasum -a 256 "$BASE/downloads/tmp/good-1.0.tar.gz" | awk '{print $1}')

RC=0
OUT=$(cd "$BASE" && /bin/bash -c "
    source ./surfboard/depsmanager.sh
    mw_install_artifact \"good
1.0
$SHA2
$BASE/deps/good/good@1.0
$BASE
good

good-1.0.tar.gz\" '' 'tree'
" 2>&1) || RC=$?

if [[ "$RC" -eq 0 ]]; then
    pass "a legitimate artifact (with a system-location link) installs successfully"
else
    fail "a legitimate artifact was wrongly refused (rc=${RC}): $(printf '%.200s' "$OUT")"
fi
if [[ -L "$BASE/deps/good/good@1.0/lib/fine" && -L "$BASE/deps/good/good@1.0/lib/system" ]]; then
    pass "both legitimate links landed on disk"
else
    fail "legitimate links did not land on disk"
fi

section "The check points are not bypassed"
# A function written in the script but with its call site deleted is the most
# likely regression: all tests are green while the protection is gone.
if grep -q 'mw_assert_no_escaping_links "\$tree_dir"' "$REPO_DIR/surfboard/depsmanager.sh" \
   && grep -q 'mw_assert_no_escaping_links "\$extract_dir"' "$REPO_DIR/surfboard/depsmanager.sh"; then
    pass "both tree and binary shapes call the check"
else
    fail "the install flow is missing a call site (tree or binary)"
fi

if grep -q 'assert_links_inside' "$REPO_DIR/config/configpaths.py"; then
    pass "the rules are implemented in config/configpaths.py"
else
    fail "assert_links_inside not found"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -eq 0 ]]; then
    log "All link-safety tests passed"
    exit 0
fi
exit 1
