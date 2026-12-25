#!/bin/bash

# format_test.bash
# Installs each of ten archive-format sample packages, runs it, then uninstalls it.

# Pin the language so wave speaks English instead of following the developer locale.
set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8


TEST_DIR="/tmp/sw_format_test"
RESULTS="$TEST_DIR/results/format_test.log"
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
WAVE_BIN="$REPO_DIR/lib/wave.py"

if [[ ! -f "$WAVE_BIN" ]]; then
    log "FAIL: wave.py not found at $WAVE_BIN"
    exit 1
fi

# Sandbox: this test really installs and uninstalls, so it must run in its own
# tree instead of touching a real installation.
SANDBOX_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/format_test.XXXXXX")"

trap 'rm -rf "$SANDBOX_ROOT"' EXIT
sandbox_install_tree "$SANDBOX_ROOT"
PREFIX="$SANDBOX_BASE"
PAYLOAD_DIR="$PREFIX/Shore"
# Links live under bin/ (links/ was merged into it); installed trees live under
# Shore/<package>/<version>/.
BIN_DIR="$PREFIX/bin"

PKGS=(
    "test_bin_no_ext|no-extension"
    "test_bin_zip|.zip"
    "test_bin_targz|.tar.gz"
    "test_bin_tarbz2|.tar.bz2"
    "test_bin_tarxz|.tar.xz"
    "test_bin_tar|.tar"
    "test_bin_gz|.gz"
    "test_bin_bz2|.bz2"
    "test_bin_xz|.xz"
    "test_bin_conda|.conda"
)

# This is a real-index regression: every sample package exists in the live
# index. The index host (raw.githubusercontent.com) is unreachable now and
# then; when that happens the failure is the network, not the format. Probe
# once first (the same first step install takes), and skip clearly if it fails.
INDEX_BASE="$(
    PYTHONPATH="$(component_paths)" python3 - "$REPO_DIR/lib" <<'PROBE_PY'
import sys

sys.path.insert(0, sys.argv[1])
import domains

print(domains.domain("api") or "https://raw.githubusercontent.com/SummerwaveOrg/SeaLane/HEAD")
PROBE_PY
)"
PROBE_PKG="${PKGS[0]%%|*}"
PROBE_OK=no
for _ in 1 2 3; do
    if curl -fsS --max-time 15 "$INDEX_BASE/$PROBE_PKG/_${PROBE_PKG}@common" > /dev/null 2>&1; then
        PROBE_OK=yes
        break
    fi
    sleep 2
done
if [[ "$PROBE_OK" != "yes" ]]; then
    section "Package index probe"
    log "SKIP: the package index is unreachable (this test needs the real one)."
    log "===CONTENT==="
    log "Passed: $PASSED"
    log "Failed: $FAILED"
    exit 0
fi

for entry in "${PKGS[@]}"; do
    IFS='|' read -r pkg fmt <<< "$entry"
    section "$pkg ($fmt)"

    if ! python3 "$WAVE_BIN" install "${pkg}@1.0"; then
        fail "install ${pkg}@1.0"
        continue
    fi

    PKG_DIR="$PAYLOAD_DIR/${pkg}/1.0"
    if [[ ! -x "$PKG_DIR/${pkg}" ]]; then
        fail "Shore/${pkg}/1.0/${pkg} not executable"
        python3 "$WAVE_BIN" uninstall "${pkg}@1.0" || true
        continue
    fi

    if [[ ! -L "$BIN_DIR/${pkg}" ]]; then
        fail "install did not create the unversioned link bin/${pkg}"
        python3 "$WAVE_BIN" uninstall "${pkg}@1.0" || true
        continue
    fi

    if [[ ! -x "$BIN_DIR/${pkg}" ]]; then
        fail "bin/${pkg} not executable"
        python3 "$WAVE_BIN" uninstall "${pkg}@1.0" || true
        continue
    fi

    OUTPUT=$("$BIN_DIR/${pkg}")
    if [[ "$OUTPUT" != *"Test Successful! ($fmt)"* ]]; then
        fail "unexpected output: $OUTPUT"
    else
        pass "$pkg"
    fi

    python3 "$WAVE_BIN" uninstall "${pkg}@1.0" || true
done

section "install --no-link"
if python3 "$WAVE_BIN" install "test_bin_zip@1.0" --no-link </dev/null >/dev/null 2>&1; then
    if [[ -L "$BIN_DIR/test_bin_zip" ]]; then
        fail "install --no-link created bin/test_bin_zip"
    else
        pass "install --no-link skipped the unversioned link"
    fi
    if [[ -L "$BIN_DIR/test_bin_zip@1.0" ]]; then
        pass "install --no-link still created the versioned link"
    else
        fail "install --no-link skipped the versioned link bin/test_bin_zip@1.0"
    fi
    python3 "$WAVE_BIN" uninstall "test_bin_zip@1.0" >/dev/null 2>&1 || true
else
    fail "install test_bin_zip@1.0 --no-link"
fi

TOTAL=$(( ${#PKGS[@]} + 1 ))
log "===CONTENT==="
log "Passed: $PASSED / $TOTAL"
log "Failed: $FAILED / $TOTAL"

if [[ "$FAILED" -gt 0 ]]; then
    exit 1
fi

exit 0
