#!/bin/bash

# network_flags_test.bash
# Parsing of --http-version / --proto / --proto-redir / --proto-default /
# --tls-version / --tls-max, their mapping to curl arguments, and the absolute
# path invocation of <prefix>/libexec/curl.
#
# Fully offline: curl is replaced by a fake script that logs its arguments and
# writes fixed content; no network is touched.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_network_flags_test"
RESULTS="$TEST_DIR/results/network_flags_test.log"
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
PYTHON=${PYTHON:-python3}

# shellcheck source=./components.sh
source "$REPO_DIR/scripts/components.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/network-flags.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT
BASE="$(sandbox_prefix "$WORK")"
mkdir -p "$BASE/libexec" "$BASE/downloads/tmp"
cat > "$BASE/libexec/curl" <<'FAKE'
#!/bin/sh
printf '%s\n' "$@" > "$CURL_ARGS_LOG"
out=""
prev=""
for arg in "$@"; do
    if [ "$prev" = "-o" ]; then out="$arg"; fi
    prev="$arg"
done
case " $* " in
    *" -I "*) printf 'HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n' ;;
    *) [ -n "$out" ] && printf 'abcdefgh' > "$out" ;;
esac
exit 0
FAKE
chmod 755 "$BASE/libexec/curl"

cat > "$WORK/test.py" <<'PY'
import os, sys
sys.path[:0] = [os.path.join(os.environ["REPO"], p) for p in ("cli", "net", "config", "lib", "pkg", "surfboard")]
import common, curl, flags, timeouts

problems = []
def check(name, cond, detail=""):
    if not cond:
        problems.append(f"{name}: {detail}")

# space, equals sign, and values starting with - / =
o = common.parse(["wave", "install", "jq", "--http-version", "1.1"])
check("http space", o.http_version == "1.1")
o = common.parse(["wave", "install", "jq", "--http-version=2"])
check("http equals", o.http_version == "2" and o.uses_curl())
o = common.parse(["wave", "install", "jq", "--proto", "-all,+https"])
check("proto leading dash", o.proto == "-all,+https", o.proto)
o = common.parse(["wave", "install", "jq", "--proto==https"])
check("proto equals value", o.proto == "=https", o.proto)
o = common.parse(["wave", "install", "jq", "--proto", "=https, http"])
check("proto spaces around comma", o.proto == "=https,http", o.proto)
o = common.parse(["wave", "install", "jq", "--tls-version=1.2", "--tls-max", "1.3"])
check("tls", o.tls_version == "1.2" and o.tls_max == "1.3")

# tokenising: the value of --proto must not be split into short flags
check("tokens skip value",
      flags.tokens(["install", "jq", "--proto", "-all,+https", "--http2"],
                   value_flags={"--proto"}) == ["--proto", "--http2"])

# curl argument mapping
cfg = {
    "timeout": timeouts.Budget(),
    "limit_rate": 1024,
    "proxy": "http://127.0.0.1:8080",
    "http_version": "2",
    "proto": "=https",
    "proto_redir": "=https",
    "proto_default": "https",
    "tls_version": "1.2",
    "tls_max": "1.3",
}
exe = os.path.join(os.environ["BASE"], "libexec", "curl")
args = curl.base_args(cfg, exe)
for expected in ("--http2", "--proto", "=https", "--proto-redir", "--proto-default",
                 "https", "--tlsv1.2", "--tls-max", "1.3", "--limit-rate", "1024",
                 "--proxy"):
    check(f"arg {expected}", expected in args, " ".join(args))

