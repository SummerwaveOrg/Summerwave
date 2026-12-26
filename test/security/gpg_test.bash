#!/bin/bash

# gpg_test.bash
# GPG verification semantics of net/signature.py: the public key is correct,
# missing, or wrong; the signature is missing or does not match; gpg itself is
# absent; the pinned-fingerprint filter accepts only trusted keys.
#
# Why this is worth a test: signature.py is the only implementation of "who
# signed these bytes", and none of its failure results (no-keys / no-gpg /
# bad-signature / no-signature) showed up in any test before. Missing key and
# wrong key look identical to a naive caller, yet one is "reinstall me" and the
# other is "do not install this download".
#
# Fully offline: one-off Ed25519 key pairs generated in a temporary GNUPGHOME,
# never touches the user's keyring or the repo's Keys/.
# If gpg (or a working gpg-agent) is unavailable the key-dependent checks are
# SKIPped, not failed; the missing-key / no-signature / no-gpg checks still run.

set -eEuo pipefail
set -x

# Language: English assertions, pinned locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_gpg_test"
RESULTS="$TEST_DIR/results/gpg_test.log"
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
PYTHON=${PYTHON:-python3}

section "net/signature.py: key correct / missing / wrong"

REPORT="$TEST_DIR/report.tsv"
set +x
RC=0
"$PYTHON" - "$REPO_DIR" "$TEST_DIR" > "$REPORT" <<'PY' || RC=$?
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

sys.path[:0] = [str(repo / "net")]
import signature


def emit(kind, label, detail=""):
    print(kind + "\t" + label + ("\t" + detail if detail else ""), flush=True)


def expect(label, got, want):
    if got == want:
        emit("PASS", label)
    else:
        emit("FAIL", label, "expected %r, got %r" % (want, got))


def expect_true(label, condition, detail=""):
    emit("PASS" if condition else "FAIL", label, "" if condition else detail)


# --- constants and explain() ------------------------------------------------

expect("OK constant is 'ok'", signature.OK, "ok")
expect("NO_KEYS constant is 'no-keys'", signature.NO_KEYS, "no-keys")
expect("NO_GPG constant is 'no-gpg'", signature.NO_GPG, "no-gpg")
expect("BAD_SIGNATURE constant is 'bad-signature'", signature.BAD_SIGNATURE, "bad-signature")
expect("NO_SIGNATURE constant is 'no-signature'", signature.NO_SIGNATURE, "no-signature")

lines = [signature.explain(result) for result in (
    signature.OK, signature.NO_KEYS, signature.NO_GPG,
    signature.BAD_SIGNATURE, signature.NO_SIGNATURE)]
expect_true("explain() gives one distinct English line per result",
            all(lines) and len(set(lines)) == len(lines), "lines=%r" % (lines,))


# --- keys: correct / missing / wrong ---------------------------------------

def gpg_env(home):
    environment = dict(os.environ)
    environment["GNUPGHOME"] = str(home)
    environment["LC_ALL"] = "C"
    return environment


def gpg_agent(home):
    agent = shutil.which("gpg-agent")
    if not agent:
        return False
    # The sandboxed gpg build cannot auto-start its agent (gpgconf config is
    # broken), so launch it explicitly against the temporary home.
    # DEVNULL, not pipes: the daemon keeps inherited descriptors open, so a
    # captured pipe would never reach EOF.
    done = subprocess.run([agent, "--homedir", str(home), "--daemon"],
                          stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL, timeout=30)
    return done.returncode == 0


def kill_agent(home):
    agent = shutil.which("gpg-agent")
    if agent:
        subprocess.run([agent, "--homedir", str(home), "--kill"],
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=30)


def make_key(home, uid):
    home.mkdir(mode=0o700, parents=True)
    environment = gpg_env(home)
    if not gpg_agent(home):
        return None
    generated = subprocess.run(
        ["gpg", "--batch", "--no-tty", "--passphrase", "",
         "--pinentry-mode", "loopback", "--quick-generate-key",
         uid, "ed25519", "sign", "0"],
        capture_output=True, text=True, env=environment, timeout=60)
    if generated.returncode != 0:
        return None
    listed = subprocess.run(
        ["gpg", "--batch", "--no-tty", "--with-colons", "--list-keys", uid],
        capture_output=True, text=True, env=environment, timeout=30)
    fingerprint = ""
    for line in listed.stdout.splitlines():
        if line.startswith("fpr:"):
            fingerprint = line.split(":")[9].strip().upper()
            break
    exported = subprocess.run(
        ["gpg", "--batch", "--no-tty", "--armor", "--export", uid],
        capture_output=True, text=True, env=environment, timeout=30)
    return exported.stdout, fingerprint


