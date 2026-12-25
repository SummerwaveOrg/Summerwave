#!/bin/bash

# domains_test.bash
# 4.0 address-layer regression: environment variable -> domain -> download URL,
# plus the rule that the `url` field is not read during installs.
# Fully offline: touches neither the network nor an installed MacWave.

set -eEuo pipefail
set -x

# Language: install.sh picks Chinese from the locale / system preferred
# language, so English assertions drift with the developer's system language.
# Pin English here and clear outer overrides; the language-specific sections
# set LANG explicitly themselves.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

# Address assertions want the **default** values: an outer shell may carry
# SUMMERWAVE_*_DOMAIN (mirror addresses are common on dev machines) and the
# shape assertions would drift. Clear them once here; cases that need an
# override set their own value.
unset SUMMERWAVE_API_DOMAIN SUMMERWAVE_BOTTLE_DOMAIN SUMMERWAVE_DEPS_DOMAIN \
      SUMMERWAVE_CORE_DOMAIN SUMMERWAVE_RELEASE_DOMAIN SUMMERWAVE_PYTHON_DOMAIN \
      SUMMERWAVE_RELEASE_DOMAIN

# These cases use a fake mirror without latest.toml.sig, and signature
# verification has been mandatory since 4.7 (no signature, no install). Real
# verification is covered separately by signature_test.bash, so allow it here.
export MACWAVE_ALLOW_UNSIGNED=1

TEST_DIR="/tmp/sw_domains_test"
RESULTS="$TEST_DIR/results/domains_test.log"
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
LIB_DIR="$REPO_DIR/lib"
PY_PATHS="$(component_paths)"

section "Default address shapes"

# The URLs built with nothing set are the only basis for "no surprises when no
# environment variable is set". Since 4.0 the index / core still use the 3.x
# raw layout, but self-update data and the interpreter moved
# (macwavedata/latest.toml, pythondata/latest.toml), so each expectation below
# is spelled out.
if PYTHONPATH="$PY_PATHS" python3 - << 'PY'
import domains

checks = [
    ("index @common", f"{domains.api_domain()}/jq/_jq@common",
     "https://raw.githubusercontent.com/SummerwaveOrg/SeaLane/HEAD/jq/_jq@common"),
    ("index version file", f"{domains.api_domain()}/jq/_jq@1.7.1",
     "https://raw.githubusercontent.com/SummerwaveOrg/SeaLane/HEAD/jq/_jq@1.7.1"),
    ("deps index", f"{domains.api_domain()}/depsinfo/libidn2/_libidn2@common",
     "https://raw.githubusercontent.com/SummerwaveOrg/SeaLane/HEAD/depsinfo/libidn2/_libidn2@common"),
    ("release API", domains.release_latest_url(),
     "https://api.github.com/repos/SummerwaveOrg/Summerwave/releases/latest"),
    ("release list", domains.release_list_url(),
     "https://api.github.com/repos/SummerwaveOrg/Summerwave/releases?per_page=30"),
    ("payload (packages)", domains.bottle_domain(),
     "https://github.com/SummerwaveOrg/Bottle/releases/download"),
    ("payload (deps)", domains.deps_domain(),
     "https://github.com/SummerwaveOrg/Bottle/releases/download"),
    ("core files", domains.core_domain(),
     "https://raw.githubusercontent.com/SummerwaveOrg/Summerwave"),
    ("list versions", domains.index_list_url("jq"),
     "https://api.github.com/repos/SummerwaveOrg/SeaLane/contents/jq?ref=HEAD"),
    ("list packages", domains.index_list_url(),
     "https://api.github.com/repos/SummerwaveOrg/SeaLane/contents?ref=HEAD"),
]

print(f"  {len(checks)} checks")
bad = [(name, got, want) for name, got, want in checks if got != want]
for name, got, want in bad:
    print(f"    {name}: got {got}\n      want {want}")
raise SystemExit(1 if bad else 0)
PY
then
    pass "default addresses match the expectations verbatim"
else
    fail "default addresses do not match the expectations"
fi

section "Environment override and normalisation"

if PYTHONPATH="$PY_PATHS" SUMMERWAVE_API_DOMAIN="https://mirror.example.com/macwave/" \
     SUMMERWAVE_RELEASE_DOMAIN="https://mirror.example.com/su" python3 - << 'PY'
import domains

ok = True
if domains.api_domain() != "https://mirror.example.com/macwave":     # trailing slash removed
    print(f"    api: {domains.api_domain()}")
    ok = False
