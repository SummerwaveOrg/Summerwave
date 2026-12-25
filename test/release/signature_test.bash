#!/bin/bash

# signature_test.bash
# GPG signature verification conventions: where public keys live, how to verify,
# and what happens when verification fails.
#
# Why a test: verification decides "can the install proceed" and is a veto gate.
# Once it is wired up, a broken implementation would look like "everyone's install
# fails" or worse -- a "signature mismatch" treated as "unsigned" and passed
# through. So the assertions describe semantics, not implementation details:
#
#   good signature -> ok; tampered data -> bad-signature; no signature -> no-signature;
#   empty Keys/ -> no-keys; no gpg -> no-gpg (not a failure).
#
# Uses a one-off key pair (temporary GNUPGHOME), never touches the local keyring
# or the repo's Keys/.

set -eEuo pipefail
set -x

# Pin the language: install.sh switches to Chinese from locale / system preference,
# so assertions would drift with the developer's system language (all English
# assertions turn red on a Chinese Mac). The language-specific sections set LANG
# explicitly themselves.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"

TEST_DIR="/tmp/sw_signature"
RESULTS="$TEST_DIR/results/signature.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
SKIPPED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
skip() { log "SKIP: $1"; SKIPPED=$((SKIPPED + 1)); }

section "Where public keys live: repo Keys/ and install tree <prefix>/Keys/"

if [[ -d "$REPO_DIR/Keys" ]]; then
    pass "the repo has Keys/"
else
    fail "the repo has no Keys/"
fi

if grep -qx "Keys" <(sed -e 's/#.*//' "$REPO_DIR/scripts/assets.txt" | tr -d ' ');
then
    pass "Keys/ is listed in scripts/assets.txt (shipped with the install manifest)"
else
    fail "Keys/ is not in scripts/assets.txt, so there would be no public key after install"
fi

# Only public keys belong here: a private key (BEGIN PGP PRIVATE KEY BLOCK) in the
# repo is an incident
if grep -q . < <(grep -rl "BEGIN PGP PRIVATE KEY" "$REPO_DIR/Keys" 2>/dev/null); then
    fail "Keys/ contains a private key (BEGIN PGP PRIVATE KEY) -- private keys must not enter the repo"
else
    pass "Keys/ contains no private key"
fi

# Only public keys and a description file belong here; stray files would be imported
# as "public keys". The description file counts as a description whether it is
# named README.md or description.md (renamed from the former to the latter on
# 2026-11-19, rolled out with the next release line, so both names count).
STRAY=$(find "$REPO_DIR/Keys" -type f ! -name '*.asc' ! -name '*.gpg' ! -name '*.pub' \
        ! -name '*.pem' ! -name 'README.md' ! -name 'description.md' 2>/dev/null || true)
if [[ -z "$STRAY" ]]; then
    pass "Keys/ only holds public keys (*.asc / *.gpg / *.pub / *.pem) and a description file"
else
    fail "Keys/ contains unrecognized files: $STRAY"
fi

section "The installer prepares <prefix>/Keys"

if grep -q 'KEYS_DIR="\$PREFIX/Keys"' "$REPO_DIR/lib/install.sh"; then
    pass "install.sh defines KEYS_DIR=\$PREFIX/Keys"
else
    fail "install.sh does not define KEYS_DIR=\$PREFIX/Keys"
fi
# The directory is created as one argument of the single long `mkdir -p` that builds
# the whole install tree (backslash-continued over several lines), not by its own call.
# Joining the continuations first keeps a multi-line command visible to a substring check
# (no grep -q here: with pipefail, closing the pipe early would fail the whole check).
KEYS_MKDIR="$(awk '/\\$/ { buf = buf $0; next } { print buf $0; buf = "" }' "$REPO_DIR/lib/install.sh")"
if [[ "$KEYS_MKDIR" == *'mkdir -p'*'"$KEYS_DIR"'* ]]; then
    pass "install.sh creates this directory"
else
    fail "install.sh does not create the Keys directory"