def sign(home, uid, data_path, out_path):
    done = subprocess.run(
        ["gpg", "--batch", "--no-tty", "--yes", "--armor",
         "--detach-sign", "--local-user", uid, "--output", str(out_path), str(data_path)],
        capture_output=True, text=True, env=gpg_env(home), timeout=60)
    return done.returncode == 0


data = work / "SHA256SUMS"
data.write_text("d41d8cd98f00b204e9800998ecf8427e  README\n", encoding="utf-8")
tampered = work / "tampered"
tampered.write_text("d41d8cd98f00b204e9800998ecf8427e  CHANGED\n", encoding="utf-8")
empty_sig = work / "empty.asc"
empty_sig.write_text("", encoding="utf-8")

good_home = work / "gnupg-good"
other_home = work / "gnupg-other"
good = make_key(good_home, "Summerwave Test Good <good@example.invalid>")
other = make_key(other_home, "Summerwave Test Other <other@example.invalid>")
has_keys = good is not None and other is not None

if not has_keys:
    reason = "gpg or gpg-agent cannot generate a test key here"
    for label in (
        "correct key + matching signature -> ok",
        "correct key + matching signature -> ok (paths as input)",
        "correct key + matching signature -> ok (bytes as input)",
        "empty signature file with keys present -> bad-signature",
        "wrong key -> bad-signature",
        "tampered data with the right key -> bad-signature",
        "signature made by another key -> bad-signature",
        "two keys, one right -> ok (any trusted key may verify)",
        "RSA signature handed to the GPG verifier -> bad-signature",
        "RSA public key planted in Keys/*.asc is not a GPG key -> bad-signature",
        "no gpg on PATH -> no-gpg (with keys and signature present)",
        "pinned filter keeps the matching key",
        "pinned filter drops the untrusted (wrong) key -> no-keys",
        "untrusted key alone is reported as no-keys, not bad-signature",
        "pinned filter keeps only the trusted key when both are present",
        "trusted key still verifies with an untrusted key present",
        "public_keys(repo) returns exactly the pinned GPG key",
        "repo key fingerprint is in PINNED_FINGERPRINTS",
        "CLI wrong signature -> exit 1 and reports verification failed",
    ):
        emit("SKIP", label, reason)

# The checks below never need gpg: missing signature and missing Keys short-circuit.
prefix_none = work / "prefix-none"
prefix_none.mkdir(parents=True)

outcome, _ = signature.verify_detached(data, None, str(prefix_none))
expect("missing signature -> no-signature", outcome, signature.NO_SIGNATURE)
outcome, _ = signature.verify_detached(data, b"", str(prefix_none))
expect("empty signature bytes -> no-signature", outcome, signature.NO_SIGNATURE)
outcome, _ = signature.verify_detached(data, b"", str(prefix_none))
expect("missing signature wins over missing Keys", outcome, signature.NO_SIGNATURE)

outcome, _ = signature.verify_detached(data, work / "sig-any.asc", str(prefix_none))
expect("missing Keys directory -> no-keys", outcome, signature.NO_KEYS)

prefix_empty = work / "prefix-empty"
(prefix_empty / "Keys").mkdir(parents=True)
outcome, _ = signature.verify_detached(data, work / "sig-any.asc", str(prefix_empty))
expect("empty Keys directory -> no-keys", outcome, signature.NO_KEYS)

prefix_junk = work / "prefix-junk"
(prefix_junk / "Keys").mkdir(parents=True)
(prefix_junk / "Keys" / "README.md").write_text("not a key\n", encoding="utf-8")
(prefix_junk / "Keys" / "empty.asc").write_text("", encoding="utf-8")
(prefix_junk / "Keys" / ".hidden.asc").write_text("hidden\n", encoding="utf-8")
outcome, _ = signature.verify_detached(data, work / "sig-any.asc", str(prefix_junk))
expect("Keys with only README/empty/hidden files -> no-keys", outcome, signature.NO_KEYS)

