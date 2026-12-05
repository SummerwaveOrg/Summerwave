#!/bin/bash

# network_flags_test.sh
# --http-version / --proto / --proto-redir / --proto-default / --tls-version /
# --tls-max 的解析、curl 参数映射，以及 <base>/libexec/curl 的绝对路径调用。
#
# 全程离线：curl 用一个会记录参数并写固定内容的假脚本代替，不碰网络。

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
PYTHON=${PYTHON:-python3}

# shellcheck source=./components.sh
source "$SCRIPT_DIR/components.sh"

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/network-flags.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT
BASE="$(sandbox_base_dir "$WORK")"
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

# 1. 空格、等号、以 - / = 开头的值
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

# 2. 词法：--proto 的值不能被拆成短旗标
check("tokens skip value",
      flags.tokens(["install", "jq", "--proto", "-all,+https", "--http2"],
                   value_flags={"--proto"}) == ["--proto", "--http2"])

# 3. curl 参数映射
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

# 4. 自带 curl 的绝对路径；缺了要报错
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

echo "========== 解析与参数映射 =========="
if BASE="$BASE" REPO="$REPO_DIR" "$PYTHON" "$WORK/test.py"; then
    pass "空格/等号/前导符号、词法与 curl 参数映射"
else
    fail "解析或参数映射失败"
fi

echo "========== 下载走 <base>/libexec/curl =========="
# 重新放回假 curl；它会记录收到的参数并写 8 字节。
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
# 假 curl 在 test.py 里被删掉过；重建一个（内容相同）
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
    "$PYTHON" "$WORK/download.py" >/dev/null 2>&1
if [ -f "$WORK/out.bin" ] && [ "$(cat "$WORK/out.bin")" = "abcdefgh" ]; then
    pass "下载写入的是假 curl 的输出"
else
    fail "下载没有走 libexec/curl"
fi
if grep -q -- "--http2" "$WORK/args.log" 2>/dev/null; then
    pass "curl 收到了 --http2"
else
    fail "curl 没收到 --http2：$(cat "$WORK/args.log" 2>/dev/null | tr '\n' ' ')"
fi

echo
echo "=========================================="
echo "🌊 Passed: $PASSED"
echo "🌊 Failed: $FAILED"
echo "=========================================="
[ "$FAILED" -eq 0 ] && exit 0 || exit 1
