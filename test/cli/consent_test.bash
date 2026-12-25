#!/bin/bash

# consent_test.bash
# Unified contract for `-y / --yes` and "nobody to ask" (cli/consent.py).
#
# The three places that ask the user used to differ: min_os refusal, --skip-ssl treated
# as consent, and -X deleting everything. The same situation (silent / --json-progress /
# no tty) gave three different answers, so scripts and the GUI could not predict it. Now
# there are only two rules:
#
#   - -y / --yes given               -> all three treat it as consent
#   - nobody to ask and no -y/--yes  -> all three treat it as refusal, refusing safely
#
# This calls those three functions directly (no network, installs nothing): it proves the
# decision. End-to-end install flows are covered by install_flags_test / upgrade_test.

# Language: English assertions, pin locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"
source "$REPO_DIR/scripts/components.sh"

TEST_DIR="/tmp/sw_consent"
RESULTS="$TEST_DIR/results/consent.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

FAILED=0
PASSED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected $3, got $2)"; fi; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

# Install three old versions so the `-X` case has something to delete
for version in 1.0 1.1 1.2; do
    mkdir -p "$BASE/Shore/jq/$version"
    : > "$BASE/Shore/jq/$version/jq"
done

# run_scenario <silent|progress|plain> <yes|no> <python snippet>
#
# The snippet always writes results to stderr: once progressjson is on, fd 1 points to
# /dev/null (that is its purpose), so printing to stdout would silently vanish.
#
# Each combination runs in its own process: silent and progressjson are module-level
# switches, so toggling them repeatedly in one process would leak the previous round's
# conclusion into the next.
run_scenario() {
    local mode="$1" yes="$2" snippet="$3"
    MACWAVE_TEST="$ROOT" MODE="$mode" YES="$yes" "$PYTHON" - <<PY
import sys
sys.path[:0] = ["$BASE/lib", "$BASE/config", "$BASE/pkg", "$BASE/net",
                "$BASE/cli", "$BASE/surfboard"]
import consent, progressjson, silent

mode = "$mode"
consent.configure("$yes" == "yes")
if mode == "silent":
    silent.set_silent(True)
elif mode == "progress":
    progressjson.enable()

$snippet
PY
}

# scenario_result <mode> <yes|no> <snippet>: run a scenario and extract the RESULT: line
scenario_result() {
    local out
    set +x
    out="$(run_scenario "$1" "$2" "$3" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" || true
    set -x
    printf '%s' "$out"
}

section "min_os declaration higher than this machine"

RECORD='min_os: "99.0"'
SNIPPET_MIN_OS="
import pkginstaller
try:
    rc = pkginstaller.confirm_min_os('''$RECORD''', 'jq', '1.8.2')
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:' + str(rc), file=_sys.stderr)
"

# min_os is a macOS concept: with no system version to compare against (Linux), the
# product skips the check and returns True regardless of consent, so there is nothing
# to refuse there.
set +x
HAS_SYSTEM_VERSION=$("$PYTHON" - <<PY 2>/dev/null || echo no
import sys
sys.path[:0] = ["$BASE/lib", "$BASE/config", "$BASE/pkg", "$BASE/net",
                "$BASE/cli", "$BASE/surfboard"]
import platforminfo
print("yes" if (platforminfo.system_version() or "") else "no")
PY
)
set -x
MIN_OS_REFUSED=False
if [[ "$HAS_SYSTEM_VERSION" != "yes" ]]; then
    MIN_OS_REFUSED=True
    log "NOTE: no system version on this platform; the product skips the min_os check, so refusal is not exercised"
fi

check "silent + no -y -> refused" \
    "$(scenario_result silent no "$SNIPPET_MIN_OS")" "$MIN_OS_REFUSED"
check "silent + -y -> continue installing" \
    "$(scenario_result silent yes "$SNIPPET_MIN_OS")" "True"
