#!/bin/bash

# shared_tree_test.bash
# Shared-tree permission contract for install.sh: the tree is group-writable
# (775/2775 + admin group) so any admin in the group can use it without sudo.
# Files created at runtime may be owned by another account, and chmod by a
# non-owner is EPERM even when the mode is already correct. install.sh must
# therefore skip chmod when the mode matches (state file, launcher); and when
# the session still lacks the group, the hint must name the real fix when
# lingering keeps the old credentials across logins.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_shared_tree_test"
RESULTS="$TEST_DIR/results/shared_tree_test.log"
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
INSTALL_SH="$REPO_DIR/lib/install.sh"

# shellcheck source=../../scripts/testlib.sh
source "$REPO_DIR/scripts/testlib.sh"

if [[ ! -f "$INSTALL_SH" ]]; then
    log "FAIL: install.sh not found at $INSTALL_SH"
    exit 1
fi

WORK=$(mktemp -d)
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

HOST_OS="$(host_os)"
export HOST_OS

# Extract one shell function from install.sh. Plain sed (`/^name()/,/^}$/p`)
# breaks on write_launcher: its heredoc body contains lines starting with "}".
extract_function() {
    local name="$1"
    awk -v start="$name()" '
        !in_fn && index($0, start " {") == 1 { in_fn = 1 }
        in_fn {
            if ($0 ~ /<<.LAUNCHER.$/) heredoc = 1
            print
            if (heredoc && $0 == "LAUNCHER") { heredoc = 0; next }
            if (!heredoc && $0 == "}") exit
        }
    ' "$INSTALL_SH"
}

perm_of() {
    if stat -c %A "$1" >/dev/null 2>&1; then
        stat -c %A "$1"
    else
        stat -f %Sp "$1"
    fi
}

cat > "$WORK/stubs.sh" <<'STUBS'
mw_platform() { echo "$HOST_OS"; }
mw_dry_run() { return 1; }
mw_plan() { printf 'PLAN %s\n' "$*"; }
mw_mktemp() { mktemp "${TMPDIR:-/tmp}/$1.XXXXXX"; }
run_cmd() { printf 'RUN %s\n' "$*"; "$@"; }
STUBS

{
    cat "$WORK/stubs.sh"
    extract_function file_mode_is
    extract_function ensure_file_mode
} > "$WORK/functions.sh"

section "ensure_file_mode skips chmod when the mode already matches"

MODE_ROOT="$WORK/mode"
mkdir -p "$MODE_ROOT"
PROBE="$MODE_ROOT/probe"
printf 'x\n' > "$PROBE"
chmod 755 "$PROBE"
out=$(/bin/bash -c 'source "$1"; ensure_file_mode "$2" 755' _ "$WORK/functions.sh" "$PROBE" 2>&1) || true
if [[ "$out" != *"RUN chmod"* ]]; then
    pass "a file already at 0755 is left alone (no chmod, no EPERM on a non-owner)"
else
    fail "ensure_file_mode ran chmod on a file already at 0755: $out"
fi
if [[ "$(perm_of "$PROBE")" == "-rwxr-xr-x" ]]; then
    pass "the already-correct file keeps its mode"
else
    fail "the file mode changed unexpectedly: $(perm_of "$PROBE")"
fi

chmod 644 "$PROBE"
out=$(/bin/bash -c 'source "$1"; ensure_file_mode "$2" 755' _ "$WORK/functions.sh" "$PROBE" 2>&1) || true
if [[ "$out" == *"RUN chmod 755"* ]]; then
    pass "a file with the wrong mode does get chmod-ed"
else
    fail "ensure_file_mode did not chmod a 0644 file: $out"
fi
if [[ "$(perm_of "$PROBE")" == "-rwxr-xr-x" ]]; then
    pass "the corrected file is now 0755"
else
    fail "the file mode was not corrected: $(perm_of "$PROBE")"
fi

# A missing path must be reported as "not current" without killing a caller
# that runs under set -e.
rc=0
/bin/bash -c 'set -e; source "$1"; file_mode_is "$2" 755' _ "$WORK/functions.sh" "$MODE_ROOT/missing" >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 1 ]]; then
    pass "a missing file is 'not current' (rc=1) instead of aborting under set -e"
else
    fail "file_mode_is on a missing file returned $rc (expected 1)"
fi

section "write_launcher lands the launcher at 0755 under umask 022"

LAUNCHER_ROOT="$WORK/launcher"
mkdir -p "$LAUNCHER_ROOT/lib"
{
    cat "$WORK/stubs.sh"
    extract_function file_mode_is
    extract_function ensure_file_mode
    extract_function write_launcher
} > "$WORK/launcher.sh"

out=$(umask 022; /bin/bash -c 'source "$1"; write_launcher "$2" "/usr/bin/python3"' _ "$WORK/launcher.sh" "$LAUNCHER_ROOT" 2>&1) || true
LAUNCHER_FILE="$LAUNCHER_ROOT/lib/wave"
if [[ -f "$LAUNCHER_FILE" ]]; then
    pass "the launcher was written"
else
    fail "write_launcher did not create $LAUNCHER_FILE: $out"
fi
if [[ "$(perm_of "$LAUNCHER_FILE")" == "-rwxr-xr-x" ]]; then
    pass "the launcher is 0755 even under umask 022"
else
    fail "the launcher mode is $(perm_of "$LAUNCHER_FILE"), expected -rwxr-xr-x"
fi
if grep -q 'MACWAVE_PYTHON="/usr/bin/python3"' <<< "$(cat "$LAUNCHER_FILE")"; then
    pass "the launcher records the Python path"
else
    fail "the launcher does not record MACWAVE_PYTHON"
fi

out=$(umask 022; /bin/bash -c 'source "$1"; write_launcher "$2" "/usr/bin/python3"' _ "$WORK/launcher.sh" "$LAUNCHER_ROOT" 2>&1) || true
if [[ "$out" != *"RUN chmod"* ]]; then
    pass "a second write_launcher run does not chmod a launcher that is already 0755"
else
    fail "a second write_launcher run ran chmod: $out"
fi

section "Linger detection: the re-login hint names the real fix"

{
    extract_function linux_linger_enabled
} > "$WORK/linger.sh"

mkdir -p "$WORK/bin-yes" "$WORK/bin-no"
printf '#!/bin/sh\necho yes\n' > "$WORK/bin-yes/loginctl"
printf '#!/bin/sh\necho no\n' > "$WORK/bin-no/loginctl"
chmod 755 "$WORK/bin-yes/loginctl" "$WORK/bin-no/loginctl"

rc=0
PATH="$WORK/bin-yes:$PATH" /bin/bash -c 'source "$1"; linux_linger_enabled sw_test_no_such_user' _ "$WORK/linger.sh" >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 0 ]]; then
    pass "Linger=yes from loginctl is detected"
else
    fail "Linger=yes was not detected (rc=$rc)"
fi

rc=0
PATH="$WORK/bin-no:$PATH" /bin/bash -c 'source "$1"; linux_linger_enabled sw_test_no_such_user' _ "$WORK/linger.sh" >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 1 ]]; then
    pass "Linger=no from loginctl is not reported as lingering"
else
    fail "Linger=no was reported as lingering (rc=$rc)"
fi

if grep -q "linux_linger_enabled" "$INSTALL_SH"; then
    pass "install.sh consults linux_linger_enabled in the re-login hint"
else
    fail "install.sh never calls linux_linger_enabled"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -eq 0 ]]; then
    log "All shared tree tests passed"
    exit 0
fi
exit 1
