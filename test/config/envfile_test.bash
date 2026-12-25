#!/bin/bash

# envfile_test.bash
# 用户级设置文件与 `wave mirror set / unset / get`（config/envfile.py）。
#
# 为什么要有这份文件：镜像地址与凭据以前只活在 shell 环境里，而从 Finder 启动的
# 图形界面拿不到任何 shell 变量 —— 双击运行永远退回官方默认地址（国内常常连不上）。
#
# 钉五件事：
#   1. 位置：macOS 在 ~/Library/Application Support/Summerwave/env.sh，权限 0600；
#   2. 生效：文件里的值不需要 export，每条命令都读得到（连子进程 curl 也读得到）；
#   3. 优先级：真正的环境变量压过文件，不被文件覆盖；
#   4. 校验：非法地址不收（存下去会让之后每条命令都失败，报错位置离动手的地方很远）；
#   5. 不撒谎：`unset` 删掉就说删掉，本来没有就说没有；密码在输出里始终打码。

# 语言：英文断言，钉住 locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
PYTHON="${MACWAVE_PYTHON:-python3}"

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

# 整个测试都在测试根里跑：configpaths 读到它就自己把 HOME 搬进 $ROOT，
# 设置文件因此落在 $ROOT/Users/<你>/...，不碰真实的家目录。
export MACWAVE_TEST="$ROOT"

# MACWAVE_TEST 把 HOME 搬进测试根（configpaths 的规则：测试根 + 真实 HOME 的相对路径），
# 所以设置文件落在 $ROOT/Users/<你>/Library/Application Support/Summerwave/env.sh
if [[ "$(uname -s)" == "Darwin" ]]; then
    FILE="$ROOT${HOME}/Library/Application Support/Summerwave/env.sh"
else
    FILE="$ROOT${XDG_CONFIG_HOME:-$HOME/.config}/summerwave/env.sh"
fi

# 所有变量都清掉：外层 shell 里可能就设着（开发机上常常是镜像地址），
# 不清掉就分不出「文件生效」还是「环境变量生效」
run_wave() {
    env -u SUMMERWAVE_API_DOMAIN -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN \
        -u SUMMERWAVE_CORE_DOMAIN -u SUMMERWAVE_PYTHON_DOMAIN -u SUMMERWAVE_RELEASE_DOMAIN \
        -u MACWAVE_PIP_INDEX \
        "$PYTHON" "$BASE/lib/wave.py" "$@"
}

echo "========== 1. 还没有文件时 =========="

out=$(run_wave mirror 2>&1)
case "$out" in
    *"api      default"*) pass "没有文件时一切走内置默认值" ;;
    *) fail "默认值不对：$(printf '%s' "$out" | head -4)" ;;
esac
[[ -f "$FILE" ]] && fail "什么都没设就写了文件" || pass "没有文件也不报错"

echo "========== 2. set 会写文件并立即生效 =========="

out=$(run_wave mirror set api "https://mirror.example.cn/Summerwave/sealane/HEAD" 2>&1)
case "$out" in
    *"api is now"*) pass "set 说清了改了什么" ;;
    *) fail "set 输出不对：${out}" ;;
esac
[[ -f "$FILE" ]] && pass "文件写出来了" || fail "文件没写：$FILE"

perms=$(stat -f "%Sp" "$FILE" 2>/dev/null || stat -c "%a" "$FILE" 2>/dev/null)
case "$perms" in
    -rw-------|600) pass "权限是 0600（可能有凭据）" ;;
    *) fail "权限是 ${perms}，应当只有属主可读写" ;;
esac

out=$(run_wave mirror 2>&1)
case "$out" in
    *"api      file"*) pass "不用 export，命令自己读到了它" ;;
    *) fail "文件里的值没生效：$(printf '%s' "$out" | head -4)" ;;
esac

# 子进程（bash 阶段的 curl）也要读到：文件的值是补进环境变量的，不是只在 Python 里用
RESULT=$("$PYTHON" - "$BASE" <<'PY'
import os, subprocess, sys
from pathlib import Path

base = Path(sys.argv[1])
sys.path[:0] = [str(base / name) for name in
                ("lib", "config", "pkg", "net", "cli", "surfboard")]
import envfile
# 用一个干净的环境：外层 shell 里可能就设着这个变量，那样 apply() 本来就不该覆盖它
clean = {}
applied = envfile.apply(clean)
child = subprocess.run(["/bin/sh", "-c", 'printf %s "$SUMMERWAVE_API_DOMAIN"'],
                       capture_output=True, text=True, env=clean)
print("ok" if child.stdout.startswith("https://mirror.example.cn") else
      "child saw %r (applied=%s)" % (child.stdout, applied))
PY
)
[[ "$RESULT" == "ok" ]] && pass "子进程（shell 阶段）也读得到" || fail "$RESULT"

echo "========== 3. 环境变量压过文件 =========="

