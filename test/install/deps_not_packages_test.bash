#!/bin/bash

# deps_not_packages_test.bash
# "A dependency is not a package" must hold on all three bulk paths.
#
# Since 0.1.0 packages and dependencies share the same layout
# (Shore/<name>/<version>/), and the only difference is the `requested` flag in
# the receipt Note. Without filtering, the consequence is not "a bit more work"
# but:
#
#   wave upgrade --all  treats gettext / libcxx / zlib as packages to upgrade,
#                       and they are not in the package index -- a string of
#                       "no package named 'icu'"
#   wave reinstall gettext
#                       pkginstaller reports the expected field is missing while
#                       "reading package metadata" (a dependency's _@common only
#                       has dep_name, no bin_name)
#
# This test runs the real Python-side functions directly (no network, no
# installs) and pins down three things:
#   1. installed_bin_names() returns only user-installed packages by default,
#      and everything with the parameter;
#   2. old directories without a Note still count as "user-installed" (they must
#      not silently disappear);
#   3. reinstaller._is_dependency reads the requested flag from the Note.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_deps_not_packages_test"
RESULTS="$TEST_DIR/results/deps_not_packages_test.log"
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

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

section "Build a fake install tree"
# MACWAVE_TEST maps the whole / under the test root, so PAYLOAD lands at
# <root>/opt/macwave/Shore (macOS) or <root>/home/linuxwave/.linuxwave/Shore
# (Linux). Do not guess the platform here; ask configpaths for the real path.
SHORE=$(cd "$REPO_DIR" && MACWAVE_TEST="$WORK/root" "$PYTHON" - <<'PY'
import pathlib, sys
repo = pathlib.Path.cwd()
for part in ("scripts", "config", "lib", "net", "pkg", "surfboard", "cli"):
    sys.path.insert(0, str(repo / part))
import configpaths
print(configpaths.payload_root())
PY
) || SHORE=""
if [[ -z "$SHORE" ]]; then
    fail "could not get payload_root()"
    exit 1
fi
log "  Shore = $SHORE"

mk() {   # mk <name> <version> <requested|none>
    local name="$1" version="$2" requested="$3"
    mkdir -p "$SHORE/$name/$version"
    if [[ "$requested" != "none" ]]; then
        printf '{"schema":1,"name":"%s","version":"%s","arch":"arm64","requested":%s,"linked":true,"tree":false}\n' \
            "$name" "$version" "$requested" > "$SHORE/$name/$version/Note"
    fi
}

mk jq        1.8.2  true
mk fzf       0.75.0 true
mk gettext   0.21.0 false
mk libcxx    17.0.6 false
mk legacy    0.1.0  none      # old install: no Note

run() {
    ( cd "$REPO_DIR" && MACWAVE_TEST="$WORK/root" "$PYTHON" - <<'PY'
import pathlib, sys
repo = pathlib.Path.cwd()
for part in ("scripts", "config", "lib", "net", "pkg", "surfboard", "cli"):
    sys.path.insert(0, str(repo / part))
import latest
import reinstaller

print("requested=" + ",".join(latest.installed_bin_names()))
print("all=" + ",".join(latest.installed_bin_names(only_requested=False)))
for name, version in (("gettext", "0.21.0"), ("jq", "1.8.2"), ("legacy", "0.1.0")):
    print(f"dep:{name}=" + ("yes" if reinstaller._is_dependency(name, version) else "no"))
PY
    )
}

RC=0
OUT=$(run 2>&1) || RC=$?
if [[ "$RC" -ne 0 ]]; then
    fail "Python-side call failed: $(printf '%s' "$OUT" | tail -2)"
    log "$OUT"
    exit 1
fi

section "Bulk paths only look at user-installed packages"
REQ=$(printf '%s\n' "$OUT" | sed -n 's/^requested=//p')
if [[ "$REQ" == "fzf,jq,legacy" ]]; then
    pass "installed_bin_names() skips dependencies and keeps old dirs without a Note (${REQ})"
else
    fail "default set is wrong: expected fzf,jq,legacy, got $REQ"
fi

ALL=$(printf '%s\n' "$OUT" | sed -n 's/^all=//p')
if [[ "$ALL" == "fzf,gettext,jq,legacy,libcxx" ]]; then
    pass "only_requested=False still sees everything (${ALL})"
else
    fail "full set is wrong: got $ALL"
fi

section "reinstall tells dependencies and packages apart"
if printf '%s\n' "$OUT" | grep -qx "dep:gettext=yes"; then
    pass "gettext is recognized as a dependency (goes to depsinstaller, never asks for bin_name)"
else
    fail "gettext was not recognized as a dependency"
fi

if printf '%s\n' "$OUT" | grep -qx "dep:jq=no"; then
    pass "jq is recognized as a package"
else
    fail "jq was misclassified as a dependency"
fi

if printf '%s\n' "$OUT" | grep -qx "dep:legacy=no"; then
    pass "an old dir without a Note is treated as a package"
else
    fail "an old dir without a Note was misclassified as a dependency"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -eq 0 ]]; then
    log "All dependency/package separation checks passed"
    exit 0
else
    exit 1
fi
