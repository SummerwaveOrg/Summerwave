#!/bin/bash

# install_privilege_test.bash
# When install.sh needs elevation: based on write permission, not on "is it
# under the home directory".
#
# Once the install root is fixed per platform there is only one shape left:
# if the target tree is not writable, elevate. The user-level, custom-directory
# and SIP/SSV branches are gone -- they existed because "it might install
# somewhere else", and now there is nowhere else.
#
# Everything runs with `--dry-run`: no downloads, no elevation, no directories
# created; the version data points at a local address that always fails, so no
# network is needed.

# Pin the language so install.sh speaks English instead of following the locale.
set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

# These cases use a fake mirror without latest.toml.sig, while signature
# verification is mandatory (installation is refused without it). Real
# verification is covered by signature_test.bash; allow unsigned here.
export MACWAVE_ALLOW_UNSIGNED=1


TEST_DIR="/tmp/sw_install_privilege_test"
RESULTS="$TEST_DIR/results/install_privilege_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
SKIPPED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "=== $1 ==="; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
skip() { log "SKIP: $1"; SKIPPED=$((SKIPPED + 1)); }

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
RO_DIRS=()
cleanup() {
    local dir
    for dir in ${RO_DIRS[@]+"${RO_DIRS[@]}"}; do
        if [[ -d "$dir" ]]; then
            chmod 755 "$dir" 2>/dev/null || true
        fi
    done
    if [[ -d "$WORK" ]]; then
        chmod -R u+rwX "$WORK" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

# One independent test root per case: their directory-permission changes never
# influence each other.
new_root() {
    local root="$WORK/$1"
    mkdir -p "$root"
    echo "$root"
}

# Run a dry run and return its output. Version data points at 127.0.0.1:1 --
# it fails immediately and falls back to a placeholder version, so this test
# does not touch the network and does not go red when the live version changes.
dry_run() {
    local root="$1"; shift
    MACWAVE_TEST="$root" \
        SUMMERWAVE_RELEASE_DOMAIN="http://127.0.0.1:1" \
        /bin/bash "$INSTALL_SH" --dry-run "$@" 2>&1
}

needs_admin() {
    case "$1" in
        *"needs administrator access"*) return 0 ;;
        *) return 1 ;;
    esac
}

section "Writable target: no elevation"

ROOT=$(new_root writable)
out=$(dry_run "$ROOT" --ci) || true
if needs_admin "$out"; then
    fail "a writable target tree should not ask for elevation"
else
    pass "a writable target tree does not elevate"
fi
# The install root is fixed per platform: macOS is /opt/macwave, Linux is
# /home/linuxwave/.linuxwave. Do not hardcode one of them here -- that would
# pin "this test always fails on Linux".
if [[ "$out" == *"$(test_prefix "$ROOT")"* ]]; then
    pass "the install root is the fixed location (mapped by the test root)"
else
    fail "the install root is not the fixed location ($(test_prefix "$ROOT")): $out"
fi

section "Selfupdate: read-only shared home does not elevate a writable tree"

# The Linux install root lives under /home/linuxwave, whose home directory is
# 755 (owned by the linuxwave account, group not writable). The tree itself is
# 775 + setgid with the caller in the group, so the write probe passes. A fresh
# install still has to chmod 755 the home, so that rule has to stay; a
# selfupdate does not touch the home and must not ask for a password for it.
# Home read-only + tree writable, asserting both modes.
SHARED_ROOT=$(new_root selfupdate_shared_home)
mkdir -p "$SHARED_ROOT/home/linuxwave/.linuxwave"
chmod 555 "$SHARED_ROOT/home/linuxwave"
RO_DIRS+=("$SHARED_ROOT/home/linuxwave")
out=$(MACWAVE_SELFUPDATE=1 dry_run "$SHARED_ROOT") || true
if needs_admin "$out"; then
    fail "selfupdate: read-only home but writable tree should not ask for elevation"
else
    pass "selfupdate: read-only home but writable tree does not elevate"
