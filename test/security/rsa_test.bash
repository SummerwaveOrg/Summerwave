#!/bin/bash

# rsa_test.bash
# RSA verification semantics of lib/selfupdate.py: the trusted public key is
# correct, missing, or wrong; the signature is missing or does not match; the
# anchor is the embedded key, not the one inside the install tree's Keys/.
#
# Why this is worth a test: this is the gate in front of self-update -- if a
# wrong key, an empty key or a missing signature file ever counted as "passed",
# a tampered install.sh would run. The good/tampered pair was covered; the
# missing-key and wrong-key answers (return False, no exception) were not.
#
# Fully offline: one-off RSA key pairs generated on the spot, never touches the
# local keyring or the repo's Keys/.

set -eEuo pipefail
set -x

# Language: English assertions, pinned locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_rsa_test"
RESULTS="$TEST_DIR/results/rsa_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
SKIPPED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
skip() { log "SKIP: $1"; SKIPPED=$((SKIPPED + 1)); }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
PYTHON=${PYTHON:-python3}

section "lib/selfupdate.py: key correct / missing / wrong"

REPORT="$TEST_DIR/report.tsv"
set +x
RC=0
PYTHONPATH="$(component_paths)" "$PYTHON" - "$REPO_DIR" "$TEST_DIR" > "$REPORT" <<'PY' || RC=$?
import contextlib
import io
import os
import shutil
import subprocess
import sys
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
work = Path(sys.argv[2]) / "work"
if work.exists():
    shutil.rmtree(work)
work.mkdir(parents=True)

import selfupdate


def emit(kind, label, detail=""):
    print(kind + "\t" + label + ("\t" + detail if detail else ""), flush=True)


def expect(label, got, want):
    if got == want:
        emit("PASS", label)
    else:
        emit("FAIL", label, "expected %r, got %r" % (want, got))


def expect_true(label, condition, detail=""):
    emit("PASS" if condition else "FAIL", label, "" if condition else detail)


def verify(script, signature, pub):
    # _verify prints its own diagnostics on missing openssl; keep the report clean.
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        try:
            return selfupdate._verify(script, signature, pub)
        except SystemExit:
            return "exit"


def make_gpg_artifacts(base):
    """One-off Ed25519 key pair -> (detached signature path, public key path).

    Returns (None, None) when gpg / gpg-agent cannot run here. The agent is
    launched explicitly: the sandboxed gpg cannot auto-start it.
    """
    agent = shutil.which("gpg-agent")
    if not shutil.which("gpg") or not agent:
        return None, None
    home = base / "gnupg"
    home.mkdir(mode=0o700, parents=True)
    environment = dict(os.environ, GNUPGHOME=str(home), LC_ALL="C")
    started = subprocess.run([agent, "--homedir", str(home), "--daemon"],
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, timeout=30)
    if started.returncode != 0:
        return None, None
    try:
        uid = "RSA Cross Test <cross@example.invalid>"
        generated = subprocess.run(
            ["gpg", "--batch", "--no-tty", "--passphrase", "",
             "--pinentry-mode", "loopback", "--quick-generate-key",
             uid, "ed25519", "sign", "0"],
            capture_output=True, text=True, env=environment, timeout=60)
        if generated.returncode != 0:
            return None, None
        signature_path = base / "data.gpg.sig"
        signed = subprocess.run(
            ["gpg", "--batch", "--no-tty", "--yes", "--armor", "--detach-sign",
             "--local-user", uid, "--output", str(signature_path), str(data)],
            capture_output=True, text=True, env=environment, timeout=60)
        exported = subprocess.run(
            ["gpg", "--batch", "--no-tty", "--armor", "--export", uid],
            capture_output=True, text=True, env=environment, timeout=30)
        if signed.returncode != 0 or exported.returncode != 0 or not exported.stdout:
            return None, None
        public_path = base / "gpg-public.asc"
        public_path.write_text(exported.stdout, encoding="utf-8")
        return signature_path, public_path
    finally:
        subprocess.run([agent, "--homedir", str(home), "--kill"],
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=30)


data = work / "install.sh"
data.write_text("#!/bin/bash\necho test installer\n", encoding="utf-8")
tampered = work / "install.tampered.sh"
tampered.write_text("#!/bin/bash\necho evil\n", encoding="utf-8")

