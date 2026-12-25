#!/bin/bash

# upgrade_test.bash
# Regression tests for `wave upgrade`. Fully offline:
#   - argument parsing (--rov / --remove-old-version / space-separated --max-time
#     not taken for a package name)
#   - --ver and pkg@version are rejected
#   - single old version removed directly / multiple old versions "remove all" /
#     multiple old versions "pick"
#   - old versions are left alone when non-interactive; without --rov all old
#     versions are kept
#
# Network and the install pipeline are stubbed out: real downloads are covered
# by random_test.py and format_test.bash; here we test "which versions to delete"
# itself -- it is the easiest thing to get wrong and the most expensive (wrong
# deletion means data loss).

# Pin the language so wave speaks English instead of following the developer locale.
set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8


TEST_DIR="/tmp/sw_upgrade_test"
RESULTS="$TEST_DIR/results/upgrade_test.log"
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
source "$REPO_DIR/scripts/components.sh"

if [[ ! -f "$REPO_DIR/lib/wave.py" ]]; then
    log "FAIL: wave.py not found under $REPO_DIR"
    exit 1
fi

# check <description> <actual> <expected>
check() {
    if [[ "$2" == "$3" ]]; then
        pass "$1"
    else
        fail "$1 (expected '$3', got '$2')"
    fi
}

section "Argument parsing (offline)"

RC=0
PY_OUT=$(python3 - "$REPO_DIR" << 'PYEOF'
import os
import sys
from pathlib import Path

repo = Path(sys.argv[1])
sys.path[:0] = os.environ["MACWAVE_COMPONENT_PATHS"].split(os.pathsep)

import upgrader
from pkginstaller import first_package_token, package_index

failures = []

# upgrade-specific flags must be stripped and must not take part in deciding
# package names; the four spellings must be fully equivalent.
for command, expected in [
    ("wave upgrade jq", (["jq"], False, False)),
    ("wave upgrade jq --remove-old-version", (["jq"], True, False)),
    ("wave upgrade jq --remove-old-versions", (["jq"], True, False)),
    ("wave upgrade jq --rov", (["jq"], True, False)),
    ("wave upgrade jq -X", (["jq"], True, False)),
    ("wave upgrade -X jq", (["jq"], True, False)),
    # Short flag clusters are recognised too: -Xv equals -X -v, likewise -vX.
    ("wave upgrade jq -Xv", (["jq", "-v"], True, False)),
    ("wave upgrade jq -vX", (["jq", "-v"], True, False)),
    # -x takes a value; the value must not become a package name or lose letters.
    ("wave upgrade jq -x http://127.0.0.1:8080",
     (["jq", "-x", "http://127.0.0.1:8080"], False, False)),
    # The value of -x=URL must not be stripped as -X/-a.
    ("wave upgrade jq -x=https://proxy.example/auth",
     (["jq", "-x=https://proxy.example/auth"], False, False)),
    ("wave upgrade jq -Xx=https://proxy.example/auth",
     (["jq", "-x=https://proxy.example/auth"], True, False)),
    ("wave upgrade --max-time=1min jq --rov", (["--max-time=1min", "jq"], True, False)),
    ("wave upgrade --max-time 1min jq -X", (["--max-time", "1min", "jq"], True, False)),
    # --all: mutually exclusive with a package name, so nothing should remain after stripping.
    ("wave upgrade --all", ([], False, True)),
    ("wave upgrade -a", ([], False, True)),
    ("wave upgrade -Xa", ([], True, True)),
    ("wave upgrade --all -X", ([], True, True)),
    # -a inside a cluster is recognised too; other letters stay.
    ("wave upgrade -av", (["-v"], False, True)),
    ("wave upgrade -aXv", (["-v"], True, True)),
]:
    actual = upgrader.split_input(command)
    if actual != expected:
        failures.append(f"split_input({command!r}) -> {actual}, expected {expected}")

# The four spellings must mean the same thing: identical words left after stripping.
variants = ["--remove-old-version", "--remove-old-versions", "--rov", "-X"]
stripped = {v: upgrader.split_input(f"wave upgrade jq {v}") for v in variants}
if len({tuple(item[0]) for item in stripped.values()}) != 1:
    failures.append(f"the four spellings strip to different words: {stripped}")
if not all(item[1] for item in stripped.values()):
    failures.append(f"a spelling was not recognised as 'remove old versions': {stripped}")

# Space-separated --max-time: the value must not be taken for a package name
# (install and upgrade share this rule).
for words, expected in [
    (["jq"], 0),
    (["--limit-rate", "1M", "jq"], 2),
    (["--max-time=1min", "jq"], 1),
    (["--max-time", "1min", "jq"], 2),
    (["--proxy", "http://127.0.0.1:8080", "jq"], 2),
    (["-x", "http://127.0.0.1:8080", "jq"], 2),
    (["-x=http://127.0.0.1:8080", "jq"], 1),
    (["--skip-ssl"], None),
]:
    actual = package_index(words)
    if actual != expected:
        failures.append(f"package_index({words}) -> {actual}, expected {expected}")

for command, expected in [
    ("wave install --max-time 1min jq", "jq"),
    ("wave install jq --max-time 1min", "jq"),
]:
    actual = first_package_token(command)
    if actual != expected:
        failures.append(f"first_package_token({command!r}) -> {actual!r}, expected {expected!r}")

for message in failures:
    print(f"FAIL {message}")
sys.exit(1 if failures else 0)
PYEOF
) || RC=$?
if [[ "$RC" -eq 0 ]]; then
    pass "upgrade flag splitting and package-name location"