fi
# Not just the NEED_SUDO flag: selfupdate must not rerun
# prepare_linux_shared_account either (its chmod 755 of the home is the only
# root-only step, and the account/home are configured once at install time).
if [[ "$out" != *"would create the 'linuxwave' account"* ]]; then
    pass "selfupdate: does not create the shared account or open its home"
else
    fail "selfupdate: planned prepare_linux_shared_account: $out"
fi
# The shared-home rule only exists on Linux: there the install root lives under
# /home/linuxwave and a fresh install has to chmod that home to 755. On macOS the
# root is /opt/macwave and the home is never looked at, so this assertion cannot
# hold there -- SKIP instead of failing (nothing on macOS was dropped: the
# selfupdate case above did run).
if [[ "$(host_os)" == "linux" ]]; then
    out=$(dry_run "$SHARED_ROOT") || true
    if needs_admin "$out"; then
        pass "fresh install: read-only home still asks for elevation"
    else
        fail "fresh install: read-only home did not ask for elevation: $out"
    fi
    if [[ "$out" == *"would create the 'linuxwave' account"* ]]; then
        pass "fresh install: still prepares the shared account and its home"
    else
        fail "fresh install: did not prepare the shared account: $out"
    fi
else
    skip "fresh install: read-only home still asks for elevation (Linux-only shared-home rule)"
fi
chmod 755 "$SHARED_ROOT/home/linuxwave"

section "State file mode: no redundant chmod"

state_file_mode_run() {
    /bin/bash -c '
mw_platform() { echo linux; }
eval "$(sed -n "/^state_file_mode()/,/^}/p" "$1")"
eval "$(sed -n "/^file_mode_is()/,/^}/p" "$1")"
eval "$(sed -n "/^ensure_file_mode()/,/^}/p" "$1")"
eval "$(sed -n "/^state_file_mode_is_current()/,/^}/p" "$1")"
eval "$(sed -n "/^ensure_state_file_mode()/,/^}/p" "$1")"
STATE_FILE="$2"
run_cmd() { printf "%s\n" "$*"; }
ensure_state_file_mode
' _ "$INSTALL_SH" "$1"
}

MODE_ROOT=$(new_root state_file_mode)
MODE_FILE="$MODE_ROOT/config.sh"
printf "MACWAVE_VERSION='0.4.3'\n" > "$MODE_FILE"
chmod 664 "$MODE_FILE"
out=$(state_file_mode_run "$MODE_FILE")
if [[ -z "$out" ]]; then
    pass "already-correct state file mode skips chmod"
else
    fail "already-correct state file mode unexpectedly ran: $out"
fi

chmod 600 "$MODE_FILE"
out=$(state_file_mode_run "$MODE_FILE")
if [[ "$out" == "chmod 664 $MODE_FILE" ]]; then
    pass "incorrect state file mode is corrected"
else
    fail "incorrect state file mode was not corrected: $out"
fi

section "Unwritable target: elevation required"

ROOT=$(new_root unwritable)
# Only make the parent of the target read-only: the test root itself must stay
# writable, otherwise install.sh cannot even "move HOME into the test root"
# (that is MACWAVE_TEST preparation, unrelated to elevation). What is read-only
# is the parent of the install root: <root>/opt on macOS, <root>/home/linuxwave on Linux.
TARGET_PARENT="$(dirname "$(test_prefix "$ROOT")")"
mkdir -p "$TARGET_PARENT"
RO_DIRS+=("$TARGET_PARENT")
chmod 555 "$TARGET_PARENT"
out=$(dry_run "$ROOT") || true
if needs_admin "$out"; then
    pass "a read-only target tree asks for elevation"
else
    fail "a read-only target tree was not judged to need elevation: $out"
fi
chmod 755 "$TARGET_PARENT"

section "The write probe itself"
#
# The cases above all use --dry-run (promising not to write files, so they only
# use test -w). This section pulls mw_can_write out and runs it alone: create a
# real empty file, delete it, and confirm nothing is left behind.