openssl = shutil.which("openssl")
generated = False
if openssl:
    key_a = work / "privA.pem"
    key_b = work / "privB.pem"
    pub_a = work / "pubA.pem"
    pub_b = work / "pubB.pem"
    sig_a = work / "data.sig"
    sig_b = work / "data.byB.sig"
    try:
        subprocess.run([openssl, "genpkey", "-algorithm", "RSA",
                        "-pkeyopt", "rsa_keygen_bits:2048", "-out", str(key_a)],
                       check=True, capture_output=True, timeout=120)
        subprocess.run([openssl, "genpkey", "-algorithm", "RSA",
                        "-pkeyopt", "rsa_keygen_bits:2048", "-out", str(key_b)],
                       check=True, capture_output=True, timeout=120)
        subprocess.run([openssl, "pkey", "-in", str(key_a), "-pubout", "-out", str(pub_a)],
                       check=True, capture_output=True, timeout=60)
        subprocess.run([openssl, "pkey", "-in", str(key_b), "-pubout", "-out", str(pub_b)],
                       check=True, capture_output=True, timeout=60)
        subprocess.run([openssl, "dgst", "-sha256", "-sign", str(key_a),
                        "-out", str(sig_a), str(data)],
                       check=True, capture_output=True, timeout=60)
        subprocess.run([openssl, "dgst", "-sha256", "-sign", str(key_b),
                        "-out", str(sig_b), str(data)],
                       check=True, capture_output=True, timeout=60)
        generated = True
    except (OSError, subprocess.SubprocessError) as error:
        emit("SKIP", "test key pairs can be generated", str(error))
else:
    emit("SKIP", "openssl is required to generate test key pairs")

if generated:
    expect("correct key + matching signature -> True",
           verify(str(data), str(sig_a), str(pub_a)), True)
    expect("tampered data with the right key -> False",
           verify(str(tampered), str(sig_a), str(pub_a)), False)
    expect("signature made by another key -> False",
           verify(str(data), str(sig_b), str(pub_a)), False)
    expect("wrong (valid) public key -> False",
           verify(str(data), str(sig_a), str(pub_b)), False)

    # Missing / unusable key material must answer False, never "ok" and never
    # an unhandled exception.
    missing_key = work / "no-such-key.pem"
    empty_key = work / "empty.pem"
    empty_key.write_text("", encoding="utf-8")
    garbage_key = work / "garbage.pem"
    garbage_key.write_text("this is not a pem key\n", encoding="utf-8")
    expect("missing public key file -> False",
           verify(str(data), str(sig_a), str(missing_key)), False)
    expect("empty public key file -> False",
           verify(str(data), str(sig_a), str(empty_key)), False)
    expect("malformed public key file -> False",
           verify(str(data), str(sig_a), str(garbage_key)), False)

    missing_sig = work / "no-such.sig"
    empty_sig = work / "empty.sig"
    empty_sig.write_text("", encoding="utf-8")
    garbage_sig = work / "garbage.sig"
    garbage_sig.write_text("not a signature\n", encoding="utf-8")
    expect("missing signature file -> False",
           verify(str(data), str(missing_sig), str(pub_a)), False)
    expect("empty signature file -> False",
           verify(str(data), str(empty_sig), str(pub_a)), False)
    expect("malformed signature file -> False",
           verify(str(data), str(garbage_sig), str(pub_a)), False)
    expect("missing installer file -> False",
           verify(str(work / "no-such-installer.sh"), str(sig_a), str(pub_a)), False)

    # Type confusion: a GPG signature or a GPG public key handed to the RSA
    # verifier must answer False, never a weak pass.
    gpg_sig, gpg_pub = make_gpg_artifacts(work)
    if gpg_sig:
        expect("GPG signature handed to the RSA verifier -> False",
               verify(str(data), str(gpg_sig), str(pub_a)), False)
        expect("GPG public key handed as the RSA public key -> False",
               verify(str(data), str(sig_a), str(gpg_pub)), False)
    else:
        emit("SKIP", "GPG signature handed to the RSA verifier -> False",
             "gpg or gpg-agent cannot generate a key here")
        emit("SKIP", "GPG public key handed as the RSA public key -> False",
             "gpg or gpg-agent cannot generate a key here")
else:
    for label in (
        "correct key + matching signature -> True",
        "tampered data with the right key -> False",
        "signature made by another key -> False",
        "wrong (valid) public key -> False",
        "missing public key file -> False",
        "empty public key file -> False",
        "malformed public key file -> False",
        "missing signature file -> False",
        "empty signature file -> False",
        "malformed signature file -> False",
        "missing installer file -> False",
        "GPG signature handed to the RSA verifier -> False",
        "GPG public key handed as the RSA public key -> False",
    ):
        emit("SKIP", label, "no usable openssl to generate keys")

# --- the trusted anchor -----------------------------------------------------

