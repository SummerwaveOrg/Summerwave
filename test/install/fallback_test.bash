#!/bin/bash

# fallback_test.bash
# The fallback contract for "the mirror does not have this version", plus each
# mirror's retention policy.
#
# Both are tested together because they are a pair:
#   - the retention policy (scripts/prune_payloads.py) keeps only the artifacts
#     of the latest N versions on the mirror;
#   - whether a pruned version can still be installed depends on the client
#     fallback -- but the fallback gets bytes that do not match the sha256 in
#     the index (the server repackaged them), so it MUST ask the user, and if
#     it cannot ask it must not downgrade.
#
# What is proven here is the decision and the trade-off, not a full install:
# the network part is played with a local http.server.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_fallback_test"
RESULTS="$TEST_DIR/results/fallback_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"
# shellcheck source=../scripts/components.sh
source "$REPO_DIR/scripts/components.sh"

FAILED=0
PASSED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected $3, got $2)"; fi; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
SERVER_PID=""
cleanup() {
    if [[ -n "$SERVER_PID" ]]; then
        kill "$SERVER_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

section "resolve_payload decides whether fallback is possible"

out=$(MACWAVE_TEST="$ROOT" SUMMERWAVE_BOTTLE_DOMAIN="http://127.0.0.1:9/bottle" \
      "$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/pkg', '$BASE/net', '$BASE/cli', '$BASE/surfboard']
import domains

def probe(label, domain_value, upstream):
    import os
    if domain_value is None:
        os.environ.pop('SUMMERWAVE_BOTTLE_DOMAIN', None)
    else:
        os.environ['SUMMERWAVE_BOTTLE_DOMAIN'] = domain_value
    payload = domains.resolve_payload('bottle', 'jq', '1.8.2', 'arm64', 'jq.tar.gz',
                                      upstream_url=upstream)
    print(label, payload['can_fall_back'], bool(payload['upstream']))

probe('custom+https', 'http://127.0.0.1:9/bottle', 'https://example.com/jq.tar.gz')
probe('official+https', None, 'https://example.com/jq.tar.gz')
probe('custom+http', 'http://127.0.0.1:9/bottle', 'http://example.com/jq.tar.gz')
probe('custom+none', 'http://127.0.0.1:9/bottle', '')
" 2>&1) || true
check "custom mirror + https upstream -> can fall back" \
    "$(echo "$out" | grep '^custom+https' | awk '{print $2 $3}' || true)" "TrueTrue"
check "official source (no mirror) -> no fallback" \
    "$(echo "$out" | grep '^official+https' | awk '{print $2 $3}' || true)" "FalseTrue"
check "upstream is plain http -> address is dropped" \
    "$(echo "$out" | grep '^custom+http ' | awk '{print $2 $3}' || true)" "FalseFalse"
check "record has no upstream address -> no fallback" \
    "$(echo "$out" | grep '^custom+none' | awk '{print $2 $3}' || true)" "FalseFalse"

section "Fallback must ask the user"

ask() {
    local mode="$1" answer="$2"
    MACWAVE_TEST="$ROOT" MODE="$mode" ANSWER="$answer" "$PYTHON" - <<PY 2>&1 || true
import sys
sys.path[:0] = ["$BASE/lib", "$BASE/config", "$BASE/pkg", "$BASE/net",
                "$BASE/cli", "$BASE/surfboard"]
import consent, progressjson, silent
import pkginstaller

mode = "$mode"
if mode == "silent":
    silent.set_silent(True)
elif mode == "progress":
    progressjson.enable()
elif mode == "yes":
    consent.configure(True)
elif mode == "no":
    consent.configure(False, refuse=True)

import io
sys.stdin = io.StringIO("$answer")
# Always write to stderr: --json-progress points fd 1 at /dev/null (by design)
print("RESULT", pkginstaller.confirm_upstream_fallback("jq", "1.8.2", "https://example.com/jq.tar.gz"),
      file=sys.stderr)
PY
}

check "answer y -> fallback accepted" "$(ask plain 'y' | grep -o 'RESULT.*' || true)" "RESULT True"
check "answer n -> fallback refused" "$(ask plain 'n' | grep -o 'RESULT.*' || true)" "RESULT False"
check "enter (default N) -> refused" "$(ask plain '' | grep -o 'RESULT.*' || true)" "RESULT False"
check "-y / --yes -> accepted without asking" "$(ask yes 'n' | grep -o 'RESULT.*' || true)" "RESULT True"
check "-s silent, cannot ask -> refused" "$(ask silent 'y' | grep -o 'RESULT.*' || true)" "RESULT False"
check "--no refused in advance -> refused without asking" "$(ask no 'y' | grep -o 'RESULT.*' || true)" "RESULT False"
check "--json-progress, cannot ask -> refused" "$(ask progress 'y' | grep -o 'RESULT.*' || true)" "RESULT False"

section "Mirror liveness probe looks only at 404"

mkdir -p "$WORK/serve/bottle/jq" "$WORK/empty"
printf 'hello\n' > "$WORK/serve/bottle/jq/jq@1.8.2.macos-arm64.tar.bz2"
# Reserve a free port before starting the server: `http.server 0` writes the
# real port to the log, and the log is buffered, so waiting for it to appear
# makes this step nondeterministic (and needs parsing the log format).
PORT=$("$PYTHON" -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
(
    cd "$WORK/serve" && exec "$PYTHON" -u -m http.server "$PORT" --bind 127.0.0.1
) > "$WORK/serve.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do
    if "$PYTHON" -c "
import socket, sys
s = socket.socket()
s.settimeout(0.2)
sys.exit(0 if s.connect_ex(('127.0.0.1', $PORT)) == 0 else 1)"; then
        break
    fi
    sleep 0.1
done
if [[ -z "${PORT:-}" ]]; then
    fail "the local http.server did not start; skipping the liveness assertions"
else
    probe_out=$(MACWAVE_TEST="$ROOT" "$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/pkg', '$BASE/net', '$BASE/cli', '$BASE/surfboard']
import pkginstaller
present = 'http://127.0.0.1:$PORT/bottle/jq/jq@1.8.2.macos-arm64.tar.bz2'
absent = 'http://127.0.0.1:$PORT/bottle/jq/jq@9.9.9.macos-arm64.tar.bz2'
print('present', pkginstaller.mirror_has_payload(present, {'proxy': '', 'timeout': None}))
print('absent', pkginstaller.mirror_has_payload(absent, {'proxy': '', 'timeout': None}))
" 2>&1) || true
    check "file present -> reported present" "$(echo "$probe_out" | grep '^present' | awk '{print $2}' || true)" "True"
    check "404 -> reported absent" "$(echo "$probe_out" | grep '^absent' | awk '{print $2}' || true)" "False"
    kill "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
fi

section "Retention policy prunes only old versions and never touches deps"

MIRROR="$WORK/mirror"
mkdir -p "$MIRROR/bottle/jq" "$MIRROR/bottle/dua" "$MIRROR/deps/libz"
for v in 1.6 1.7.1 1.8.2 1.9.0; do
    : > "$MIRROR/bottle/jq/jq@$v.macos-arm64.tar.bz2"
done
for v in 3.0.3 3.1.0 3.1.1; do
    : > "$MIRROR/bottle/dua/dua@$v.linux-amd64.tar.bz2"
done
: > "$MIRROR/deps/libz/libz@1.3.2.macos-arm64.tar.bz2"

"$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$MIRROR" --keep-versions 2 >/dev/null 2>&1 || true
check "jq keeps only the latest two" \
    "$(find "$MIRROR/bottle/jq" -type f -name '*.tar.bz2' | wc -l | tr -d ' ')" "2"
check "the survivors are 1.8.2 and 1.9.0" \
    "$(find "$MIRROR/bottle/jq" -type f -name '*.tar.bz2' -exec basename {} \; | sort | tr '\n' ' ')" \
    "jq@1.8.2.macos-arm64.tar.bz2 jq@1.9.0.macos-arm64.tar.bz2 "
check "another package follows the same rule" \
    "$(find "$MIRROR/bottle/dua" -type f -name '*.tar.bz2' | wc -l | tr -d ' ')" "2"
check "deps is not pruned at all" \
    "$(find "$MIRROR/deps" -type f | wc -l | tr -d ' ')" "1"
check "keep-versions 1 keeps only the newest" \
    "$("$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$MIRROR" --keep-versions 1 >/dev/null 2>&1 || true; \
       find "$MIRROR/bottle/jq" -type f -name '*.tar.bz2' -exec basename {} \; | tr -d '\n')" \
    "jq@1.9.0.macos-arm64.tar.bz2"
check "keep-versions 0 is rejected (0 means no pruning, the caller skips it)" \
    "$(rc=0; "$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$MIRROR" --keep-versions 0 >/dev/null 2>&1 || rc=$?; echo $rc)" "2"

section "Per-package overrides (large artifacts are kept fewer)"

BIGMIRROR="$WORK/mirror-big"
mkdir -p "$BIGMIRROR/bottle/ollama" "$BIGMIRROR/bottle/jq"
for v in 0.40.11 0.40.21 0.40.22; do
    : > "$BIGMIRROR/bottle/ollama/ollama@$v.linux-amd64.tar.bz2"
done
for v in 1.7 1.8 1.9; do
    : > "$BIGMIRROR/bottle/jq/jq@$v.macos-arm64.tar.bz2"
done

"$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$BIGMIRROR" --keep-versions 3 >/dev/null 2>&1 || true
check "ollama keeps only the newest one (1.9 GB each, three do not fit)" \
    "$(find "$BIGMIRROR/bottle/ollama" -type f -exec basename {} \; | tr -d '\n')" \
    "ollama@0.40.22.linux-amd64.tar.bz2"
check "the same --keep-versions 3 still applies to other packages" \
    "$(find "$BIGMIRROR/bottle/jq" -type f -name '*.tar.bz2' | wc -l | tr -d ' ')" "3"
check "--keep-package adds an override from the command line" \
    "$("$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$BIGMIRROR" --keep-versions 3 \
         --keep-package jq=1 >/dev/null 2>&1 || true; \
       find "$BIGMIRROR/bottle/jq" -type f -exec basename {} \; | tr -d '\n')" \
    "jq@1.9.macos-arm64.tar.bz2"
check "a malformed --keep-package errors out" \
    "$(rc=0; "$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$BIGMIRROR" --keep-versions 3 \
         --keep-package jq 2>/dev/null || rc=$?; echo $rc)" "2"

section "Sync download also knows the retention policy (issue #15)"

# If step 5 (sync_payloads) still pulled "every artifact listed in the index",
# the old versions pruned in step 5.5 would be pulled back the next round.
# retention_filter makes it pull only what the retention policy would keep.
"$PYTHON" - "$REPO_DIR/scripts" > "$WORK/sp_out.txt" 2>&1 <<'PYEOF' || true
import importlib.util, pathlib, sys
sd = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("sp", sd / "sync_payloads.py")
sp = importlib.util.module_from_spec(spec); spec.loader.exec_module(sp)

def job(name, os_name, arch, version):
    return ("bottle", os_name, arch, name, version, pathlib.Path(f"/x/{name}@{version}"))

jobs = [job("jq", "macos", "arm64", "1.7"), job("jq", "macos", "arm64", "1.8"),
        job("jq", "macos", "arm64", "1.9"), job("ollama", "linux", "amd64", "0.40.11"),
        job("ollama", "linux", "amd64", "0.40.21"), job("ollama", "linux", "amd64", "0.40.22")]

kept = sp.retention_filter(jobs, 2)
print("jq:", ",".join(sorted(j[4] for j in kept if j[3] == "jq")))
print("ollama:", ",".join(sorted(j[4] for j in kept if j[3] == "ollama")))
print("unlimited:", len(sp.retention_filter(jobs, 0)))
PYEOF

check "keep-versions 2 pulls only the latest two for jq" \
    "$(grep '^jq:' "$WORK/sp_out.txt" | awk '{print $2}')" "1.8,1.9"
check "the per-package override applies too (ollama pulls only the newest)" \
    "$(grep '^ollama:' "$WORK/sp_out.txt" | awk '{print $2}')" "0.40.22"
check "keep-versions 0 = unlimited (pull everything)" \
    "$(grep '^unlimited:' "$WORK/sp_out.txt" | awk '{print $2}')" "6"

section "Policy file"

"$PYTHON" "$REPO_DIR/scripts/write_mirror_policy.py" --root "$MIRROR" --keep-versions 3 >/dev/null 2>&1 || true
check "the written versions match the parameter" \
    "$("$PYTHON" -c "import json,sys;print(json.load(open('$MIRROR/mirror.json'))['retention']['versions'])")" "3"
"$PYTHON" "$REPO_DIR/scripts/write_mirror_policy.py" --root "$MIRROR" --clear >/dev/null 2>&1 || true
check "--clear deletes the policy file" "$([[ -f "$MIRROR/mirror.json" ]] && echo yes || echo no)" "no"
check "the policy file records per-package overrides" \
    "$("$PYTHON" "$REPO_DIR/scripts/write_mirror_policy.py" --root "$MIRROR" --keep-versions 3 >/dev/null 2>&1 || true; \
       "$PYTHON" -c "import json;print(json.load(open('$MIRROR/mirror.json'))['package_overrides']['ollama'])")" "1"

section "When the mirror lacks a package, ask whether to try the official source"

# 6a. confirm_official_source prompt semantics: [Y/n] defaults to yes, but EOF /
# --no / silent all mean refuse.
ask_official() {
    local mode="$1" answer="$2"
    env -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
        MACWAVE_TEST="$ROOT" SUMMERWAVE_API_DOMAIN="https://mirror.example.com/idx" \
        MODE="$mode" ANSWER="$answer" "$PYTHON" - <<PY 2>&1 || true
import io, os, sys
sys.path[:0] = ["$BASE/lib", "$BASE/config", "$BASE/pkg", "$BASE/net",
                "$BASE/cli", "$BASE/surfboard"]
import consent, progressjson, silent, domains
import pkginstaller

mode = os.environ["MODE"]
if mode == "silent":
    silent.set_silent(True)
elif mode == "progress":
    progressjson.enable()
elif mode == "yes":
    consent.configure(True)
elif mode == "no":
    consent.configure(False, refuse=True)

sys.stdin = io.StringIO(os.environ["ANSWER"])
print("RESULT", pkginstaller.confirm_official_source("jq"), domains.is_official("api"),
      file=sys.stderr)
PY
}

check "enter (default Y) -> accepted and switched to the official source" \
    "$(ask_official plain $'\n' | grep -o 'RESULT.*' || true)" "RESULT True True"
check "answer y -> accepted and switched to the official source" \
    "$(ask_official plain $'y\n' | grep -o 'RESULT.*' || true)" "RESULT True True"
check "answer n -> refused, still using the mirror" \
    "$(ask_official plain $'n\n' | grep -o 'RESULT.*' || true)" "RESULT False False"
check "EOF (no terminal reply) -> refused" \
    "$(ask_official plain '' | grep -o 'RESULT.*' || true)" "RESULT False False"
check "-y / --yes -> accepted directly without asking" \
    "$(ask_official yes '' | grep -o 'RESULT.*' || true)" "RESULT True True"
check "--no -> refused directly without asking" \
    "$(ask_official no $'y\n' | grep -o 'RESULT.*' || true)" "RESULT False False"
check "-s silent -> refused" \
    "$(ask_official silent $'y\n' | grep -o 'RESULT.*' || true)" "RESULT False False"
check "--json-progress -> refused" \
    "$(ask_official progress $'y\n' | grep -o 'RESULT.*' || true)" "RESULT False False"

# 6b. force_official / restore_official: switch to the default address, restore
# back to the mirror
out=$(env -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
      SUMMERWAVE_API_DOMAIN="https://mirror.example.com/idx" "$PYTHON" - <<PY 2>&1 || true
import sys
sys.path[:0] = ["$BASE/lib", "$BASE/config", "$BASE/pkg", "$BASE/net",
                "$BASE/cli", "$BASE/surfboard"]
import domains
snapshot = domains.official_snapshot()
before = (domains.api_domain(), domains.index_list_url("jq"))
domains.force_official()
during = (domains.api_domain(), domains.is_custom("api"), domains.index_list_url("jq"))
domains.restore_official(snapshot)
after = (domains.api_domain(), domains.index_list_url("jq"))
print("RESULT", before == after, "api.github.com" in during[2],
      during[0].startswith("https://raw.githubusercontent.com/"), during[1])
PY
)
check "switching and restoring never loses the original mirror" "$out" "RESULT True True True False"

# 6c. End to end: the mirror list lacks jq; answering y fetches the version from
# the official address
OFSERVE="$WORK/official-serve"
mkdir -p "$OFSERVE/mirror" "$OFSERVE/official/jq"
printf 'other\n' > "$OFSERVE/mirror/versions"
TAG=$("$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/pkg', '$BASE/net', '$BASE/cli', '$BASE/surfboard']
from platforminfo import bottle_tag
from pkginstaller import detect_arch
print(bottle_tag(detect_arch()))
")
printf 'jq@9.9.9.%s\n' "$TAG" > "$OFSERVE/official/jq/versions"
printf 'kind: "pkg"\nbin_name: "jq"\n' > "$OFSERVE/official/jq/_jq@common"
OPORT=$("$PYTHON" -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
# Threaded server: `python -m http.server` is single-threaded, and one connection
# left open by a client (keep-alive or a bare readiness probe) blocks every
# later request -- on CI that surfaced as ConnectTimeout on 127.0.0.1.
(
    exec "$PYTHON" -u -c '
import functools, http.server, sys
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=sys.argv[2])
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), handler).serve_forever()
' "$OPORT" "$OFSERVE"
) > "$WORK/official-serve.log" 2>&1 &
SERVER_PID=$!
# Readiness has to be an actual HTTP 200: a bare TCP connect says nothing about
# whether the handler will answer, and it leaves a half-open connection behind.
READY=no
for _ in $(seq 1 100); do
    if "$PYTHON" -c "
import sys, urllib.request
try:
    with urllib.request.urlopen('http://127.0.0.1:$OPORT/mirror/versions', timeout=1) as response:
        sys.exit(0 if response.status == 200 else 1)
except Exception:
    sys.exit(1)"; then
        READY=yes
        break
    fi
    sleep 0.1
done
if [[ "$READY" != "yes" ]]; then
    fail "the official-source fake server did not answer; see below"
    log "$(cat "$WORK/official-serve.log" 2>/dev/null | tail -5)"
fi

fetch_official_case() {
    local answer="$1"
    env -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
        MACWAVE_TEST="$ROOT" OPORT="$OPORT" ANSWER="$answer" "$PYTHON" - <<PY 2>&1 || true
import io, os, sys
sys.path[:0] = ["$BASE/lib", "$BASE/config", "$BASE/pkg", "$BASE/net",
                "$BASE/cli", "$BASE/surfboard"]
import domains, envvar, pkginstaller

base = "http://127.0.0.1:" + os.environ["OPORT"]
envvar.DOMAINS["api"].default = base + "/official"
real_list = domains.index_list_url


def fake_list(package_name=None):
    if not domains.is_custom("api"):
        suffix = "/" + package_name if package_name else ""
        return base + "/official" + suffix + "/versions"
    return real_list(package_name)


domains.index_list_url = fake_list
os.environ["SUMMERWAVE_API_DOMAIN"] = base + "/mirror"
sys.stdin = io.StringIO(os.environ["ANSWER"])
try:
    result = pkginstaller.fetch_max_version("jq", timeout=5)
except SystemExit as status:
    print("RESULT exit", status.code, domains.is_custom("api"), file=sys.stderr)
else:
    print("RESULT version", result, domains.is_official("api"), file=sys.stderr)
PY
}

out=$(fetch_official_case $'y\n')
check "answer y -> switched to the official source and got the version" "$(echo "$out" | grep -o 'RESULT.*' || true)" \
    "RESULT version 9.9.9 True"
out=$(fetch_official_case $'n\n')
check "answer n -> did not switch and exited with failure" "$(echo "$out" | grep -o 'RESULT.*' || true)" \
    "RESULT exit 1 True"

# With an explicit @version it goes through fetch_common_fields: a mirror 404
# asks too, and agreeing fetches the official @common
fetch_common_case() {
    local answer="$1"
    env -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
        MACWAVE_TEST="$ROOT" OPORT="$OPORT" ANSWER="$answer" "$PYTHON" - <<PY 2>&1 || true
import io, os, sys
sys.path[:0] = ["$BASE/lib", "$BASE/config", "$BASE/pkg", "$BASE/net",
                "$BASE/cli", "$BASE/surfboard"]
import domains, envvar, pkginstaller

base = "http://127.0.0.1:" + os.environ["OPORT"]
envvar.DOMAINS["api"].default = base + "/official"
os.environ["SUMMERWAVE_API_DOMAIN"] = base + "/mirror"
sys.stdin = io.StringIO(os.environ["ANSWER"])
try:
    fields = pkginstaller.fetch_common_fields("jq", 5)
except SystemExit as status:
    print("RESULT exit", status.code, domains.is_custom("api"), file=sys.stderr)
else:
    print("RESULT common", pkginstaller.get_field(fields, "bin_name"),
          domains.is_official("api"), file=sys.stderr)
PY
}

out=$(fetch_common_case $'y\n')
check "@common 404, answer y -> got metadata from the official source" "$(echo "$out" | grep -o 'RESULT.*' || true)" \
    "RESULT common jq True"
out=$(fetch_common_case $'n\n')
check "@common 404, answer n -> did not switch and exited with failure" "$(echo "$out" | grep -o 'RESULT.*' || true)" \
    "RESULT exit 1 True"
kill "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -eq 0 ]]; then
    log "All fallback tests passed"
    exit 0
else
    exit 1
fi