probe_run() {
    # probe_run <directory> -> prints "rc=<0|1|2> leftovers=<n>"
    /bin/bash -c '
mw_dry_run() { return 1; }
eval "$(sed -n "/^mw_mktemp()/,/^}/p" "$1")"
eval "$(sed -n "/^mw_can_write()/,/^}/p" "$1")"
dir="$2"
rc=0
mw_can_write "$dir" || rc=$?
leftovers=$(find "$dir" -maxdepth 1 -name ".macwave-write-probe.*" 2>/dev/null | wc -l | tr -d " ")
echo "rc=$rc leftovers=$leftovers"
' _ "$INSTALL_SH" "$1"
}

PROBE_ROOT=$(new_root probe)
mkdir -p "$PROBE_ROOT/writable"
out=$(probe_run "$PROBE_ROOT/writable")
if [[ "$out" == "rc=0 leftovers=0" ]]; then
    pass "writable directory: the probe passes and leaves no file"
else
    fail "wrong probe result for a writable directory: $out"
fi

out=$(probe_run "$PROBE_ROOT/writable/deep/nested")
if [[ "$out" == "rc=0 leftovers=0" ]]; then
    pass "missing path: probes in the nearest existing ancestor"
else
    fail "wrong probe result for a missing path: $out"
fi

mkdir -p "$PROBE_ROOT/locked"
RO_DIRS+=("$PROBE_ROOT/locked")
chmod 555 "$PROBE_ROOT/locked"
out=$(probe_run "$PROBE_ROOT/locked")
if [[ "$out" == "rc=1 leftovers=0" ]]; then
    pass "unwritable directory: judged to need elevation"
else
    fail "wrong probe result for an unwritable directory: $out"
fi
chmod 755 "$PROBE_ROOT/locked"

section "--skip-probe"

probe_run_flag() {
    # Same as probe_run, but with CLI_SKIP_PROBE turned on.
    /bin/bash -c '
mw_dry_run() { return 1; }
CLI_SKIP_PROBE=true
eval "$(sed -n "/^mw_mktemp()/,/^}/p" "$1")"
eval "$(sed -n "/^mw_can_write()/,/^}/p" "$1")"
dir="$2"
rc=0
mw_can_write "$dir" || rc=$?
leftovers=$(find "$dir" -maxdepth 1 -name ".macwave-write-probe.*" 2>/dev/null | wc -l | tr -d " ")
echo "rc=$rc leftovers=$leftovers"
' _ "$INSTALL_SH" "$1"
}

SKIP_ROOT=$(new_root skip)
mkdir -p "$SKIP_ROOT/writable"
out=$(probe_run_flag "$SKIP_ROOT/writable")
if [[ "$out" == "rc=0 leftovers=0" ]]; then
    pass "--skip-probe: a writable directory is accepted and no file is created"
else
    fail "wrong --skip-probe result for a writable directory: $out"
fi

mkdir -p "$SKIP_ROOT/locked"
RO_DIRS+=("$SKIP_ROOT/locked")
chmod 555 "$SKIP_ROOT/locked"
out=$(probe_run_flag "$SKIP_ROOT/locked")
if [[ "$out" == "rc=1 leftovers=0" ]]; then
    pass "--skip-probe: an unwritable directory is still judged by permission bits"
else
    fail "wrong --skip-probe result for an unwritable directory: $out"
fi
chmod 755 "$SKIP_ROOT/locked"

# It must be listed in the help -- otherwise nobody knows the switch exists.
out=$(/bin/bash "$INSTALL_SH" --help 2>&1)
ok_contains() {
    if [[ "$1" == *"$2"* ]]; then pass "$3"; else fail "$3"; fi
}
ok_contains "$out" "--skip-probe" "the English help lists --skip-probe"
out=$(/bin/bash "$INSTALL_SH" --help --zh 2>&1)
ok_contains "$out" "--skip-probe" "the Chinese help lists --skip-probe"