fi
# A resource directory must not enter sys.path: Keys has no .py, adding it would
# just make imports scan it
if grep -q 'PREFIX / "Keys"' "$REPO_DIR/lib/wave.py"; then
    fail "lib/wave.py adds Keys to sys.path (it is a resource directory)"
else
    pass "lib/wave.py does not treat Keys as a component"
fi

section "Signature verification semantics (one-off key pair, testing lib/selfupdate.py _verify)"
#
# Verification moved to Python in 0.1.0: self-update is "take the target tag's
# install.sh and its .sig, verify, run" (run_installer in lib/selfupdate.py).
# A one-off RSA key pair pins the semantics here without touching the repo's
# Keys/ -- that private key is by design not in the repo.

WORK_RSA="$(mktemp -d)"
trap 'rm -rf "$WORK_RSA"' EXIT

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 \
    -out "$WORK_RSA/priv.pem" 2>/dev/null || true
openssl pkey -in "$WORK_RSA/priv.pem" -pubout -out "$WORK_RSA/pub.pem" 2>/dev/null || true
printf 'version = "0.1.0"\n' > "$WORK_RSA/data"
openssl dgst -sha256 -sign "$WORK_RSA/priv.pem" \
    -out "$WORK_RSA/data.sig" "$WORK_RSA/data" 2>/dev/null || true
printf 'version = "9.9.9"\n' > "$WORK_RSA/tampered"

verify_with_python() {
    # verify_with_python <data> <sig> <pub> -> prints ok / bad
    PYTHONPATH="$(component_paths)" python3 -c '
import sys
import selfupdate
sys.exit(0 if selfupdate._verify(sys.argv[1], sys.argv[2], sys.argv[3]) else 1)
' "$1" "$2" "$3" > /dev/null 2>&1 && echo ok || echo bad
}

check_verify() {
    # check_verify <description> <data> <sig> <expected ok|bad>
    local label="$1" data="$2" sig="$3" want="$4" got
    got="$(verify_with_python "$data" "$sig" "$WORK_RSA/pub.pem")"
    if [[ "$got" == "$want" ]]; then
        pass "$label"
    else
        fail "$label (expected $want, got $got)"
    fi
}

check_verify "good signature -> passes" "$WORK_RSA/data" "$WORK_RSA/data.sig" "ok"
check_verify "tampered data -> fails" "$WORK_RSA/tampered" "$WORK_RSA/data.sig" "bad"
check_verify "signature mismatch -> fails" "$WORK_RSA/data" "$WORK_RSA/tampered" "bad"

echo
section "Embedded RSA public key must match the one in the repo"

if python3 "$REPO_DIR/scripts/embed_rsa_pub.py" --check > /dev/null 2>&1; then
    pass "the embedded public keys in lib/install.sh and lib/selfupdate.py match Keys/macwave-rsa.pub.pem"
else
    fail "embedded public key differs from Keys/macwave-rsa.pub.pem (run python3 scripts/embed_rsa_pub.py)"
fi

if [[ -f "$REPO_DIR/Keys/macwave-rsa.pub.pem" ]] &&
    openssl pkey -pubin -in "$REPO_DIR/Keys/macwave-rsa.pub.pem" -noout 2> /dev/null
then
    pass "Keys/macwave-rsa.pub.pem is a parseable PEM public key"
else
    fail "Keys/macwave-rsa.pub.pem is missing or unparseable"
fi

# The Python side extracts this key from lib/install.sh in the install tree as an
# anchor (not from Keys/ -- that would be self-certifying)
if PYTHONPATH="$(component_paths)" python3 -c '
import sys
import selfupdate
sys.exit(0 if selfupdate._trusted_pub() else 1)
' > /dev/null 2>&1; then
    pass "lib/selfupdate.py finds the embedded public key anchor"
else
    fail "lib/selfupdate.py cannot find the embedded public key anchor"
fi

echo
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ "$FAILED" -eq 0 ]] || exit 1