check "--json-progress + no -y -> refused" \
    "$(scenario_result progress no "$SNIPPET_MIN_OS")" "$MIN_OS_REFUSED"
check "--json-progress + -y -> continue installing" \
    "$(scenario_result progress yes "$SNIPPET_MIN_OS")" "True"
check "no -y but no declaration -> still allowed as before" \
    "$(scenario_result plain no "
import pkginstaller
import sys as _sys; print('RESULT:' + str(pkginstaller.confirm_min_os('des: \"x\"', 'jq', '1.8.2')), file=_sys.stderr)
")" "True"

section "--skip-ssl prompt"

SNIPPET_SKIP_SSL="
import tls
import pkginstaller
tls.configure(True)   # wave.py does this before dispatch (--skip-ssl is a public flag)
try:
    rc = pkginstaller.confirm_skip_ssl(['--skip-ssl'])
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:%s/%s' % (rc, tls.enabled()), file=_sys.stderr)
"

check "silent + no -y -> explicit failure, and no skipping verification" \
    "$(scenario_result silent no "$SNIPPET_SKIP_SSL")" "exit-1/False"
check "silent + -y -> skip verification allowed" \
    "$(scenario_result silent yes "$SNIPPET_SKIP_SSL")" "True/True"
check "--json-progress + no -y -> explicit failure" \
    "$(scenario_result progress no "$SNIPPET_SKIP_SSL")" "exit-1/False"

section "Reinstall prompt when already installed"

# confirm_reinstall(pkg_name, bin_name, pkg_version, version_explicit)
# The sandbox already has jq 1.0 / 1.1 / 1.2 installed.
SNIPPET_REINSTALL_INSTALLED="
import pkginstaller
try:
    rc = pkginstaller.confirm_reinstall('jq', 'jq', '1.1', True)
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:' + str(rc), file=_sys.stderr)
"
SNIPPET_REINSTALL_ANY="
import pkginstaller
try:
    rc = pkginstaller.confirm_reinstall('jq', 'jq', '2.0', False)
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:' + str(rc), file=_sys.stderr)
"
SNIPPET_REINSTALL_ABSENT="
import pkginstaller
try:
    rc = pkginstaller.confirm_reinstall('jq', 'jq', '9.9', True)
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:' + str(rc), file=_sys.stderr)
"

check "version given and installed + silent no -y -> keep old behaviour, reinstall" \
    "$(scenario_result silent no "$SNIPPET_REINSTALL_INSTALLED")" "True"
check "version given and installed + -y -> reinstall" \
    "$(scenario_result silent yes "$SNIPPET_REINSTALL_INSTALLED")" "True"
check "version not given but package installed + silent no -y -> keep old behaviour, reinstall" \
    "$(scenario_result silent no "$SNIPPET_REINSTALL_ANY")" "True"
check "version given but that version not installed -> install directly, no prompt" \
    "$(scenario_result silent no "$SNIPPET_REINSTALL_ABSENT")" "True"

# Explicit `--no`: refusing reinstall up front must prevent the default reinstall.
set +x
OUT=$(MACWAVE_TEST="$ROOT" "$PYTHON" - <<PY 2>&1 | sed -n 's/^RESULT://p' | tail -1
import sys
sys.path[:0] = ["$BASE/lib", "$BASE/config", "$BASE/pkg", "$BASE/net",
                "$BASE/cli", "$BASE/surfboard"]
import consent, pkginstaller
consent.configure(False, refuse=True)
try:
    rc = pkginstaller.confirm_reinstall('jq', 'jq', '1.1', True)
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:' + str(rc), file=_sys.stderr)
PY
) || true
set -x
check "version given and installed + --no -> no reinstall" "$OUT" "False"

section "-X removes old versions"

SNIPPET_REMOVE_OLD="
import upgrader
upgrader.remove_old_versions('jq', '1.2')
from pathlib import Path
import sys as _sys; print('RESULT:' + repr(sorted(p.name for p in Path('$BASE/Shore/jq').iterdir())), file=_sys.stderr)
"

