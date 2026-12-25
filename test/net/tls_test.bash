#!/bin/bash

# tls_test.bash
# Triage of certificate failures: one "SSL error" must not map to one single
# piece of advice.
#
# Why this is worth a test: triage input is error text -- requests / urllib3 /
# curl all word it differently and each adds a "Caused by" layer. Misread one
# word and the user's next step changes from "ask IT for the root certificate"
# to "retry", and this class of error never appears on developer machines.
#
# Fully offline: string classification only, at most reading the function
# definitions from selfupdate.sh once.

set -eEuo pipefail
set -x

# Language: wave picks Chinese from the locale / system preferred language, so
# English assertions drift with the developer's system language. Pin English
# here; the language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_tls_test"
RESULTS="$TEST_DIR/results/tls_test.log"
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

section "Python side: the five classes each land in place"

PROBLEMS=$(python3 - "$REPO_DIR" << 'PY'
import sys
from pathlib import Path

repo = Path(sys.argv[1])
sys.path.insert(0, str(repo / "scripts"))
from components import paths as component_paths

sys.path[:0] = [str(path) for path in component_paths(repo)]
import tls

problems = []

# Real error text (requests / urllib3 wrappers verbatim, including the
# "Caused by" layer)
CASES = [
    ("expired",
     "HTTPSConnectionPool(host='mirror.example', port=443): Max retries exceeded with url: /x "
     "(Caused by SSLError(SSLCertVerificationError(1, '[SSL: CERTIFICATE_VERIFY_FAILED] "
     "certificate verify failed: certificate has expired (_ssl.c:1016)')))",
     tls.EXPIRED),
    ("self-signed",
     "SSLError(SSLCertVerificationError(1, '[SSL: CERTIFICATE_VERIFY_FAILED] certificate "
     "verify failed: self-signed certificate in certificate chain (_ssl.c:1016)'))",
     tls.SELF_SIGNED),
    ("incomplete chain",
     "[SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed: unable to get local "
     "issuer certificate (_ssl.c:1016)",
     tls.INCOMPLETE),
    ("hostname mismatch",
     "[SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed: Hostname mismatch, "
     "certificate is not valid for 'cdn.example.net'. (_ssl.c:1016)",
     tls.HOSTNAME),
    ("dns",
     "HTTPSConnectionPool(host='nope.invalid', port=443): Max retries exceeded with url: / "
     "(Caused by NameResolutionError(\": Failed to resolve 'nope.invalid' ([Errno 8] "
     "nodename nor servname provided, or not known)\"))",
     tls.NETWORK),
    ("timeout", "HTTPSConnectionPool(host='x', port=443): Read timed out. (read timeout=30)",
     tls.NETWORK),
    ("refused", "[Errno 61] Connection refused", tls.NETWORK),
    ("other certificate",
     "[SSL: CERTIFICATE_VERIFY_FAILED] unknown error (_ssl.c:1016)", tls.CERT_OTHER),
]

for label, text, want in CASES:
    got = tls.classify(text)
    if got != want:
        problems.append(f"{label}: classified as {got!r}, expected {want!r}")

# The next step must match the class -- a misclassification usually shows up
# here first
NEEDLES = {
    tls.EXPIRED: "has expired",
    tls.SELF_SIGNED: "root certificate",
    tls.INCOMPLETE: "intermediate",
    tls.HOSTNAME: "do not work around",
    tls.NETWORK: "not a TLS or certificate one",
    tls.CERT_OTHER: "mirror",
}
for label, text, _want in CASES:
    explained = tls.explain(text)
    if explained is None:
        problems.append(f"{label}: explain() gave no conclusion")
        continue
    kind = tls.classify(text)
    blob = (explained[0] + " " + " ".join(explained[1])).lower()
    needle = (NEEDLES.get(kind) or "").lower() or None
    if needle and needle not in blob:
        problems.append(f"{label}: advice lacks {needle!r} ({explained[0]})")

# Unrecognised input must not be forced into a class
if tls.classify("HTTP 404") is not None:
    problems.append("HTTP 404 was treated as a certificate problem")
if tls.hints("HTTP 404", fallback=["fallback line"]) != ["fallback line"]:
    problems.append("no fallback when unrecognised")
if not tls.hints("certificate has expired")[0].startswith("the server's certificate"):
    problems.append("hints() did not put the classification first")

# notAfter formatting: certificates store "Sep  1 00:00:00 2026 GMT" and the
# output must be directly readable
if tls._not_after({"notAfter": "Sep  1 00:00:00 2026 GMT"}) != "2026-09-01":
    problems.append("notAfter was not formatted as YYYY-MM-DD")
if tls._not_after({}) is not None:
    problems.append("no notAfter should return None")

print("\n".join(problems))
PY
) || PROBLEMS=""