saved_path = os.environ.get("PATH", "")
empty_bin = work / "empty-bin"
empty_bin.mkdir()
os.environ["PATH"] = str(empty_bin)
try:
    outcome, _ = signature.verify_detached(data, work / "sig-any.asc", str(prefix_none))
    expect("missing Keys wins over missing gpg", outcome, signature.NO_KEYS)
finally:
    os.environ["PATH"] = saved_path

if has_keys:
    good_pub, good_fpr = good
    other_pub, other_fpr = other
    good_file = work / "good.asc"
    other_file = work / "other.asc"
    good_file.write_text(good_pub, encoding="utf-8")
    other_file.write_text(other_pub, encoding="utf-8")

    sig_good = work / "data.good.asc"
    sig_other = work / "data.other.asc"
    signed_good = sign(good_home, "good@example.invalid", data, sig_good)
    signed_other = sign(other_home, "other@example.invalid", data, sig_other)
    expect_true("test key pair can sign the fixture data", signed_good and signed_other,
                "signed_good=%r signed_other=%r" % (signed_good, signed_other))

    # The pinned list rejects keys that are not in it: raw semantics are
    # exercised with the filter off, then the filter itself.
    saved_pins = signature.PINNED_FINGERPRINTS
    signature.PINNED_FINGERPRINTS = ()

    def prefix_with(name, files):
        prefix = work / name
        keys_dir = prefix / "Keys"
        keys_dir.mkdir(parents=True, exist_ok=True)
        for filename, content in files.items():
            raw = content.encode("utf-8") if isinstance(content, str) else content
            (keys_dir / filename).write_bytes(raw)
        return prefix

    prefix_good = prefix_with("prefix-good", {"good.asc": good_pub})
    prefix_wrong = prefix_with("prefix-wrong", {"other.asc": other_pub})
    prefix_both = prefix_with("prefix-both", {"good.asc": good_pub, "other.asc": other_pub})

    outcome, _ = signature.verify_detached(data, sig_good, str(prefix_good))
    expect("correct key + matching signature -> ok", outcome, signature.OK)
    outcome, _ = signature.verify_detached(str(data), str(sig_good), str(prefix_good))
    expect("correct key + matching signature -> ok (paths as input)", outcome, signature.OK)
    outcome, _ = signature.verify_detached(
        data.read_bytes(), sig_good.read_bytes(), str(prefix_good))
    expect("correct key + matching signature -> ok (bytes as input)", outcome, signature.OK)

    outcome, _ = signature.verify_detached(data, empty_sig, str(prefix_good))
    expect("empty signature file with keys present -> bad-signature",
           outcome, signature.BAD_SIGNATURE)
    outcome, _ = signature.verify_detached(data, sig_good, str(prefix_wrong))
    expect("wrong key -> bad-signature", outcome, signature.BAD_SIGNATURE)
    outcome, _ = signature.verify_detached(tampered, sig_good, str(prefix_good))
    expect("tampered data with the right key -> bad-signature", outcome, signature.BAD_SIGNATURE)
    outcome, _ = signature.verify_detached(data, sig_other, str(prefix_good))
    expect("signature made by another key -> bad-signature", outcome, signature.BAD_SIGNATURE)
    outcome, _ = signature.verify_detached(data, sig_good, str(prefix_both))
    expect("two keys, one right -> ok (any trusted key may verify)", outcome, signature.OK)

    # Type confusion: a signature / key made for the other algorithm (RSA) must
    # be rejected by the GPG verifier, never mistaken for a weak-but-valid one.
    openssl = shutil.which("openssl")
    if openssl:
        rsa_priv = work / "rsa-private.pem"
        rsa_pub_pem = work / "rsa-public.pem"
        rsa_sig = work / "data.rsa.sig"
        subprocess.run([openssl, "genpkey", "-algorithm", "RSA",
                        "-pkeyopt", "rsa_keygen_bits:2048", "-out", str(rsa_priv)],
                       check=True, capture_output=True, timeout=120)
        subprocess.run([openssl, "pkey", "-in", str(rsa_priv), "-pubout",
                        "-out", str(rsa_pub_pem)],
                       check=True, capture_output=True, timeout=60)
        subprocess.run([openssl, "dgst", "-sha256", "-sign", str(rsa_priv),
                        "-out", str(rsa_sig), str(data)],
                       check=True, capture_output=True, timeout=60)
        outcome, _ = signature.verify_detached(data, rsa_sig, str(prefix_good))
        expect("RSA signature handed to the GPG verifier -> bad-signature",
               outcome, signature.BAD_SIGNATURE)
        prefix_rsa_key = prefix_with(
            "prefix-rsa-key", {"macwave-rsa.pub.asc": rsa_pub_pem.read_bytes()})
        outcome, _ = signature.verify_detached(data, sig_good, str(prefix_rsa_key))
        expect("RSA public key planted in Keys/*.asc is not a GPG key -> bad-signature",
               outcome, signature.BAD_SIGNATURE)
    else:
        emit("SKIP", "RSA signature handed to the GPG verifier -> bad-signature", "no openssl")
        emit("SKIP", "RSA public key planted in Keys/*.asc is not a GPG key -> bad-signature",
             "no openssl")

    # no gpg on PATH, everything else fine -> no-gpg
    os.environ["PATH"] = str(empty_bin)
    try:
        outcome, _ = signature.verify_detached(data, sig_good, str(prefix_good))
        expect("no gpg on PATH -> no-gpg (with keys and signature present)",
               outcome, signature.NO_GPG)
    finally:
        os.environ["PATH"] = saved_path

    # Pinned fingerprints: only whitelisted keys are trusted.
    signature.PINNED_FINGERPRINTS = (good_fpr,)
    expect("pinned filter keeps the matching key",
           len(signature.public_keys(str(prefix_good))), 1)
    expect("pinned filter drops the untrusted (wrong) key -> no-keys",
           signature.public_keys(str(prefix_wrong)), [])
    outcome, _ = signature.verify_detached(data, sig_good, str(prefix_wrong))
    expect("untrusted key alone is reported as no-keys, not bad-signature",
           outcome, signature.NO_KEYS)
    expected_kept = [str(prefix_both / "Keys" / "good.asc")]
    expect("pinned filter keeps only the trusted key when both are present",
           signature.public_keys(str(prefix_both)), expected_kept)
    outcome, _ = signature.verify_detached(data, sig_good, str(prefix_both))
    expect("trusted key still verifies with an untrusted key present",
           outcome, signature.OK)
    signature.PINNED_FINGERPRINTS = saved_pins

    # The repo's own key must be the pinned one -- otherwise a release signed by
    # it would be rejected as untrusted.
    repo_key = repo / "Keys" / "D0E229FB.asc"
    repo_keys = signature.public_keys(str(repo))
    expect("public_keys(repo) returns exactly the pinned GPG key",
           repo_keys, [str(repo_key)])
    pinned = {f.upper() for f in signature.PINNED_FINGERPRINTS}
    expect_true("repo key fingerprint is in PINNED_FINGERPRINTS",
                bool(signature.fingerprints_of(repo_key) & pinned),
                "fingerprints=%r pins=%r" % (signature.fingerprints_of(repo_key), pinned))

    # CLI: the module is runnable by hand; exit 1 on any non-ok result.
    env = dict(os.environ)
    env["PATH"] = saved_path
    cli = subprocess.run(
        [sys.executable, str(repo / "net" / "signature.py"),
         str(data), str(sig_other), str(repo)],
        capture_output=True, text=True, env=env, timeout=60)
    expect_true("CLI wrong signature -> exit 1 and reports verification failed",
                cli.returncode == 1 and "verification failed" in (cli.stdout + cli.stderr),
                "rc=%r out=%r" % (cli.returncode, (cli.stdout + cli.stderr)[-200:]))

# CLI without keys or without a usable invocation still exits 1 / 2 and explains.
env = dict(os.environ)
cli_missing = subprocess.run(
    [sys.executable, str(repo / "net" / "signature.py"),
     str(data), str(empty_sig), str(prefix_none)],
    capture_output=True, text=True, env=env, timeout=60)
expect_true("CLI missing Keys -> exit 1 and reports no public keys",
            cli_missing.returncode == 1 and "no public keys" in (cli_missing.stdout + cli_missing.stderr),
            "rc=%r out=%r" % (cli_missing.returncode, (cli_missing.stdout + cli_missing.stderr)[-200:]))
cli_usage = subprocess.run(
    [sys.executable, str(repo / "net" / "signature.py")],
    capture_output=True, text=True, env=env, timeout=60)
expect_true("CLI bad usage -> exit 2", cli_usage.returncode == 2,
            "rc=%r" % (cli_usage.returncode,))

if has_keys:
    kill_agent(good_home)
    kill_agent(other_home)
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
    log "All GPG signature checks passed"
    exit 0
fi
exit 1