check "silent + no -y -> old versions kept" \
    "$(scenario_result silent no "$SNIPPET_REMOVE_OLD")" "['1.0', '1.1', '1.2']"
check "silent + -y -> remove all, keep only the new one" \
    "$(scenario_result silent yes "$SNIPPET_REMOVE_OLD")" "['1.2']"

# Restore the two versions deleted in the previous round, otherwise later assertions
# would see an empty directory
for version in 1.0 1.1; do
    mkdir -p "$BASE/Shore/jq/$version"
    : > "$BASE/Shore/jq/$version/jq"
done

section "--json-progress + -y removes old versions"

check "--json-progress + -y -> also removes" \
    "$(scenario_result progress yes "$SNIPPET_REMOVE_OLD")" "['1.2']"

section "Flag is only offered on commands that prompt"

set +x
RESULT=$("$PYTHON" - "$BASE" <<'PY'
import sys
from pathlib import Path

base = Path(sys.argv[1])
sys.path[:0] = [str(base / name) for name in
                ("lib", "config", "pkg", "net", "cli", "surfboard")]
import commands
import flags

problems = []
for command in commands.all():
    accepts = "-y" in flags.COMMAND_FLAGS.get(command.name, set())
    if command.name in ("install", "upgrade", "reinstall") and not accepts:
        problems.append(f"{command.name} prompts but does not accept -y")
    if command.name not in ("install", "upgrade", "reinstall") and accepts:
        problems.append(f"{command.name} has no prompt to skip but accepts -y")
print("; ".join(problems) if problems else "ok")
PY
) || true
set -x
if [[ "$RESULT" == "ok" ]]; then
    pass "-y appears only on install / upgrade / reinstall"
else
    fail "$RESULT"
fi

# Help advertises only the long spelling: `-y` is still accepted (old scripts and CI
# everywhere use it) but should no longer be shown. Short letters are reserved for future
# flags, so this also pins "--yes / --no present, -y absent".
set +x
out=$(MACWAVE_TEST="$ROOT" "$PYTHON" "$BASE/lib/wave.py" install jq --help 2>&1) || true
set -x
if [[ "$out" == *"--yes"* && "$out" == *"--no"* && "$out" != *"-y, --yes"* ]]; then
    pass "install --help advertises long spellings --yes / --no, no longer lists -y"
else
    fail "install --help has wrong --yes / --no spelling"
fi

# The old spelling is still accepted: `-y` is a compatibility entry point and must not
# silently stop working just because the wording changed.
set +x
out=$(printf '' | MACWAVE_TEST="$ROOT" SUMMERWAVE_BOTTLE_DOMAIN="http://127.0.0.1:9/b" \
      "$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/pkg', '$BASE/net', '$BASE/cli', '$BASE/surfboard']
import common
print('YES', common.parse('wave install jq -y').assume_yes)
print('LONG', common.parse('wave install jq --yes').assume_yes)
print('NO', common.parse('wave install jq --no').assume_no)
" 2>&1) || true
set -x
if [[ "$out" == *"YES True"* && "$out" == *"LONG True"* && "$out" == *"NO True"* ]]; then
    pass "-y is still accepted, and --yes / --no parse"
else
    fail "-y/--yes/--no parsed wrong: $out"
fi

# Giving both directions at once makes no sense and must be an error, not a guess.
set +x
out=$(MACWAVE_TEST="$ROOT" "$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/pkg', '$BASE/net', '$BASE/cli', '$BASE/surfboard']
import common
try:
    common.parse('wave install jq --yes --no')
    print('NO-ERROR')
except SystemExit:
    print('REJECTED')
" 2>&1) || true
set -x
if [[ "$out" == *"REJECTED"* ]]; then
    pass "--yes and --no together are rejected"
else
    fail "--yes and --no together did not raise an error"
fi

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All consent tests passed"