# download behaviour group: --retry / -4 -6 / --interface / --resolve / --ciphers
o = common.parse(["wave", "install", "jq", "--retry", "0"])
check("retry 0 is explicit", o.retry == 0 and o.uses_curl(), repr(o.retry))
o = common.parse(["wave", "install", "jq", "--retry=5", "--retry-delay", "1min"])
check("retry + delay", (o.retry, o.retry_delay) == (5, 60), repr((o.retry, o.retry_delay)))
o = common.parse(["wave", "install", "jq"])
check("no retry flag means default", o.retry is None and not o.uses_curl())
o = common.parse(["wave", "install", "jq", "-4"])
check("-4 alone", o.ip_version == "4" and o.uses_curl(), repr(o.ip_version))
o = common.parse(["wave", "install", "jq", "-6"])
check("-6 alone", o.ip_version == "6")
o = common.parse(["wave", "install", "jq", "--interface", "utun3"])
check("interface", o.interface == "utun3" and o.uses_curl())
o = common.parse(["wave", "install", "jq", "--resolve", "h:443:1.2.3.4",
                  "--resolve", "h:443:[::1]", "--resolve", "h:443:1.2.3.4"])
check("resolve repeatable + deduped", o.resolves == ["h:443:1.2.3.4", "h:443:[::1]"],
      repr(o.resolves))
o = common.parse(["wave", "install", "jq", "--ciphers", "ECDHE-RSA-AES128-GCM-SHA256",
                  "--tls13-ciphers", "TLS_AES_128_GCM_SHA256"])
check("ciphers", o.ciphers.startswith("ECDHE") and o.tls13_ciphers.startswith("TLS_"))

# invalid values exit with an error instead of passing a bad value to curl
def rejects(argv):
    try:
        common.parse(argv)
    except SystemExit:
        return True
    return False
check("retry too large", rejects(["wave", "install", "jq", "--retry", "21"]))
check("retry not a number", rejects(["wave", "install", "jq", "--retry", "x"]))
check("retry-delay too large", rejects(["wave", "install", "jq", "--retry-delay", "10min"]))
check("interface with space", rejects(["wave", "install", "jq", "--interface", "en 0"]))
check("resolve without port", rejects(["wave", "install", "jq", "--resolve", "h:1.2.3.4"]))
check("resolve addr starting with dash",
      rejects(["wave", "install", "jq", "--resolve", "h:443:-o"]))
check("ciphers with space", rejects(["wave", "install", "jq", "--ciphers", "A B"]))
check("-4 with -6", rejects(["wave", "install", "jq", "-4", "-6"]))

# -x is the short form of --proxy: accepted after a space and at the end of a
# short-flag cluster; inline values and bad schemes are rejected
o = common.parse(["wave", "install", "jq", "-x", "http://127.0.0.1:8080"])
check("-x proxy", o.proxy == "http://127.0.0.1:8080", repr(o.proxy))
o = common.parse(["wave", "install", "jq", "-vx", "socks5://127.0.0.1:1080"])
check("-vx cluster proxy", o.proxy == "socks5://127.0.0.1:1080" and o.verbose,
      repr((o.proxy, o.verbose)))
o = common.parse(["wave", "install", "jq", "-x=http://127.0.0.1:8080"])
check("-x=proxy", o.proxy == "http://127.0.0.1:8080", repr(o.proxy))
o = common.parse(["wave", "install", "jq", "-vx=https://proxy.example:8443"])
check("-vx=proxy", o.proxy == "https://proxy.example:8443" and o.verbose,
      repr((o.proxy, o.verbose)))
check("-x bad scheme", rejects(["wave", "install", "jq", "-x", "ftp://127.0.0.1:21"]))
check("-x= bad scheme", rejects(["wave", "install", "jq", "-x=ftp://127.0.0.1:21"]))
check("-x missing value", rejects(["wave", "install", "jq", "-x"]))
check("-x= missing value", rejects(["wave", "install", "jq", "-x="]))
check("-x rejects attached value", rejects(["wave", "install", "jq", "-xhttp://127.0.0.1:8080"]))

# this group appears in the curl arguments, and 0 is not treated as "not given"
cfg2 = dict(cfg, retry=0, retry_delay=9, ip_version="6",
            resolves=["h:443:1.2.3.4"], interface="utun3",
            ciphers="ECDHE-X", tls13_ciphers="TLS_X")
