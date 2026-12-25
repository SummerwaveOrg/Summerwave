#!/bin/bash

# errorcode_test.bash
# Offline regression for failure classification codes (lib/errorcode.py).
#
# Why this is worth a test: the GUI branches on these codes ("network problem,
# retry" vs "no such name in the index, the user mistyped it" vs "they said no
# at the prompt"). A wrong code does not raise an error, it just makes the UI
# give completely unrelated advice -- harder to debug than no code at all.
#
# Pins three things:
#   1. shape: the error event of `--json-progress` always carries a code
#      (not only human text);
#   2. classification: network / not in index / wrong command line / user
#      declined each get the right code;
#   3. vocabulary: codes are unique and each has a description -- adding a code
#      without a description fails.

set -eEuo pipefail
set -x

# Language: English assertions, pinned locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8
export MACWAVE_ALLOW_UNSIGNED=1

TEST_DIR="/tmp/sw_errorcode_test"
RESULTS="$TEST_DIR/results/errorcode_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
PYTHON="${MACWAVE_PYTHON:-python3}"

WORK="$(cd "$(mktemp -d)" && pwd -P)"
HTTP_PID=""
cleanup() {
    if [[ -n "$HTTP_PID" ]]; then
        kill "$HTTP_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

# A fake index with only a package name list and no versions at all:
#   - name present but no versions -> "no version list in the index"
#   - name absent                  -> "no such package in the index", E_NOT_FOUND
INDEX="$WORK/index"
mkdir -p "$INDEX"
printf 'jq\n' > "$INDEX/versions"

PORT=$("$PYTHON" - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)
( cd "$INDEX" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
HTTP_PID=$!
for _ in $(seq 1 40); do
    curl -sf -o /dev/null "http://127.0.0.1:$PORT/versions" && break
    sleep 0.1
done

# A port nothing listens on, to produce "network unreachable"
DEAD_PORT=$("$PYTHON" - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)

wave() {
    env HOME="$WORK/home" \
        MACWAVE_TEST="$ROOT" \
        MACWAVE_ALLOW_UNSIGNED=1 \
        SUMMERWAVE_API_DOMAIN="$1" \
        "$PYTHON" "$BASE/lib/wave.py" "${@:2}" </dev/null
}

# code_of <log> -- take the code from the last error event
code_of() {
    "$PYTHON" - "$1" <<'PY'
import json, sys
codes = []
for line in open(sys.argv[1], encoding="utf-8"):
    line = line.strip()
    if not line:
        continue
    try:
        event = json.loads(line)
    except ValueError:
        continue
    if event.get("event") == "error":
        codes.append(event.get("code") or "")
print(codes[-1] if codes else "")
PY
}

check_code() {
    local label="$1" expected="$2" log="$3"
    local got
    got="$(code_of "$log")" || got=""
    if [[ "$got" == "$expected" ]]; then
        pass "$label -> $expected"
    else
        fail "${label} (expected ${expected}, got '${got}')"
        tail -3 "$log" | sed 's/^/      /'
    fi
}

section "Package not in the index"

LOG="$WORK/not-found.ndjson"
wave "http://127.0.0.1:$PORT" install no_such_package_xyz --json-progress >"$LOG" 2>"$WORK/err1" || true
check_code "package name does not exist" "E_NOT_FOUND" "$LOG"

section "Network unreachable"

LOG="$WORK/network.ndjson"
wave "http://127.0.0.1:$DEAD_PORT" install jq --json-progress --max-time=3s >"$LOG" 2>"$WORK/err2" || true
check_code "no one listening on the mirror port" "E_NETWORK" "$LOG"

section "Wrong command line"

LOG="$WORK/usage.ndjson"
wave "http://127.0.0.1:$PORT" install jq --bogus-flag --json-progress >"$LOG" 2>"$WORK/err3" || true
check_code "unknown flag" "E_USAGE" "$LOG"

LOG="$WORK/usage2.ndjson"
wave "http://127.0.0.1:$PORT" catalog extra --json >"$LOG" 2>"$WORK/err4" || true
# catalog's --json does not accept --json-progress, so progressjson gets no
# events; use another install syntax error instead: nothing after the @
LOG="$WORK/usage3.ndjson"
wave "http://127.0.0.1:$PORT" install 'jq@' --json-progress >"$LOG" 2>"$WORK/err5" || true
check_code "version missing after @" "E_USAGE" "$LOG"

section "User declines the prompt"

LOG="$WORK/declined.ndjson"
# --skip-ssl cannot ask anyone under --json-progress: without -y it is declined
wave "http://127.0.0.1:$PORT" install jq --skip-ssl --json-progress >"$LOG" 2>"$WORK/err6" || true
check_code "--skip-ssl with nobody to ask" "E_DECLINED" "$LOG"

section "Vocabulary is self-consistent"

RESULT=$("$PYTHON" - "$BASE" <<'PY'
import sys
from pathlib import Path

base = Path(sys.argv[1])
sys.path[:0] = [str(base / name) for name in
                ("lib", "config", "pkg", "net", "cli", "surfboard")]
import errorcode

codes = {name: getattr(errorcode, name) for name in dir(errorcode)
         if name.isupper() and isinstance(getattr(errorcode, name), str)}
values = list(codes.values())
problems = []
if len(values) != len(set(values)):
    problems.append("duplicate codes: %s" % sorted(values))
for name, value in codes.items():
    if not errorcode.DESCRIPTIONS.get(value):
        problems.append(f"{name} ({value}) has no description")
    if not value.startswith("E_"):
        problems.append(f"{name} code {value} does not start with E_")
print("; ".join(problems) if problems else "ok")
PY
) || RESULT=""
if [[ "$RESULT" == "ok" ]]; then
    pass "codes are unique, all documented, all start with E_"
else
    fail "$RESULT"
fi

section "Human output is unaffected"

set +x
RC=0
out=$(wave "http://127.0.0.1:$PORT" install no_such_package_xyz 2>&1) || RC=$?
set -x
case "$out" in
    *"no package named"*) pass "without --json-progress it is still human text" ;;
    *) fail "human output changed: ${out:0:120}" ;;
esac

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -eq 0 ]]; then
    log "All error code tests passed"
    exit 0
fi
exit 1
