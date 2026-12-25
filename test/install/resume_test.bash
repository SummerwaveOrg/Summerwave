#!/bin/bash

# resume_test.bash
# Reliability of resumable downloads: trim a suspicious tail before resuming,
# and verify the index sha256 during the download stage.
#
# Why this is needed: on a slow mirror a single attempt may not finish, and
# resuming is the only way out; but a resumed file can be broken in a way you
# cannot see locally and only discover after the whole package is downloaded
# and the sha256 is computed -- by then the whole download is wasted and the
# user has to run it again. So this pins down three things:
#
#   1. the tail on disk may be bad: trim a small piece before asking for a
#      Range, the final file must match the source, and only the trimmed piece
#      is re-downloaded (not the whole package);
#   2. trimming must not eat bytes that are "known good before this point":
#      retrying ten times should not throw away ten rollback amounts;
#   3. when the index sha256 does not match, fail with a non-zero exit in the
#      download stage instead of blowing up during extraction.
#
# Fully offline: start a small local server that supports Range; no network,
# never touches a real install tree.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_resume_test"
RESULTS="$TEST_DIR/results/resume_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/resume_test.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0

log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

section "Resume trims a bad tail and verifies the index sha256"

RC=0
OUT=$("$PYTHON" - "$REPO_DIR" "$WORK" <<'PY' 2>&1
import hashlib
import http.server
import io
import os
import sys
import threading
from pathlib import Path

repo, work = sys.argv[1], sys.argv[2]
sys.path[:0] = [repo + "/lib", repo + "/config", repo + "/cli", repo + "/net",
                repo + "/pkg", repo + "/surfboard"]

import pkginstaller

MB = 1024 * 1024
SIZE = 3 * MB
# Reproducible pseudo-random content: changing one byte changes sha256, so
# "is the file right" is a hard verdict.
payload = bytes((i * 7 + 11) % 251 for i in range(SIZE))
digest = hashlib.sha256(payload).hexdigest()

served = {"bytes": 0, "starts": []}
# When >0, the next response sends only this many bytes then drops the
# connection (simulating a cut-off round on a slow mirror).
drop = {"remaining": 0}


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        start = 0
        header = self.headers.get("Range")
        if header and header.startswith("bytes="):
            start = int(header[len("bytes="):].split("-")[0])
        served["starts"].append(start)
        body = payload[start:]
        if start:
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{SIZE - 1}/{SIZE}")
        else:
            self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Accept-Ranges", "bytes")
        self.end_headers()
        if drop["remaining"]:
            cut = min(drop["remaining"], len(body))
            drop["remaining"] = 0
            self.wfile.write(body[:cut])
            self.wfile.flush()
            served["bytes"] += cut
            self.close_connection = True
            return
        self.wfile.write(body)
        served["bytes"] += len(body)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
url = "http://127.0.0.1:%d/payload.tar.gz" % server.server_address[1]


class Timeout:
    request_timeout = 10


config = {"resume": True, "proxy": None, "limit_rate": 0, "timeout": Timeout(),
          "verbose": False, "transport": "requests"}

# Read the overlap from the implementation; do not hardcode it here: tuning
# should not require editing this test.
OV = pkginstaller.RESUME_OVERLAP


def sha256_of(path):
    return pkginstaller.sha256_of_file(path)


# ---- 1. The tail on disk is bad: trim and resume; result must match the source and only the trimmed part is re-downloaded ----
good = SIZE - MB                       # correct prefix 2 MiB
path = Path(work) / "case1.partial"
corrupt = OV // 2                      # lies in the part that gets trimmed
with open(path, "wb") as handle:
    handle.write(payload[:good - corrupt] + b"\x00" * corrupt)
assert path.stat().st_size == good, "fixture must be filled to 2 MiB"

pkginstaller.download_file(url, path, config, "", "demo", expected_sha=digest)
served_case1 = served["bytes"]
r1 = sha256_of(path) == digest
r3 = served_case1 == SIZE - (good - OV)   # only the trimmed part is re-downloaded

# ---- 2. Trimming the tail must not eat the "known good" prefix ----
# A round wrote only 100 KiB (less than the overlap); floor must keep all of it.
floor_path = Path(work) / "floor.bin"
with open(floor_path, "wb") as handle:
    handle.write(b"\x01" * (5 * MB))
floor = 5 * MB - 100 * 1024
trimmed = pkginstaller.trim_partial_tail(floor_path, floor=floor)
r2 = (trimmed == floor and floor_path.stat().st_size == floor)

# ---- 3. Index sha256 mismatch: fail during download and say clearly it is a content problem ----
bad_path = Path(work) / "case3.partial"
captured = io.StringIO()
saved, sys.stdout = sys.stdout, captured
try:
    pkginstaller.download_file(url, bad_path, config, "", "demo",
                               expected_sha="0" * 64)
    code = 0
except SystemExit as error:
    code = error.code
finally:
    sys.stdout = saved
text = captured.getvalue()
r4 = code == 1 and "does not match the sha256 in the index" in text

# ---- 4. This round is cut off: auto-retry resumes, final file must still match the source ----
drop_path = Path(work) / "case4.partial"
before = served["bytes"]
drop["remaining"] = 1536 * 1024        # give only 1.5 MiB then drop
pkginstaller.download_file(url, drop_path, config, "", "demo-drop",
                           expected_sha=digest)
after = served["bytes"] - before
r5 = sha256_of(drop_path) == digest
# After a drop it should resume from the trimmed position, not restart the
# whole package: total <= one package + one trimmed amount
r6 = after <= SIZE + MB

server.shutdown()

print("SERVED=%d" % served_case1)
print("EXPECTED=%d" % (SIZE - (good - OV)))
print("RESUMED_TOTAL=%d" % after)
print("R1=%d" % r1)   # after resuming, the file matches the source
print("R2=%d" % r2)   # do not trim below floor
print("R3=%d" % r3)   # only the trimmed part is re-downloaded
print("R4=%d" % r4)   # sha mismatch fails during download
print("R5=%d" % r5)   # after a cut-off, auto-retry gives a file matching the source
print("R6=%d" % r6)   # after a cut-off it resumes, not restarts the whole package
PY
) || RC=$?

echo "$OUT" | sed -n '1,60p'

RESULT="$OUT"
check() {  # check <key> <description>
    if [[ "$RESULT" == *"$1=1"* ]]; then
        pass "$2"
    else
        fail "$2"
    fi
}

[[ "$RC" -eq 0 ]] && pass "the test driver itself completed" || fail "the test driver exited abnormally (rc=${RC})"
check R1 "after trimming the bad tail, the file matches the source"
check R2 "only bytes above floor are trimmed; the confirmed-good prefix is not discarded again"
check R3 "only the trimmed part is re-downloaded, not the whole package"
check R4 "an index sha256 mismatch fails during download (no need to wait for extraction)"
check R5 "after a cut-off round it resumes automatically; the final file matches the source"
check R6 "after an interruption it resumes instead of restarting the whole package"

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -eq 0 ]]; then
    log "All resume checks passed"
    exit 0
else
    log "Resume checks failed"
    exit 1
fi
