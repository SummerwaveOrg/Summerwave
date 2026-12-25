#!/bin/bash

# fallback_test.bash
# 「镜像上没有这个版本」时的回退契约，以及镜像各自的保留策略。
#
# 两件事一起测，因为它们是一对：
#   · 保留策略（scripts/prune_payloads.py）让镜像只留最新 N 个版本的**产物**；
#   · 被剪掉的版本还能不能装，靠客户端的回退 —— 但回退拿到的字节与索引里的
#     sha256 不是同一份（服务端重打包过），所以**必须问人**，问不到人就不许降级。
#
# 这里证明的是判定与取舍，不是完整安装：起网络的那部分用本地 http.server 演。

# 语言：英文断言，钉住 locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"
source "$REPO_DIR/scripts/components.sh"

FAILED=0
PASSED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1（期望 $3，实际 $2）"; fi; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
SERVER_PID=""
cleanup() {
    [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

echo "========== 1. resolve_payload 决定「能不能回退」 =========="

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
" 2>&1)
check "配了镜像 + https 上游 → 可回退" \
    "$(echo "$out" | grep '^custom+https' | awk '{print $2 $3}')" "TrueTrue"
check "官方源（没配镜像）→ 不回退" \
    "$(echo "$out" | grep '^official+https' | awk '{print $2 $3}')" "FalseTrue"
check "上游是明文 http → 地址被丢掉" \
    "$(echo "$out" | grep '^custom+http ' | awk '{print $2 $3}')" "FalseFalse"
check "记录没有上游地址 → 不回退" \
    "$(echo "$out" | grep '^custom+none' | awk '{print $2 $3}')" "FalseFalse"

echo "========== 2. 回退必须问到人 =========="

ask() {
    local mode="$1" answer="$2"
    MACWAVE_TEST="$ROOT" MODE="$mode" ANSWER="$answer" "$PYTHON" - <<PY 2>&1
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
# 一律写 stderr：--json-progress 会把 fd 1 指到 /dev/null（那是它的本意）
print("RESULT", pkginstaller.confirm_upstream_fallback("jq", "1.8.2", "https://example.com/jq.tar.gz"),
      file=sys.stderr)
PY
}

check "回答 y → 同意回退" "$(ask plain 'y' | grep -o 'RESULT.*')" "RESULT True"
check "回答 n → 拒绝回退" "$(ask plain 'n' | grep -o 'RESULT.*')" "RESULT False"
check "回车（默认 N）→ 拒绝" "$(ask plain '' | grep -o 'RESULT.*')" "RESULT False"
check "-y / --yes → 不提问就同意" "$(ask yes 'n' | grep -o 'RESULT.*')" "RESULT True"
check "-s 静默问不到人 → 拒绝" "$(ask silent 'y' | grep -o 'RESULT.*')" "RESULT False"
check "--no 事先拒绝 → 不提问就拒绝" "$(ask no 'y' | grep -o 'RESULT.*')" "RESULT False"
check "--json-progress 问不到人 → 拒绝" "$(ask progress 'y' | grep -o 'RESULT.*')" "RESULT False"

echo "========== 3. 镜像探活只看 404 =========="

mkdir -p "$WORK/serve/bottle/jq" "$WORK/empty"
printf 'hello\n' > "$WORK/serve/bottle/jq/jq@1.8.2.macos-arm64.tar.bz2"
# 端口先要一个空号再起服务：`http.server 0` 把真实端口写在日志里，而日志有缓冲，
# 等待它出现会让这一步变得不确定（还要处理日志格式）。
PORT=$("$PYTHON" -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
(
    cd "$WORK/serve" && exec "$PYTHON" -u -m http.server "$PORT" --bind 127.0.0.1
) > "$WORK/serve.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do
    "$PYTHON" -c "
import socket, sys
s = socket.socket()
s.settimeout(0.2)
sys.exit(0 if s.connect_ex(('127.0.0.1', $PORT)) == 0 else 1)" && break
    sleep 0.1
done
if [[ -z "${PORT:-}" ]]; then
    fail "本地 http.server 没起来，跳过后面的探活断言"
else
    probe_out=$(MACWAVE_TEST="$ROOT" "$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/pkg', '$BASE/net', '$BASE/cli', '$BASE/surfboard']
import pkginstaller
present = 'http://127.0.0.1:$PORT/bottle/jq/jq@1.8.2.macos-arm64.tar.bz2'
absent = 'http://127.0.0.1:$PORT/bottle/jq/jq@9.9.9.macos-arm64.tar.bz2'
print('present', pkginstaller.mirror_has_payload(present, {'proxy': '', 'timeout': None}))
print('absent', pkginstaller.mirror_has_payload(absent, {'proxy': '', 'timeout': None}))
" 2>&1)
    check "文件在 → 认为有" "$(echo "$probe_out" | grep '^present' | awk '{print $2}')" "True"
    check "404 → 认为没有" "$(echo "$probe_out" | grep '^absent' | awk '{print $2}')" "False"
    kill "$SERVER_PID" 2>/dev/null
    SERVER_PID=""
fi

echo "========== 4. 保留策略只剪旧版本、不碰 deps =========="

MIRROR="$WORK/mirror"
mkdir -p "$MIRROR/bottle/jq" "$MIRROR/bottle/dua" "$MIRROR/deps/libz"
for v in 1.6 1.7.1 1.8.2 1.9.0; do
    : > "$MIRROR/bottle/jq/jq@$v.macos-arm64.tar.bz2"
done
for v in 3.0.3 3.1.0 3.1.1; do
    : > "$MIRROR/bottle/dua/dua@$v.linux-amd64.tar.bz2"
done
: > "$MIRROR/deps/libz/libz@1.3.2.macos-arm64.tar.bz2"

"$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$MIRROR" --keep-versions 2 >/dev/null 2>&1
check "jq 只剩最新两个" \
    "$(find "$MIRROR/bottle/jq" -type f -name '*.tar.bz2' | wc -l | tr -d ' ')" "2"
check "留下的确实是 1.8.2 与 1.9.0" \
    "$(find "$MIRROR/bottle/jq" -type f -name '*.tar.bz2' -exec basename {} \; | sort | tr '\n' ' ')" \
    "jq@1.8.2.macos-arm64.tar.bz2 jq@1.9.0.macos-arm64.tar.bz2 "
check "另一个包也按同一规则" \
    "$(find "$MIRROR/bottle/dua" -type f -name '*.tar.bz2' | wc -l | tr -d ' ')" "2"
check "deps 一个都不删" \
    "$(find "$MIRROR/deps" -type f | wc -l | tr -d ' ')" "1"
check "keep-versions 1 时只留最新的那个" \
    "$("$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$MIRROR" --keep-versions 1 >/dev/null 2>&1; \
       find "$MIRROR/bottle/jq" -type f -name '*.tar.bz2' -exec basename {} \; | tr -d '\n')" \
    "jq@1.9.0.macos-arm64.tar.bz2"
check "keep-versions 0 被拒绝（0 表示不剪，由调用方跳过）" \
    "$("$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$MIRROR" --keep-versions 0 >/dev/null 2>&1; echo $?)" "2"

echo "========== 4b. 按包名的例外（单件太大的包留得少）=========="

BIGMIRROR="$WORK/mirror-big"
mkdir -p "$BIGMIRROR/bottle/ollama" "$BIGMIRROR/bottle/jq"
for v in 0.40.11 0.40.21 0.40.22; do
    : > "$BIGMIRROR/bottle/ollama/ollama@$v.linux-amd64.tar.bz2"
done
for v in 1.7 1.8 1.9; do
    : > "$BIGMIRROR/bottle/jq/jq@$v.macos-arm64.tar.bz2"
done

"$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$BIGMIRROR" --keep-versions 3 >/dev/null 2>&1
check "ollama 只留最新的一个（1.9 GB 一件，留 3 个放不下）" \
    "$(find "$BIGMIRROR/bottle/ollama" -type f -exec basename {} \; | tr -d '\n')" \
    "ollama@0.40.22.linux-amd64.tar.bz2"
check "同一个 --keep-versions 3 对别的包仍然生效" \
    "$(find "$BIGMIRROR/bottle/jq" -type f -name '*.tar.bz2' | wc -l | tr -d ' ')" "3"
check "--keep-package 能从命令行加例外" \
    "$("$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$BIGMIRROR" --keep-versions 3 \
         --keep-package jq=1 >/dev/null 2>&1; \
       find "$BIGMIRROR/bottle/jq" -type f -exec basename {} \; | tr -d '\n')" \
    "jq@1.9.macos-arm64.tar.bz2"
check "--keep-package 格式不对要报错" \
    "$("$PYTHON" "$REPO_DIR/scripts/prune_payloads.py" --mirror "$BIGMIRROR" --keep-versions 3 \
         --keep-package jq 2>/dev/null; echo $?)" "2"

echo "========== 4c. 同步下载也知道保留策略（issue #15）=========="

# 第 5 步（sync_payloads）如果照旧拉「索引里列出的每一个产物」，第 5.5 步刚剪掉的
# 旧版本下一轮又会被拉回来。retention_filter 让它只拉保留策略会留下的那些。
"$PYTHON" - "$REPO_DIR/scripts" > "$WORK/sp_out.txt" 2>&1 <<'PYEOF'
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

check "keep-versions 2 时 jq 只拉最新两个" \
    "$(grep '^jq:' "$WORK/sp_out.txt" | awk '{print $2}')" "1.8,1.9"
check "按包名的例外同样生效（ollama 只拉最新一个）" \
    "$(grep '^ollama:' "$WORK/sp_out.txt" | awk '{print $2}')" "0.40.22"
check "keep-versions 0 = 不限（全部拉）" \
    "$(grep '^unlimited:' "$WORK/sp_out.txt" | awk '{print $2}')" "6"

echo "========== 5. 策略文件 =========="

"$PYTHON" "$REPO_DIR/scripts/write_mirror_policy.py" --root "$MIRROR" --keep-versions 3 >/dev/null 2>&1
check "写出的 versions 与参数一致" \
    "$("$PYTHON" -c "import json,sys;print(json.load(open('$MIRROR/mirror.json'))['retention']['versions'])")" "3"
"$PYTHON" "$REPO_DIR/scripts/write_mirror_policy.py" --root "$MIRROR" --clear >/dev/null 2>&1
check "--clear 会删掉策略文件" "$([[ -f "$MIRROR/mirror.json" ]] && echo yes || echo no)" "no"
check "策略文件记下按包名的例外" \
    "$("$PYTHON" "$REPO_DIR/scripts/write_mirror_policy.py" --root "$MIRROR" --keep-versions 3 >/dev/null 2>&1; \
       "$PYTHON" -c "import json;print(json.load(open('$MIRROR/mirror.json'))['package_overrides']['ollama'])")" "1"

echo "========== 6. 镜像没有这个包时，询问是否改试官方源 =========="

# 6a. confirm_official_source 的提问语义：[Y/n] 默认同意，但 EOF / --no / 静默按拒绝。
ask_official() {
    local mode="$1" answer="$2"
    env -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
        MACWAVE_TEST="$ROOT" SUMMERWAVE_API_DOMAIN="https://mirror.example.com/idx" \
        MODE="$mode" ANSWER="$answer" "$PYTHON" - <<PY 2>&1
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

check "回车（默认 Y）→ 同意并切到官方源" \
    "$(ask_official plain $'\n' | grep -o 'RESULT.*')" "RESULT True True"
check "回答 y → 同意并切到官方源" \
    "$(ask_official plain $'y\n' | grep -o 'RESULT.*')" "RESULT True True"
check "回答 n → 拒绝，仍用镜像" \
    "$(ask_official plain $'n\n' | grep -o 'RESULT.*')" "RESULT False False"
check "EOF（没有终端的答复）→ 拒绝" \
    "$(ask_official plain '' | grep -o 'RESULT.*')" "RESULT False False"
check "-y / --yes → 不提问直接同意" \
    "$(ask_official yes '' | grep -o 'RESULT.*')" "RESULT True True"
check "--no → 不提问直接拒绝" \
    "$(ask_official no $'y\n' | grep -o 'RESULT.*')" "RESULT False False"
check "-s 静默 → 拒绝" \
    "$(ask_official silent $'y\n' | grep -o 'RESULT.*')" "RESULT False False"
check "--json-progress → 拒绝" \
    "$(ask_official progress $'y\n' | grep -o 'RESULT.*')" "RESULT False False"

# 6b. force_official / restore_official：切过去用默认地址、恢复后回镜像
out=$(env -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
      SUMMERWAVE_API_DOMAIN="https://mirror.example.com/idx" "$PYTHON" - <<PY 2>&1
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
check "切换与恢复都不丢原镜像" "$out" "RESULT True True True False"

# 6c. 端到端：镜像清单没有 jq，答 y 后从官方地址取到版本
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
(
    cd "$OFSERVE" && exec "$PYTHON" -u -m http.server "$OPORT" --bind 127.0.0.1
) > "$WORK/official-serve.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do
    "$PYTHON" -c "
import socket, sys
s = socket.socket(); s.settimeout(0.2)
sys.exit(0 if s.connect_ex(('127.0.0.1', $OPORT)) == 0 else 1)" && break
    sleep 0.1
done

fetch_official_case() {
    local answer="$1"
    env -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
        MACWAVE_TEST="$ROOT" OPORT="$OPORT" ANSWER="$answer" "$PYTHON" - <<PY 2>&1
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
check "答 y → 切到官方源并取到版本" "$(echo "$out" | grep -o 'RESULT.*')" \
    "RESULT version 9.9.9 True"
out=$(fetch_official_case $'n\n')
check "答 n → 不切换并失败退出" "$(echo "$out" | grep -o 'RESULT.*')" \
    "RESULT exit 1 True"

# 指定了 @版本时走 fetch_common_fields：镜像 404 同样要问，同意后取官方 @common
fetch_common_case() {
    local answer="$1"
    env -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
        MACWAVE_TEST="$ROOT" OPORT="$OPORT" ANSWER="$answer" "$PYTHON" - <<PY 2>&1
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
check "@common 404 时答 y → 从官方源取到元数据" "$(echo "$out" | grep -o 'RESULT.*')" \
    "RESULT common jq True"
out=$(fetch_common_case $'n\n')
check "@common 404 时答 n → 不切换并失败退出" "$(echo "$out" | grep -o 'RESULT.*')" \
    "RESULT exit 1 True"
kill "$SERVER_PID" 2>/dev/null
SERVER_PID=""

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="
[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All fallback tests passed${RESET}"