if [ -z "$PROBLEMS" ]; then
    pass "expired / self-signed / incomplete chain / hostname / network / other certificate all classified correctly"
else
    while IFS= read -r line; do
        [ -n "$line" ] && fail "$line"
    done <<< "$PROBLEMS"
fi

section "SUMMERWAVE_CACERT: set uses it, broken errors, unset leaves defaults"

PROBLEMS=$(python3 - "$REPO_DIR" << 'PY'
import os
import sys
import tempfile
from pathlib import Path

repo = Path(sys.argv[1])
sys.path.insert(0, str(repo / "scripts"))
from components import paths as component_paths

sys.path[:0] = [str(path) for path in component_paths(repo)]
import tls

problems = []

def reset():
    # The module-level cache is invalidated when the raw value changes; tests
    # change the environment and must clear it manually
    tls._cacert_seen = None
    tls._cacert = ""
    tls._cacert_reported = False

# 1) unset: none of the three exits change behaviour
os.environ.pop("SUMMERWAVE_CACERT", None)
reset()
if tls.request_kwargs() != {} or tls.curl_flags() != [] or tls.urlopen_kwargs() != {}:
    problems.append("SUMMERWAVE_CACERT unset changed the defaults")

# 2) set to a real PEM: all three transports use it, verification of the chain
# and hostname still on
handle = tempfile.NamedTemporaryFile("w", suffix=".pem", delete=False)
handle.write("-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n")
handle.close()
pem = handle.name
os.environ["SUMMERWAVE_CACERT"] = pem
reset()
kwargs = tls.request_kwargs()
if kwargs.get("verify") != pem:
    problems.append("requests verify is not that file: %r" % (kwargs,))
flags = tls.curl_flags()
if flags != ["--cacert", pem]:
    problems.append("curl did not get --cacert: %r" % (flags,))
ctx = tls.urlopen_kwargs().get("context")
if ctx is None or ctx.verify_mode.name != "CERT_REQUIRED" or not ctx.check_hostname:
    problems.append("urllib context must not disable verification (that is --skip-ssl only)")

# 3) set but unusable -> exit 1, never silently ignored
empty = tempfile.mkstemp(suffix=".pem")[1]
for label, value in (("nonexistent", "/nonexistent/root.pem"),
                     ("is a directory", os.path.dirname(pem)),
                     ("empty file", empty)):
    os.environ["SUMMERWAVE_CACERT"] = value
    reset()
    try:
        tls.request_kwargs()
    except SystemExit as exit_code:
        if exit_code.code != 1:
            problems.append("exit code for SUMMERWAVE_CACERT %s is %r, expected 1" % (label, exit_code.code))
    else:
        problems.append("SUMMERWAVE_CACERT %s did not error (silently ignored)" % label)

# 4) --skip-ssl wins: with both given, no verification and a bad path does not block
os.environ["SUMMERWAVE_CACERT"] = "/nonexistent/root.pem"
reset()
tls.configure(True)
tls.grant()
if tls.request_kwargs() != {"verify": False} or tls.curl_flags() != ["-k"]:
    problems.append("--skip-ssl did not win when combined with SUMMERWAVE_CACERT")
tls.revoke()

# 5) triage advice must mention this variable (not a flag that does not exist)
os.environ.pop("SUMMERWAVE_CACERT", None)
reset()
for label, text in (("self-signed", "self-signed certificate in certificate chain"),
                    ("incomplete", "unable to get local issuer certificate")):
    advice = " ".join(tls.explain(text)[1])
    if "SUMMERWAVE_CACERT" not in advice:
        problems.append("%s advice lacks SUMMERWAVE_CACERT" % label)
# When already set, remind the user to check it instead of telling them to set it again
os.environ["SUMMERWAVE_CACERT"] = pem
reset()
advice = " ".join(tls.explain("self-signed certificate in certificate chain")[1])
if "already set" not in advice:
    problems.append("advice with SUMMERWAVE_CACERT already set did not say it is already set")

os.unlink(pem)
os.unlink(empty)
os.environ.pop("SUMMERWAVE_CACERT", None)
reset()
print("\n".join(problems))
PY
) || PROBLEMS=""