if domains.index_list_url("jq") != "https://mirror.example.com/macwave/jq/versions":
    print(f"    list: {domains.index_list_url('jq')}")
    ok = False
raise SystemExit(0 if ok else 1)
PY
then
    pass "mirror address takes effect, trailing slash is removed, version list reads the mirror"
else
    fail "mirror address handling is wrong"
fi

# Invalid values must be rejected before a URL is built (they end up in URLs
# and in error messages)
for bad in "ftp://x.example.com" "http://mirror.example.com" "no-scheme" "https://exa mple.com"; do
    if PYTHONPATH="$PY_PATHS" SUMMERWAVE_API_DOMAIN="$bad" python3 -c "import domains; domains.api_domain()" > /dev/null 2>&1; then
        fail "invalid value accepted: $bad"
    else
        pass "invalid value rejected: $bad"
    fi
done

# Loopback may use plain http (offline mirror, tests)
if PYTHONPATH="$PY_PATHS" SUMMERWAVE_API_DOMAIN="http://127.0.0.1:8080/idx" \
     python3 -c "import domains; assert domains.api_domain() == 'http://127.0.0.1:8080/idx'"; then
    pass "loopback address may use plain http"
else
    fail "loopback address wrongly rejected"
fi

section "Always fetched from our own storage (url is only an upstream hint)"

if PYTHONPATH="$PY_PATHS" HOST_OS="$(host_os)" python3 - << 'PY'
import os

import domains

# The os side of the artifact tag comes from the platform, so the assertions
# follow the local machine: these test the naming rule, not "the macOS rule".
TAG_OS = os.environ["HOST_OS"]

ok = True


def check(label, got, want):
    global ok
    if got != want:
        print(f"    {label}: {got}")
        print(f"    want{' ' * (len(label) - 4)}: {want}")
        ok = False


# default: fetched from our own storage, the url field is not read at all
payload = domains.resolve_payload(
    "bottle", "jq", "1.7.1", "arm64",
    upstream_filename="jq-macos-arm64")
check("transport", payload["transport"], "https")
check("filename carries the platform tag", payload["filename"], f"jq@1.7.1.{TAG_OS}-arm64")
check("url shape", payload["url"],
      f"https://github.com/SummerwaveOrg/Bottle/releases/download/jq/jq%401.7.1.{TAG_OS}-arm64")
check("upstream host absent", "github.com/jqlang" in payload["url"], False)

# the two architectures must not collide (arm64 / amd64 share name+version)
amd = domains.resolve_payload("bottle", "jq", "1.7.1", "amd64",
                              upstream_filename="jq-macos-arm64")
check("amd64 filename", amd["filename"], f"jq@1.7.1.{TAG_OS}-amd64")
check("two architectures differ", amd["filename"] != payload["filename"], True)

# archives are always .tar.bz2: prepare_bottle.py only emits bz2, and the
# upstream format (zip or xz) must not change the stored name -- following
# the upstream suffix would build a file the mirror does not have.
payload = domains.resolve_payload("bottle", "jq", "1.7.1", "arm64",
                                  upstream_filename="jq-1.7.1.zip")
check("upstream zip also lands as bz2", payload["filename"], f"jq@1.7.1.{TAG_OS}-arm64.tar.bz2")

# upstream .tar.xz must not slip through as another suffix
payload = domains.resolve_payload("deps", "libidn2", "2.3.7", "arm64",
                                  upstream_filename="libidn2-darwin.tar.xz")
check("upstream xz also lands as bz2", payload["filename"], f"libidn2@2.3.7.{TAG_OS}-arm64.tar.bz2")
check("dedicated deps repository", payload["url"].split("/releases")[0],
      "https://github.com/SummerwaveOrg/Bottle")

# a bare executable has no extension, which is valid
payload = domains.resolve_payload("bottle", "choma", "1.0", "amd64",
                                  upstream_filename="ChOma")
check("bare binary", payload["filename"], f"choma@1.0.{TAG_OS}-amd64")

# --install-from-source is completely gone: the lower layer no longer accepts
# a from_source parameter
try:
    domains.resolve_payload("bottle", "jq", "1.7.1", "arm64",
                            upstream_filename="jq.zip", from_source=True)
    check("from_source argument is rejected", "accepted", "rejected (TypeError)")
except TypeError:
    pass
check("resolve_payload takes 5 parameters",
      len(domains.resolve_payload.__code__.co_varnames[:5]), 5)

# a rebuilt package (-1 suffix) also lands as bz2
payload = domains.resolve_payload("bottle", "jq", "1.7.1-1", "arm64",
                                  upstream_filename="jq.tar.gz")