else
    fail "upgrade flag splitting and package-name location"
    log "$PY_OUT"
fi

section "Decisions and cleanup (network stubbed)"

WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

ROOT="$WORK/root"
# The install root is fixed at /opt/macwave; MACWAVE_TEST maps it into this test root.
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/bin" "$BASE/Shore" "$BASE/var"
printf "MACWAVE_VERSION='3.1.0'\n" > "$BASE/var/config.sh"

cat > "$WORK/harness.py" << PYEOF
import os, sys

os.environ["MACWAVE_TEST"] = "$ROOT"
sys.path[:0] = [p for p in "$(component_paths)".split(":") if p]

import upgrader, pkginstaller
from configpaths import load_prefix

BASE = load_prefix()


def fake_install(command):
    name, version = [word for word in command.split() if "@" in word][0].split("@")
    target = BASE / "Shore" / name / version
    target.mkdir(parents=True, exist_ok=True)
    (target / name).write_text("#!/bin/sh\n")
    link = BASE / "bin" / name
    if link.is_symlink():
        link.unlink()
    link.symlink_to(f"../Shore/{name}/{version}/{name}")
    print(f"[stub install] {command}")


# Only stub I/O: version list, @common, architecture, and the actual install.
pkginstaller.fetch_max_version = lambda name, arch, timeout=30: os.environ["STUB_LATEST"]
pkginstaller.fetch_common_fields = lambda name, arch, timeout=30: {"bin_name": [name]}
pkginstaller.detect_arch = lambda: "arm64"
pkginstaller.handle_install = fake_install
upgrader.handle_install = fake_install

# Batch mode needs two things from latest: enumerate installed packages (reads
# local bin/, no stub needed) and the name list (network). Stub the latter to
# None, equivalent to "index name list unavailable", in which case bin_name is
# used as the package name.
import latest
latest.fetch_names = lambda arch, timeout: None

try:
    upgrader.handle_upgrade(" ".join(["wave", "upgrade"] + sys.argv[1:]))
except SystemExit as exit_request:
    raise SystemExit(exit_request.code or 0)
PYEOF

