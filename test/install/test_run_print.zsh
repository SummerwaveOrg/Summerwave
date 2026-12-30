#!/usr/bin/env zsh

# test_run_print.zsh
# End-to-end check: install the `test_run_print` package from the index and run
# the installed command.
#
# Network: this is a real install, so it reads the index and the artifact through
# the configured SeaLane / Bottle domains. It is not an offline test.
#
# The install root is isolated with SUMMERWAVE_TEST, so the real /opt/macwave is
# never touched.

set -eEuo pipefail
set -x

# Pin the language so wave speaks English instead of following the developer locale.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="${0:A:h}"
REPO_DIR="${SCRIPT_DIR:h:h}"
PYTHON=${PYTHON:-python3}

TEST_DIR="/tmp/sw_test_run_print"
RESULTS="$TEST_DIR/results/test_run_print.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { print -r -- "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

# 隔离安装根：把运行时组件拷进临时树并放一份状态文件，再用 SUMMERWAVE_TEST 把
# wave 指过去。组件清单的读取要借 bash —— components.sh 用 BASH_SOURCE 定位，
# zsh 里直接 source 会拿到空路径。
ROOT="$TEST_DIR/root"
set +x
BASE="$(/bin/bash -c 'source "$1"; sandbox_prefix "$2"' _ "$REPO_DIR/scripts/components.sh" "$ROOT")"
set -x
mkdir -p "$BASE/var"
/bin/bash -c 'source "$1"; copy_components "$2"' _ "$REPO_DIR/scripts/components.sh" "$BASE"
printf "MACWAVE_VERSION='0.0.0'\n" > "$BASE/var/config.sh"
export SUMMERWAVE_TEST="$ROOT"

run_wave() { "$PYTHON" "$REPO_DIR/lib/wave.py" "$@" </dev/null; }

section "wave --prefix reports the isolated install root"
set +x
RC=0
PREFIX_OUT="$(run_wave --prefix 2>&1)" || RC=$?
set -x
if (( RC == 0 )) && [[ "$PREFIX_OUT" == "$BASE" ]]; then
    pass "wave --prefix is the isolated install root"
else
    fail "wave --prefix was wrong (rc=${RC}): ${PREFIX_OUT}"
fi

section "wave -V --raw --test reports a version"
set +x
RC=0
VERSION_OUT="$(run_wave -V --raw --test 2>&1)" || RC=$?
set -x
if (( RC == 0 )) && [[ "$VERSION_OUT" == "Summerwave "* ]]; then
    pass "wave -V --raw --test prints the version line"
else
    fail "wave -V --raw --test failed (rc=${RC}): ${VERSION_OUT}"
fi

section "install test_run_print"
set +x
RC=0
INSTALL_OUT="$(run_wave install test_run_print --raw 2>&1)" || RC=$?
set -x
if (( RC == 0 )); then
    pass "wave install test_run_print exits 0"
else
    fail "wave install test_run_print failed (rc=${RC}): $(printf '%s' "$INSTALL_OUT" | tail -5)"
fi
if [[ -e "$BASE/bin/test_run_print" ]]; then
    pass "the command link bin/test_run_print exists"
else
    fail "bin/test_run_print is missing"
fi
if [[ -d "$BASE/Shore/test_run_print" ]]; then
    pass "the install tree Shore/test_run_print exists"
else
    fail "Shore/test_run_print is missing"
fi

section "run the installed test_run_print"
set +x
RC=0
RUN_OUT="$("$BASE/bin/test_run_print" 2>&1)" || RC=$?
set -x
EXPECTED="Successfully execute and print!"
if (( RC == 0 )) && [[ "$RUN_OUT" == "$EXPECTED" ]]; then
    pass "the installed command prints the expected line"
else
    fail "the installed command was wrong (rc=${RC}): ${RUN_OUT}"
fi

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if (( FAILED != 0 )); then
    log "test_run_print checks failed"
    exit 1
fi
log "All test_run_print checks passed"