args2 = curl.base_args(cfg2, exe)
pairs = list(zip(args2, args2[1:]))
check("retry 0 reaches curl", ("--retry", "0") in pairs, " ".join(args2))
check("retry-delay reaches curl", ("--retry-delay", "9") in pairs)
check("-6 reaches curl", "-6" in args2)
check("--resolve reaches curl", ("--resolve", "h:443:1.2.3.4") in pairs)
check("--interface reaches curl", ("--interface", "utun3") in pairs)
check("--ciphers reaches curl", ("--ciphers", "ECDHE-X") in pairs)
check("--tls13-ciphers reaches curl", ("--tls13-ciphers", "TLS_X") in pairs)
check("no -4 when -6 given", "-4" not in args2)

# the bundled curl absolute path; missing it must raise
got = curl.require(os.environ["BASE"])
check("require absolute", got == exe, f"{got!r} != {exe!r}")
os.unlink(exe)
try:
    curl.require(os.environ["BASE"])
    problems.append("require: missing curl did not raise")
except curl.Missing:
    pass

if problems:
    print("\n".join(problems))
    sys.exit(1)
PY

section "Parsing and argument mapping"
if BASE="$BASE" REPO="$REPO_DIR" "$PYTHON" "$WORK/test.py"; then
    pass "space/equals/leading symbols, tokenising and curl argument mapping"
else
    fail "parsing or argument mapping failed"
fi

section "Downloads go through <prefix>/libexec/curl"
# Put the fake curl back; it logs the received arguments and writes 8 bytes.
cp "$BASE/libexec/curl" "$BASE/libexec/curl.bak" 2>/dev/null || true
if [ ! -x "$BASE/libexec/curl" ]; then
    cp "$BASE/libexec/curl.bak" "$BASE/libexec/curl" 2>/dev/null || true
fi
cat > "$WORK/download.py" <<'PY'
import os, sys
from pathlib import Path
sys.path[:0] = [os.path.join(os.environ["REPO"], p) for p in ("cli", "net", "config", "lib", "pkg", "surfboard")]
import pkginstaller, timeouts
cfg = {"timeout": timeouts.Budget(), "transport": "curl", "resume": False,
       "limit_rate": None, "proxy": None, "http_version": "2",
       "proto": "=https", "proto_redir": "", "proto_default": "",
       "tls_version": "", "tls_max": ""}
out = Path(os.environ["OUT"])
pkginstaller.download_file("https://example.invalid/x", out, cfg, "wave install x", "x")
print(out.read_text())
PY
# The fake curl was deleted inside test.py; rebuild one (same content)
mkdir -p "$BASE/libexec"
cat > "$BASE/libexec/curl" <<'FAKE'
#!/bin/sh
printf '%s\n' "$@" > "$CURL_ARGS_LOG"
out=""; prev=""
for arg in "$@"; do
    if [ "$prev" = "-o" ]; then out="$arg"; fi
    prev="$arg"
done
case " $* " in
    *" -I "*) printf 'HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n' ;;
    *) [ -n "$out" ] && printf 'abcdefgh' > "$out" ;;
esac
exit 0
FAKE
chmod 755 "$BASE/libexec/curl"
OUT="$WORK/out.bin" CURL_ARGS_LOG="$WORK/args.log" SUMMERWAVE_TEST="$WORK" REPO="$REPO_DIR" \
    "$PYTHON" "$WORK/download.py" >/dev/null 2>&1 || true
if [ -f "$WORK/out.bin" ] && [ "$(cat "$WORK/out.bin")" = "abcdefgh" ]; then
    pass "the download wrote the fake curl's output"
else
    fail "the download did not go through libexec/curl"
fi
if grep -q -- "--http2" "$WORK/args.log" 2>/dev/null; then
    pass "curl received --http2"
else
    fail "curl did not receive --http2: $(cat "$WORK/args.log" 2>/dev/null | tr '\n' ' ' || true)"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [ "$FAILED" -eq 0 ]; then
    exit 0
fi
exit 1