# run_case <description> "<installed versions, space-separated>" "<upgrade args>" "<stdin data>" "<expected bin directory names>"
run_case() {
    local description="$1" installed="$2" arguments="$3" stdin_data="$4" expected="$5"

    rm -rf "${BASE:?}/bin" "${BASE:?}/Shore"
    mkdir -p "$BASE/bin" "$BASE/Shore"
    local version
    for version in $installed; do
        mkdir -p "$BASE/Shore/jq/$version"
        printf '#!/bin/sh\n' > "$BASE/Shore/jq/$version/jq"
    done

    local output
    output="$(printf '%s' "$stdin_data" | STUB_LATEST=1.7.1 MACWAVE_TEST="$ROOT" \
        python3 "$WORK/harness.py" $arguments 2>&1)" || true

    local actual
    actual="$(cd "$BASE/Shore" && ls -1 2>/dev/null | while read -r n; do for v in "$n"/*; do [[ -d "$v" ]] && printf '%s@%s ' "$n" "${v##*/}"; done; done | sed 's/ $//')" || true
    check "$description" "$actual" "$expected"

    if [[ "$actual" != "$expected" ]]; then
        log "$(printf '%s\n' "$output" | sed 's/^/    /')"
    fi
}

run_case "nothing to clean when not installed" "" "jq --rov" "" "jq@1.7.1"
for flag in --remove-old-version --remove-old-versions --rov -X; do
    run_case "single old version, removed with $flag" "1.6" "jq $flag" "" "jq@1.7.1"
done
run_case "multiple old versions, answer Y: remove all" "1.6 1.5 1.4" "jq --rov" "y
" "jq@1.7.1"
run_case "multiple old versions, answer N then pick 1 and 3" "1.6 1.5 1.4" "jq --rov" "n
1 3
" "jq@1.5 jq@1.7.1"
run_case "non-interactive (no input): delete none" "1.6 1.5" "jq --rov" "" "jq@1.5 jq@1.6 jq@1.7.1"
run_case "without --rov: keep all old versions" "1.6 1.5" "jq" "" "jq@1.5 jq@1.6 jq@1.7.1"
run_case "already latest: do not download again" "1.7.1" "jq" "" "jq@1.7.1"
run_case "already latest + --rov: only clean old versions" "1.7.1 1.6" "jq --rov" "" "jq@1.7.1"

section "Batch upgrade (--all)"

# run_all <description> "<pkg@ver ...>" "<arguments>" "<expected remaining bin directories>"
run_all() {
    local description="$1" installed="$2" arguments="$3" expected="$4"
    rm -rf "${BASE:?}/bin" "${BASE:?}/Shore"
    mkdir -p "$BASE/bin" "$BASE/Shore"
    local item name version
    for item in $installed; do
        name="${item%@*}"; version="${item#*@}"
        mkdir -p "$BASE/Shore/$name/$version"
        printf '#!/bin/sh\n' > "$BASE/Shore/$name/$version/$name"
    done

    LAST_OUTPUT="$(printf '' | STUB_LATEST=1.7.1 MACWAVE_TEST="$ROOT" \
        python3 "$WORK/harness.py" $arguments 2>&1)" || true

    local actual
    actual="$(cd "$BASE/Shore" && ls -1 2>/dev/null | while read -r n; do for v in "$n"/*; do [[ -d "$v" ]] && printf '%s@%s ' "$n" "${v##*/}"; done; done | sed 's/ $//')" || true
    check "$description" "$actual" "$expected"
    if [[ "$actual" != "$expected" ]]; then
        log "$(printf '%s\n' "$LAST_OUTPUT" | sed 's/^/    /')"
    fi
}

run_all "both packages upgrade to latest (old versions kept by default)" "jq@1.6 curl@1.0" "--all" "curl@1.0 curl@1.7.1 jq@1.6 jq@1.7.1"
run_all "short form -a equals --all" "jq@1.6 curl@1.0" "-a" "curl@1.0 curl@1.7.1 jq@1.6 jq@1.7.1"
run_all "old versions kept by default" "jq@1.6 jq@1.5 curl@1.0" "--all" "curl@1.0 curl@1.7.1 jq@1.5 jq@1.6 jq@1.7.1"
run_all "with -X every package cleans old versions (no per-package prompt even with several old ones)" "jq@1.6 jq@1.5 curl@1.0" "--all -X" "curl@1.7.1 jq@1.7.1"
run_all "clustered -aX is equivalent" "jq@1.6 curl@1.0" "-aX" "curl@1.7.1 jq@1.7.1"
run_all "packages already at the latest are untouched" "jq@1.7.1 curl@1.0" "--all" "curl@1.0 curl@1.7.1 jq@1.7.1"

if grep -q '1 upgraded, 1 already at the latest' <<< "$LAST_OUTPUT"; then
    pass "batch ends with a summary"
else
    fail "batch should end with a summary (actual: $(head -1 <<< "$LAST_OUTPUT"))"
fi

# Package name and --all are mutually exclusive: do not let "--all plus a name"
# look like "upgrade only this one".
run_all "--all together with a package name: refused" "jq@1.6" "--all jq" "jq@1.6"
if grep -q 'drop the package name' <<< "$LAST_OUTPUT"; then
    pass "--all vs package name conflict gives a reason"
else
    fail "--all vs package name conflict should say only one can be chosen"
fi

# One failing package must not drag the rest down: when curl is absent from the
# index, jq must still be upgraded.
rm -rf "${BASE:?}/bin" "${BASE:?}/Shore"; mkdir -p "$BASE/bin" "$BASE/Shore"
mkdir -p "$BASE/Shore/jq/1.6" "$BASE/Shore/zzz/1.0"
printf '#!/bin/sh\n' > "$BASE/Shore/jq/1.6/jq"
printf '#!/bin/sh\n' > "$BASE/Shore/zzz/1.0/zzz"
cat > "$WORK/fail_one.py" <<'PYEOF2'
import os, sys
os.environ["MACWAVE_TEST"] = os.environ["TEST_ROOT"]
sys.path[:0] = os.environ["MACWAVE_COMPONENT_PATHS"].split(os.pathsep)
import upgrader, pkginstaller, latest


def fake_install(command):
    name, version = [w for w in command.split() if "@" in w][0].split("@")
    target = (pkginstaller.PREFIX / "Shore" / name / version)
    target.mkdir(parents=True, exist_ok=True)
    (target / name).write_text("#!/bin/sh\n")


def fake_max(name, arch, timeout=30):
    if name == "zzz":
        raise SystemExit(1)
    return "1.7.1"


pkginstaller.fetch_max_version = fake_max
pkginstaller.fetch_common_fields = lambda n, a, timeout=30: {"bin_name": [n]}
pkginstaller.detect_arch = lambda: "arm64"
pkginstaller.handle_install = fake_install
upgrader.handle_install = fake_install
latest.fetch_names = lambda arch, timeout: None

try:
    upgrader.handle_upgrade("wave upgrade --all")
except SystemExit as request:
    raise SystemExit(request.code or 0)
PYEOF2
TEST_ROOT="$ROOT" MACWAVE_COMPONENT_PATHS="$(component_paths)" \
    python3 "$WORK/fail_one.py" > "$WORK/fail_one.log" 2>&1 && FAIL_ONE_RC=0 || FAIL_ONE_RC=$?
check "one package fails, the rest upgrade normally" \
    "$(cd "$BASE/Shore" && ls -1 2>/dev/null | while read -r n; do for v in "$n"/*; do [[ -d "$v" ]] && printf '%s@%s ' "$n" "${v##*/}"; done; done | sed 's/ $//')" "jq@1.6 jq@1.7.1 zzz@1.0"
if [[ "$FAIL_ONE_RC" -ne 0 ]]; then
    pass "a failing package makes the exit code non-zero"
else
    fail "a failing package should make the exit code non-zero"
fi
if grep -q 'could not upgrade zzz' "$WORK/fail_one.log"; then
    pass "the closing summary names the failed package"
else
    fail "the closing summary should name which package failed"
    log "$(sed 's/^/    /' "$WORK/fail_one.log")"
fi

section "Rejections and links"

# pkg@version and --ver must both be rejected, not silently turned into install.
RC=0
REJECT_OUT=$(printf '' | STUB_LATEST=1.7.1 MACWAVE_TEST="$ROOT" \
    python3 "$WORK/harness.py" jq@1.5 2>&1) || RC=$?
if grep -q 'always targets the latest version' <<< "$REJECT_OUT"; then
    pass "wave upgrade jq@1.5 is rejected"
else
    fail "wave upgrade jq@1.5 should be rejected"
fi

RC=0
REJECT_OUT=$(printf '' | STUB_LATEST=1.7.1 MACWAVE_TEST="$ROOT" \
    python3 "$WORK/harness.py" jq --ver 1.5 2>&1) || RC=$?
if grep -q 'is not accepted by upgrade' <<< "$REJECT_OUT"; then
    pass "wave upgrade --ver is rejected"
else
    fail "wave upgrade --ver should be rejected"
fi

# Both --no-link and its old name --unlink are rejected; the old name's error
# should mention the new name too.
for flag in --no-link --unlink; do
    RC=0
    REJECT_OUT=$(printf '' | STUB_LATEST=1.7.1 MACWAVE_TEST="$ROOT" \
        python3 "$WORK/harness.py" jq "$flag" 2>&1) || RC=$?
    if grep -q 'is not accepted by upgrade' <<< "$REJECT_OUT"; then
        pass "wave upgrade $flag is rejected"
    else
        fail "wave upgrade $flag should be rejected"
    fi
done

RC=0
REJECT_OUT=$(printf '' | STUB_LATEST=1.7.1 MACWAVE_TEST="$ROOT" \
    python3 "$WORK/harness.py" jq --unlink 2>&1) || RC=$?
if grep -q 'now called --no-link' <<< "$REJECT_OUT"; then
    pass "the wave upgrade --unlink error points out the new name"
else
    fail "the wave upgrade --unlink error does not mention --no-link"
fi

# Do not downgrade when the index is behind the machine.
rm -rf "${BASE:?}/Shore" "${BASE:?}/bin"; mkdir -p "$BASE/Shore" "$BASE/bin"
mkdir -p "$BASE/Shore/jq/1.9"; printf '#!/bin/sh\n' > "$BASE/Shore/jq/1.9/jq"
printf '' | STUB_LATEST=1.7.1 MACWAVE_TEST="$ROOT" \
    python3 "$WORK/harness.py" jq --rov > "$WORK/behind.log" 2>&1 || true
check "index behind the machine: no downgrade" "$(cd "$BASE/Shore" && ls -1 2>/dev/null | while read -r n; do for v in "$n"/*; do [[ -d "$v" ]] && printf '%s@%s ' "$n" "${v##*/}"; done; done | sed 's/ $//')" "jq@1.9"
if grep -q 'nothing was downloaded' "$WORK/behind.log"; then
    pass "when the index is behind it says 'nothing was downloaded'"
else
    fail "when the index is behind it should say nothing was downloaded"
    log "$(sed 's/^/    /' "$WORK/behind.log")"
fi

# After an upgrade the unversioned link must point at the new version.
rm -rf "${BASE:?}/Shore" "${BASE:?}/bin"; mkdir -p "$BASE/Shore" "$BASE/bin"
mkdir -p "$BASE/Shore/jq/1.6"; printf '#!/bin/sh\n' > "$BASE/Shore/jq/1.6/jq"
printf '' | STUB_LATEST=1.7.1 MACWAVE_TEST="$ROOT" \
    python3 "$WORK/harness.py" jq > /dev/null 2>&1 || true
check "the link points to the version just upgraded to" "$(readlink "$BASE/bin/jq" 2>/dev/null || true)" "../Shore/jq/1.7.1/jq"

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -gt 0 ]]; then
    exit 1
fi

log "All upgrade tests passed."
exit 0