if [ -z "$PROBLEMS" ]; then
    pass "set uses it, broken errors with exit 1, unset leaves defaults, --skip-ssl wins"
else
    while IFS= read -r line; do
        [ -n "$line" ] && fail "$line"
    done <<< "$PROBLEMS"
fi

# lib/selfupdate.sh was removed in 0.1.0 (self-update goes through
# lib/selfupdate.py), so the premise of this section no longer holds -- there
# is no script to extract. While the file exists, check both implementations
# say the same thing as before.
if [[ -f "$REPO_DIR/lib/selfupdate.sh" ]]; then
    section "bash side: curl_hint in selfupdate.sh"

    # Only take the function definition, never run the whole script (which
    # would really self-update)
    CURL_HINT_FILE="$(mktemp)"
    awk '/^curl_hint\(\)/,/^}/' "$REPO_DIR/lib/selfupdate.sh" > "$CURL_HINT_FILE"
    # shellcheck disable=SC1090
    source "$CURL_HINT_FILE"

    hint_case() {   # hint_case <label> <exit code> <stderr> <expected fragment>
        local label="$1" status="$2" err="$3" want="$4" out
        out="$(curl_hint "$status" "$err" 2>&1 || true)"
        if [[ "$out" == *"$want"* ]]; then
            pass "$label"
        else
            fail "${label} (actual: ${out:0:120})"
        fi
    }

    hint_case "curl says the certificate expired"    60 "curl: (60) SSL certificate problem: certificate has expired" "has expired"
    hint_case "curl says self-signed"                60 "curl: (60) SSL certificate problem: self-signed certificate" "self-signed"
    hint_case "curl says issuer unavailable"         60 "curl: (60) unable to get local issuer certificate" "chain is incomplete"
    hint_case "curl says wrong hostname"             60 "curl: (60) certificate is not valid for this host" "not valid for this host"
    hint_case "hostname cannot be resolved (exit 6)" 6 "" "not a TLS or certificate one"
    hint_case "cannot connect (exit 7)"               7 "" "not a TLS or certificate one"
    hint_case "certificate-only exit code (60)"      60 "" "certificate verification failed"

    if [[ -z "$(curl_hint 42 "" 2>&1 || true)" ]]; then
        pass "an unrecognised failure gets no invented sentence"
    else
        fail "an unrecognised failure still got a sentence"
    fi
    rm -f "$CURL_HINT_FILE"
fi


section "Both implementations say the same thing"

# Each language has its own classifier (Python via requests/urllib, bash via
# curl) and the wording must match -- otherwise the same failure gets two
# different explanations on the two paths.
for phrase in "certificate has expired" "self-signed" "chain is incomplete" \
              "not valid for" "not a TLS or certificate one" "MACWAVE_CACERT"; do
    if ! grep -qF "$phrase" "$REPO_DIR/net/tls.py"; then
        fail "net/tls.py does not contain: $phrase"
    elif [[ ! -f "$REPO_DIR/lib/selfupdate.sh" ]]; then
        # Since 0.1.0 there is only the Python implementation, nothing to align
        pass "only one implementation, nothing to align: $phrase"
    elif ! grep -qF "$phrase" "$REPO_DIR/lib/selfupdate.sh"; then
        fail "wording drifted apart: $phrase"
    else
        pass "both contain: $phrase"
    fi
done

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [ "$FAILED" -gt 0 ]; then
    log "Certificate diagnostics are inconsistent"
    exit 1
fi
log "Certificate failures are classified consistently"