out=$(env -u SUMMERWAVE_BOTTLE_DOMAIN SUMMERWAVE_API_DOMAIN="https://env.example.cn/api" \
      "$PYTHON" "$BASE/lib/wave.py" mirror 2>&1)
case "$out" in
    *"env.example.cn"*) pass "真正的环境变量优先" ;;
    *) fail "环境变量被文件盖掉了：$(printf '%s' "$out" | head -4)" ;;
esac

echo "========== 4. 非法地址不收 =========="

out=$(run_wave mirror set bottle "not-a-url" 2>&1)
rc=$?
[[ "$rc" -ne 0 ]] && pass "非法地址被拒绝" || fail "非法地址竟然存下去了"
case "$out" in
    *"missing a scheme"*) pass "报错说清哪里不对" ;;
    *) fail "报错不清：$out" ;;
esac
run_wave mirror 2>&1 | grep -q "bottle   .*not-a-url" && fail "坏地址进了文件" \
    || pass "坏地址没有写进文件"

out=$(run_wave mirror set bogus x 2>&1)
[[ $? -ne 0 ]] && pass "不认识的设置名被拒绝" || fail "unknown setting 竟然成功"

echo "========== 5. 密码打码 =========="

run_wave mirror set deps "https://user:secret@mirror.example.cn/deps" >/dev/null 2>&1
out=$(run_wave mirror 2>&1)
case "$out" in
    *secret*) fail "密码被打进了终端输出" ;;
    *"user:******@mirror.example.cn"*) pass "密码打码，用户名保留" ;;
    *) fail "打码形状不对：$(printf '%s' "$out" | grep deps)" ;;
esac
case "$(cat "$FILE")" in
    *secret*) pass "文件里存的是真值（它必须能用）" ;;
    *) fail "文件里没存真值，存了也没法用" ;;
esac

echo "========== 6. unset =========="

out=$(run_wave mirror unset api 2>&1)
case "$out" in
    *"no longer set"*) pass "删掉时明说删掉了" ;;
    *) fail "unset 输出不对：$out" ;;
esac
out=$(run_wave mirror unset api 2>&1)
case "$out" in
    *"was not set"*) pass "本来没有时也说实话" ;;
    *) fail "第二次 unset 不该说删掉了：$out" ;;
esac
out=$(run_wave mirror 2>&1)
case "$out" in
    *"api      default"*) pass "删掉之后回到默认值" ;;
    *) fail "删掉之后没回到默认：$(printf '%s' "$out" | head -4)" ;;
esac

echo "========== 6b. set --all：一个站点地址摊成七条 =========="

# 给不懂命令行的人只需要记一个地址。`--all` 把站点根摊成七条设置 ——
# 站点布局是我们自己铺的（sealane/ bottle/ deps/ core/ release/ python/ runtime/），
# 所以可以推导，不必让人一条条敲。
out=$(run_wave mirror set --all "https://user:pw@mirror.example.cn/Summerwave" 2>&1)
case "$out" in
    *"Saved in"*) pass "set --all 写进去了" ;;
    *) fail "set --all 失败：${out}" ;;
esac

out=$(run_wave mirror --raw --only-set 2>&1)
for needle in "sealane/HEAD" "/Summerwave/bottle" "/Summerwave/deps" \
              "/Summerwave/core" "/Summerwave/release" "/Summerwave/python" \
              "/Summerwave/runtime"; do
    case "$out" in
        *"$needle"*) ;;
        *) fail "set --all 之后缺少 ${needle}：$(printf '%s' "$out" | head -3)" ;;
    esac
done
pass "七条地址都指向同一个站点"

# 把 api 的完整地址再喂给 --all，不能变成 …/sealane/HEAD/bottle
out=$(run_wave mirror set --all "https://user:pw@mirror.example.cn/Summerwave/sealane/HEAD" 2>&1)
out=$(run_wave mirror --raw --only-set 2>&1)
case "$out" in
    *"sealane/HEAD/bottle"*) fail "set --all 没有退回站点根：$(printf '%s' "$out" | grep bottle)" ;;
    *) pass "已知后缀会被退回到站点根" ;;
esac

echo "========== 7. --json 与帮助 =========="

out=$(run_wave mirror get --json 2>&1)
"$PYTHON" -c "
import json, sys
doc = json.loads(sys.argv[1])
rows = {row['name']: row for row in doc['mirrors']}
assert 'api' in rows and 'deps' in rows, rows.keys()
assert rows['deps']['source'] == 'file', rows['deps']
assert 'secret' not in json.dumps(doc), '密码出现在 --json 里'
print('ok')
" "$out" >/dev/null 2>&1 && pass "get --json 形状对、不含明文密码" || fail "get --json 不对：$out"

out=$(run_wave mirror --help 2>&1)
case "$out" in
    *"m"*"set"*) pass "帮助里提到 set" ;;
    *) fail "帮助没提 set/unset" ;;
esac

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All envfile tests passed${RESET}"