# Default: the embedded RSA_PUBLIC_KEY materialised as a file we can hand to openssl.
saved_override = os.environ.pop("MACWAVE_RSA_PUB", None)
anchor = selfupdate._trusted_pub()
if anchor and Path(anchor).is_file():
    expect_true("default anchor is a readable file holding the embedded key",
                Path(anchor).read_text(encoding="utf-8").strip() == selfupdate.RSA_PUBLIC_KEY.strip(),
                "anchor=%r" % (anchor,))
else:
    emit("FAIL", "default anchor is a readable file holding the embedded key",
         "anchor=%r" % (anchor,))

if generated:
    os.environ["MACWAVE_RSA_PUB"] = str(pub_a)
    try:
        expect("MACWAVE_RSA_PUB override is honoured",
               selfupdate._trusted_pub(), str(pub_a))
    finally:
        os.environ.pop("MACWAVE_RSA_PUB", None)

    os.environ["MACWAVE_RSA_PUB"] = str(work / "no-such-key.pem")
    try:
        fallback = selfupdate._trusted_pub()
        expect_true("missing MACWAVE_RSA_PUB override falls back to the embedded key",
                    bool(fallback) and Path(fallback).is_file()
                    and Path(fallback).read_text(encoding="utf-8").strip()
                    == selfupdate.RSA_PUBLIC_KEY.strip(),
                    "fallback=%r" % (fallback,))
    finally:
        os.environ.pop("MACWAVE_RSA_PUB", None)

# The tree's Keys/macwave-rsa.pub.pem is NOT the anchor: it arrives over the
# same download channel as the installer, so a tampered tree must not be able
# to nominate its own key.
fake_root = work / "fake-root"
fake_keys = fake_root / "opt" / "macwave" / "Keys"
fake_tree_key = fake_keys / "macwave-rsa.pub.pem"
if generated:
    fake_keys.mkdir(parents=True, exist_ok=True)
    fake_tree_key.write_text(pub_b.read_text(encoding="utf-8"), encoding="utf-8")
    saved_test = os.environ.get("MACWAVE_TEST")
    os.environ["MACWAVE_TEST"] = str(fake_root)
    try:
        anchor_with_tree = selfupdate._trusted_pub()
        expect_true("a key planted in <prefix>/Keys/ is not trusted as the anchor",
                    bool(anchor_with_tree)
                    and Path(anchor_with_tree).read_text(encoding="utf-8").strip()
                    == selfupdate.RSA_PUBLIC_KEY.strip(),
                    "anchor=%r" % (anchor_with_tree,))
    finally:
        if saved_test is None:
            os.environ.pop("MACWAVE_TEST", None)
        else:
            os.environ["MACWAVE_TEST"] = saved_test
if saved_override is not None:
    os.environ["MACWAVE_RSA_PUB"] = saved_override

# --- repo key and embedded anchor agree -------------------------------------

repo_key = repo / "Keys" / "macwave-rsa.pub.pem"
expect_true("Keys/macwave-rsa.pub.pem exists", repo_key.is_file(), str(repo_key))
if repo_key.is_file():
    expect_true("embedded RSA_PUBLIC_KEY matches Keys/macwave-rsa.pub.pem",
                selfupdate.RSA_PUBLIC_KEY.strip() == repo_key.read_text(encoding="utf-8").strip(),
                "run python3 scripts/embed_rsa_pub.py")
    if openssl:
        parsed = subprocess.run(
            [openssl, "pkey", "-pubin", "-in", str(repo_key), "-noout"],
            capture_output=True, text=True, timeout=30)
        expect_true("Keys/macwave-rsa.pub.pem is a parseable public key",
                    parsed.returncode == 0, parsed.stderr[-200:])
    else:
        emit("SKIP", "Keys/macwave-rsa.pub.pem is a parseable public key",
             "no openssl")
else:
    emit("FAIL", "embedded RSA_PUBLIC_KEY matches Keys/macwave-rsa.pub.pem",
         "repo key missing")
PY
set -x

if [[ ! -s "$REPORT" ]]; then
    fail "the Python driver produced no results (rc=${RC})"
else
    while IFS=$'\t' read -r kind label detail; do
        case "$kind" in
            PASS) pass "$label" ;;
            FAIL) fail "$label${detail:+ -- $detail}" ;;
            SKIP) skip "$label${detail:+ -- $detail}" ;;
        esac
    done < "$REPORT"
fi
if [[ "$RC" -ne 0 ]]; then
    fail "the Python driver exited with code $RC"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
log "Skipped: $SKIPPED"
if [[ "$FAILED" -eq 0 ]]; then
    log "All RSA signature checks passed"
    exit 0
fi
exit 1
