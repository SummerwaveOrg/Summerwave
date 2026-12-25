#!/bin/bash

# uninstall_gate_test.bash
# Uninstall gate: refuse to delete a package that another package still depends on.
#
# Pins down four things:
#   - when the directory carries a .depped_* marker, uninstall is refused and
#     names the dependent;
#   - -F/--force overrides the gate;
#   - with no dependents, uninstall proceeds as usual;
#   - the old pkg_ / dep_ prefixed markers from before 0.1.0 are still honored
#     (machines that installed an older version still keep them).
#
# Fully offline: only directories and marker files are created in the sandbox;
# nothing is downloaded.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_uninstall_gate_test"
RESULTS="$TEST_DIR/results/uninstall_gate_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

# shellcheck source=../scripts/components.sh
source "$REPO_DIR/scripts/components.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var"
copy_components "$BASE/" > /dev/null
printf "MACWAVE_VERSION='0.1.0'\n" > "$BASE/var/config.sh"

export MACWAVE_TEST="$ROOT"

wave() { "$PYTHON" "$REPO_DIR/lib/wave.py" "$@" 2>&1; }

# A dependency directory plus a marker left by its dependent.
make_dep() {
    # make_dep <name> <version> [marker]
    local name="$1" version="$2" mark="${3:-}"
    mkdir -p "$BASE/Shore/$name/$version"
    if [[ -n "$mark" ]]; then
        : > "$BASE/Shore/$name/$version/.depped_$mark"
    fi
}

section "No dependents: uninstall proceeds as usual"
make_dep orphan 1.0
RC=0
OUT=$(wave uninstall orphan@1.0) || RC=$?
if [[ "$RC" -eq 0 ]] && [[ ! -d "$BASE/Shore/orphan/1.0" ]]; then
    pass "uninstall succeeds when there is no marker"
else
    fail "expected uninstall to succeed (rc=${RC}): $OUT"
fi

section "With a dependent: uninstall is refused"
make_dep oniguruma 6.9.9 "wget@1.25.0"
RC=0
OUT=$(wave uninstall oniguruma@6.9.9) || RC=$?
if [[ "$RC" -ne 0 ]] && [[ -d "$BASE/Shore/oniguruma/6.9.9" ]]; then
    pass "uninstall is refused while a dependent exists"
else
    fail "expected refusal (rc=${RC}): $OUT"
fi
if echo "$OUT" | grep -q "wget@1.25.0"; then
    pass "the refusal names the dependent"
else
    fail "the refusal does not name the dependent: $OUT"
fi
if echo "$OUT" | grep -q "force"; then
    pass "the refusal offers --force as the way out"
else
    fail "the refusal does not mention --force: $OUT"
fi

section "-F overrides the gate"
RC=0
OUT=$(wave uninstall oniguruma@6.9.9 -F) || RC=$?
if [[ "$RC" -eq 0 ]] && [[ ! -d "$BASE/Shore/oniguruma/6.9.9" ]]; then
    pass "-F really removes the package"
else
    fail "-F should remove the package (rc=${RC}): $OUT"
fi
if echo "$OUT" | grep -qi "still required"; then
    pass "-F still prints a warning"
else
    fail "-F should keep the warning: $OUT"
fi

section "Old-format markers are still honored"
make_dep libidn2 2.3.8 "pkg_wget@1.25.0"
RC=0
OUT=$(wave uninstall libidn2@2.3.8) || RC=$?
if [[ "$RC" -ne 0 ]] && [[ -d "$BASE/Shore/libidn2/2.3.8" ]]; then
    pass "a pkg_-prefixed old marker still blocks uninstall"
else
    fail "the old-format marker was not recognized (rc=${RC}): $OUT"
fi
if echo "$OUT" | grep -q "wget@1.25.0" && ! echo "$OUT" | grep -q "pkg_wget"; then
    pass "the prefix from the old marker is stripped"
else
    fail "the old marker is displayed wrongly: $OUT"
fi

section "--force long form"
make_dep ncurses 6.6 "jq@1.8.2"
wave uninstall ncurses@6.6 --force > /dev/null || true
if [[ ! -d "$BASE/Shore/ncurses/6.6" ]]; then
    pass "--force is equivalent to -F"
else
    fail "--force had no effect"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -eq 0 ]]; then
    log "All uninstall gate checks passed"
    exit 0
else
    log "uninstall gate: $FAILED failed"
    exit 1
fi