section "sync_tree writes to the install root must elevate"
#
# The first real install died at `cp: /opt/macwave/cli/commands.py: Permission
# denied`: the install root is created elevated (root-owned, 755), while the
# mkdir/cp inside sync_tree ran as the normal user -- the earlier directory
# steps used run_cmd but the file-writing steps were missing it. Extract the
# function body here and require every write into the install root to elevate.

SYNC_BODY=$(sed -n '/^sync_tree()/,/^}$/p' "$INSTALL_SH")
if [[ -z "$SYNC_BODY" ]]; then
    fail "could not extract sync_tree from install.sh"
else
    naked=$(printf '%s\n' "$SYNC_BODY" \
        | grep -E '(^|[^_[:alnum:]%$])(cp|mv|mkdir -p)[[:space:]]' \
        | grep -v '#' \
        | grep -v 'as_privileged\|run_cmd' || true)
    if [[ -z "$naked" ]]; then
        pass "every mkdir/cp/mv in sync_tree goes through elevation"
    else
        fail "sync_tree has a write without elevation: $(printf '%s' "$naked" | tr -s ' ' | head -3 | tr '\n' '|')"
    fi
fi

section "Sudo permissions after handing over the tree"
#
# `hand_over_*` runs chmod -R on the whole install root; if the sudo package
# permissions are not restored afterwards, one upgrade turns `0700 root:wheel`
# into 775 and a normal user can execute checkra1n again.

SUDO_ROOT=$(new_root sudo_restore)
mkdir -p "$SUDO_ROOT/Shore/tree/1.0/bin" "$SUDO_ROOT/Shore/bin/1.0" \
         "$SUDO_ROOT/Shore/normal/1.0" "$SUDO_ROOT/sbin"
: > "$SUDO_ROOT/Shore/tree/1.0/.needs_sudo"
: > "$SUDO_ROOT/Shore/tree/1.0/.is_a_tree"
printf '#!/bin/sh\n' > "$SUDO_ROOT/Shore/tree/1.0/bin/tool"
: > "$SUDO_ROOT/Shore/bin/1.0/.needs_sudo"
printf '#!/bin/sh\n' > "$SUDO_ROOT/Shore/bin/1.0/tool"
printf '#!/bin/sh\n' > "$SUDO_ROOT/Shore/normal/1.0/tool"
chmod 755 "$SUDO_ROOT/Shore/tree/1.0/bin/tool" \
          "$SUDO_ROOT/Shore/bin/1.0/tool" \
          "$SUDO_ROOT/Shore/normal/1.0/tool"
chmod 700 "$SUDO_ROOT/sbin"

out=$(/bin/bash -c '
mode() {
    if stat -c %a "$1" >/dev/null 2>&1; then
        stat -c %a "$1"
    else
        stat -f %Lp "$1"
    fi
}
SHORE_DIR="$1/Shore"
SBIN_DIR="$1/sbin"
as_privileged() { case "$1" in chown) return 0 ;; *) "$@" ;; esac; }
eval "$(sed -n "/^restore_sudo_packages()/,/^}$/p" "$2")"
restore_sudo_packages || exit 1
printf "%s %s %s %s\n" \
    "$(mode "$SHORE_DIR/tree/1.0/bin")" \
    "$(mode "$SHORE_DIR/bin/1.0/tool")" \
    "$(mode "$SHORE_DIR/normal/1.0/tool")" \
    "$(mode "$SBIN_DIR")"
' _ "$SUDO_ROOT" "$INSTALL_SH")
if [[ "$out" == "700 700 755 755" ]]; then
    pass "sudo package tree bin/ and single-file target are back to 0700, normal package untouched, sbin still 0755"
else
    fail "wrong sudo permission restore result: $out (expected 700 700 755 755)"
fi

log "=== totals ==="
log "Passed: $PASSED"
log "Failed: $FAILED"
log "Skipped: $SKIPPED"

if [[ "$FAILED" -eq 0 ]]; then
    log "All install privilege tests passed"
    exit 0
fi
exit 1
