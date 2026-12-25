#!/bin/bash

# json_progress_test.bash
# `--json-progress`: the install process must be **pure NDJSON** (one JSON object per line).
#
# Pins four things:
#   1. every line on stdout parses back with json.loads, and no line is human text;
#   2. events appear in plan -> step -> progress -> done order (progress total > 0,
#      and percent falls in 0-100);
#   3. on failure there is an error event, and the exit code is still nonzero (events do
#      not replace the exit code);
#   4. giving --json-progress to a read-only command (list) is rejected, and says which
#      commands it belongs to.
#
# Fully offline: both the fake index and fake mirror run on 127.0.0.1, never touching a
# real install.

# Language: wave switches to Chinese based on locale / system preferred language, so
# English assertions drift with the developer's system language. Pin it to English here.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
WAVE_SRC="$REPO_DIR/lib/wave.py"

TEST_DIR="/tmp/sw_json_progress"
RESULTS="$TEST_DIR/results/json_progress.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

WAVE_MARK=$'\360\237\214\212'

set +x
WORK=$(mktemp -d "${TMPDIR:-/tmp}/json_progress_test.XXXXXX")
set -x
HTTP_PID=""
cleanup() {
    if [[ -n "$HTTP_PID" ]]; then
        kill "$HTTP_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

# -------------------- sandbox --------------------

HOME_DIR="$WORK/home"
TEST_ROOT="$WORK/root"
mkdir -p "$HOME_DIR" "$TEST_ROOT"
export MACWAVE_TEST="$TEST_ROOT"
set +x
BASE="$(sandbox_prefix "$TEST_ROOT")"
set -x
mkdir -p "$BASE/var" "$BASE/downloads/tmp" "$BASE/bin" "$BASE/Shore"
copy_components "$BASE/" >/dev/null
printf "MACWAVE_VERSION='4.99.0'\n" > "$BASE/var/config.sh"

set +x
BOTTLE_TAG="$(host_bottle_tag)"
set -x

# -------------------- fake index and fake mirror --------------------

MIRROR="$WORK/mirror"
INDEX="$MIRROR/index"
BOTTLE="$MIRROR/bottle"
mkdir -p "$INDEX/hello" "$BOTTLE/hello"

# Payload: a bare executable (no extension) with the same name as the index file field.
PAYLOAD="$BOTTLE/hello/hello@1.0.$BOTTLE_TAG"
printf '#!/bin/sh\necho hello\n' > "$PAYLOAD"
chmod +x "$PAYLOAD"
set +x
SHA=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$PAYLOAD")
set -x

printf 'hello\n' > "$INDEX/versions"
printf '_hello@1.0.%s\n_hello@common\n' "$BOTTLE_TAG" > "$INDEX/hello/versions"
cat > "$INDEX/hello/_hello@common" <<'EOF'
kind: "pkg"
des: "Test package for --json-progress"
hom: "https://example.invalid/hello"
lic: "MIT"
aut: "tests"
bin_name: "hello"
EOF
cat > "$INDEX/hello/_hello@1.0.$BOTTLE_TAG" <<EOF
sha256: "$SHA"
file: "hello-darwin-arm64"
url: "https://example.invalid/hello"
min_os: "12.0"
EOF

set +x
PORT=$(python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)
set -x
( cd "$MIRROR" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
HTTP_PID=$!
for _ in {1..40}; do
    if curl -sf -o /dev/null "http://127.0.0.1:$PORT/index/versions"; then break; fi
    sleep 0.1
done

wave() {
    env -u SUMMERWAVE_DEPS_DOMAIN \
        HOME="$HOME_DIR" \
        MACWAVE_TEST="$TEST_ROOT" \
        SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT/index" \
        SUMMERWAVE_BOTTLE_DOMAIN="http://127.0.0.1:$PORT/bottle" \
        python3 "$BASE/lib/wave.py" "$@"
}

# -------------------- success path --------------------

section "Successful install: stdout is NDJSON only"

EVENTS="$WORK/events.ndjson"
ERRLOG="$WORK/stderr.txt"
if wave install hello --json-progress >"$EVENTS" 2>"$ERRLOG"; then
    pass "install --json-progress exit code 0"
else
    fail "install --json-progress failed; first 400 chars of stderr: $(head -c 400 "$ERRLOG")"
fi

if [ -s "$EVENTS" ]; then
    pass "stdout has events"
else
    fail "stdout is completely empty"
fi

set +x
problems=$(python3 - "$EVENTS" <<'PY'
import json, sys

lines = [line for line in open(sys.argv[1], encoding="utf-8").read().splitlines() if line.strip()]
problems = []
events = []
for number, line in enumerate(lines, 1):
    try:
        event = json.loads(line)
    except json.JSONDecodeError as error:
        problems.append(f"line {number} is not JSON ({error}): {line[:80]}")
        continue
    if not isinstance(event, dict) or "event" not in event:
        problems.append(f"line {number} has no event field: {line[:80]}")
        continue
    events.append(event)

kinds = [event["event"] for event in events]
if not events:
    problems.append("no events at all")
else:
    if kinds[0] != "plan":
        problems.append(f"first event should be plan, got {kinds[0]}")
    if "plan" in kinds and "steps" not in events[0]:
        problems.append("plan event has no steps")
    for wanted in ("step", "progress", "done"):
        if wanted not in kinds:
            problems.append(f"missing {wanted} event (actual: {kinds})")

progress = [event for event in events if event["event"] == "progress"]
if progress:
    if not all(event.get("total") for event in progress):
        problems.append("progress event has empty total -- GUI cannot draw progress")
    bad = [event for event in progress
           if not isinstance(event.get("percent"), int) or not 0 <= event["percent"] <= 100]
    if bad:
        problems.append(f"percent out of range or not an integer: {bad[:2]}")
else:
    problems.append("no progress event")

done = [event for event in events if event["event"] == "done"]
if done:
    if done[-1].get("package") != "hello" or done[-1].get("version") != "1.0":
        problems.append(f"done event content is wrong: {done[-1]}")
else:
    problems.append("no done event")

if "error" in kinds:
    problems.append(f"successful install emitted an error event: {[e for e in events if e['event'] == 'error'][:1]}")

print("; ".join(problems))
PY
) || true
set -x
if [ -z "$problems" ]; then
    pass "event stream structure is correct (plan/step/progress/done, no error)"
else
    fail "$problems"
fi

if grep -qF "$WAVE_MARK" "$EVENTS"; then
    fail "human output leaked into stdout (contains the wave mark)"
else
    pass "human output did not leak into stdout"
fi

if [ -x "$BASE/bin/hello" ]; then
    pass "package was actually installed (bin/hello executable)"
else
    fail "package was not installed (bin/hello missing or not executable)"
fi

# -------------------- failure path --------------------

section "Failure: error event + nonzero exit code"

FAIL_LOG="$WORK/fail.ndjson"
FAIL_ERR="$WORK/fail.stderr"
RC=0
wave install no_such_package_xyz --json-progress >"$FAIL_LOG" 2>"$FAIL_ERR" || RC=$?
if [ "$RC" -ne 0 ]; then
    pass "nonzero exit code on failure (${RC})"
else
    fail "exit code was 0 on failure"
fi

set +x
problems=$(python3 - "$FAIL_LOG" <<'PY'
import json, sys

lines = [line for line in open(sys.argv[1], encoding="utf-8").read().splitlines() if line.strip()]
problems = []
errors = []
for number, line in enumerate(lines, 1):
    try:
        event = json.loads(line)
    except json.JSONDecodeError as error:
        problems.append(f"line {number} is not JSON ({error}): {line[:80]}")
        continue
    if event.get("event") == "error":
        errors.append(event)

if not errors:
    problems.append("no error event")
elif not errors[-1].get("message"):
    problems.append("error event has no message")
elif not errors[-1].get("code"):
    problems.append("error event has no code (the UI can only match on text)")
print("; ".join(problems))
PY
) || true
set -x
if [ -z "$problems" ]; then
    pass "failure emits an error event with message and code"
else
    fail "$problems"
fi

# -------------------- read-only command rejects the flag --------------------

section "list does not accept --json-progress"

rc=0
set +x
out=$(wave list --json-progress 2>&1) || rc=$?
set -x
if [ "$rc" -ne 0 ]; then
    pass "wave list --json-progress is rejected"
else
    fail "wave list --json-progress unexpectedly succeeded: $out"
fi
case "$out" in
    *"only applies to"*) pass "the hint says which commands it belongs to" ;;
    *) fail "the hint does not say the scope: $out" ;;
esac

# -------------------- help lists the flag --------------------

section "Help"

set +x
help_out=$(wave install --help 2>&1) || true
set -x
case "$help_out" in
    *"--json-progress"*) pass "install --help lists --json-progress" ;;
    *) fail "install --help does not list --json-progress" ;;
esac

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All --json-progress checks passed"