check("rebuilt version suffix", payload["filename"], f"jq@1.7.1-1.{TAG_OS}-arm64.tar.bz2")

raise SystemExit(0 if ok else 1)
PY
then
    pass "url shape, distinct architectures, extensions, from_source removed: all as expected"
else
    fail "payload rules are wrong"
fi

section "Missing data must error, never silently fall back"

# no file field -> error (otherwise the compression format is unknown)
if PYTHONPATH="$PY_PATHS" python3 - << 'PY' > /dev/null 2>&1
import domains
domains.resolve_payload("bottle", "jq", "1.7.1", "arm64", upstream_filename="")
PY
then
    fail "missing file field continued anyway"
else
    pass "missing file field -> error"
fi

# the from_source parameter no longer exists: passing it must TypeError (not
# be silently ignored)
if PYTHONPATH="$PY_PATHS" python3 - << 'PY' > /dev/null 2>&1
import domains
domains.resolve_payload("bottle", "jq", "1.7.1", "arm64",
                        upstream_filename="jq.tar.gz", from_source=True)
PY
then
    fail "from_source was silently accepted"
else
    pass "from_source is completely removed (TypeError)"
fi

# an emptied default must error (defensive path: normal use never hits it, but
# the code must block it)
if PYTHONPATH="$PY_PATHS" python3 - << 'PY' > /dev/null 2>&1
import domains
domains.DEFAULTS["bottle"] = ""
domains.resolve_payload("bottle", "jq", "1.7.1", "arm64",
                        upstream_filename="jq.tar.gz")
PY
then
    fail "continued with no usable domain"
else
    pass "missing domain -> error (no fallback to upstream)"
fi

section "Flag parsing"

# `--install-from-source` has been temporarily retired since 4.4: the CLI
# rejects it cleanly. Pin three things:
#   a. that switch must now be rejected (otherwise "retired" is only words);
#   b. it takes no value -- it must not enter FLAGS_TAKING_VALUE, or when it
#      comes back `wave install --install-from-source jq` would treat jq as
#      its value;
#   c. package-name parsing itself is unaffected (pure function, independent
#      of whether the flag is accepted).
if PYTHONPATH="$PY_PATHS" python3 - << 'PY'
import io
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

# pkginstaller has `PREFIX = load_prefix()` at top level, and load_prefix()
# sys.exit(1)s when no config is found. This tests pure functions only, so
# replace that source with a constant first -- otherwise the section would
# only pass on a machine with MacWave installed and always fail in a clean
# container.
import configpaths
configpaths.load_prefix = lambda: Path("/nonexistent-prefix")

import pkginstaller

ok = True

for line in ("wave install jq --install-from-source",
             "wave install --install-from-source jq"):
    buffer = io.StringIO()
    try:
        with redirect_stdout(buffer), redirect_stderr(buffer):
            pkginstaller.handle_download_args(line)
    except SystemExit as exc:
        if exc.code != 1:
            print(f"    {line}: exit code is {exc.code}, expected 1")
            ok = False
    else:
        print(f"    {line}: accepted after all -- the flag was not retired cleanly")
        ok = False

for line, expected_package in [
    ("wave install jq", "jq"),
    ("wave install --install-from-source jq", "jq"),
]:
    if pkginstaller.first_package_token(line) != expected_package:
        print(f"    {line}: package name parsed as {pkginstaller.first_package_token(line)}")
        ok = False
if "--install-from-source" in pkginstaller.FLAGS_TAKING_VALUE:
    print("    --install-from-source appears in FLAGS_TAKING_VALUE (it takes no value)")
    ok = False
raise SystemExit(0 if ok else 1)
PY
then
    pass "flag is retired and package-name parsing is unaffected"
else
    fail "flag parsing is wrong"
fi

section "The two shell scripts' domain blocks must match verbatim"

# After the 0.1.0 track change only lib/install.sh remains as a shell script
# (lib/selfupdate.sh was removed), so the "two domain blocks must match"
# check has no subject left. Domains are still checked by
# check_domain_defaults.py against config/envvar.py.

# The defaults on both sides must also agree with config/envvar.py (the single
# source), otherwise shell and Python point at different places.
if python3 "$REPO_DIR/scripts/check_domain_defaults.py"; then
    pass "shell and config/envvar.py defaults agree"
else
    fail "shell and config/envvar.py defaults disagree"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -gt 0 ]]; then
    log "Domain tests failed: $FAILED"
    exit 1
fi
log "All domain tests passed"
