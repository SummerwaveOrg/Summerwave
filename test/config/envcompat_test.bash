#!/bin/bash

# envcompat_test.bash
# 环境变量的新旧名字互为别名（config/envcompat.py + lib/install.sh 里那份 shell 版）。
#
# 为什么要有这份文件：用户机器上写的是旧名（MACWAVE_API_DOMAIN、LINUXWAVE_BOTTLE_DOMAIN），
# 代码里读的是新名（SUMMERWAVE_*）。改名的失败方式是**静默的** —— 变量没被读到就
# 悄悄退回官方源，装包卡在连 GitHub 上，看起来像网络问题。所以别名规则要钉住：
#
#   1. 只有旧名 → 新名被补出来（三种前缀都算）；
#   2. 只有新名 → 两个旧名被补出来（还在读旧名的子脚本照旧工作）；
#   3. 都设了   → 新名赢，旧名跟着走（同一进程里两个名字永远同值）；
#   4. 幂等     → 再跑一遍什么都不改；
#   5. 无关变量 → 一个都不碰；
#   6. shell 版与 Python 版结论一致（install.sh / uninstall.sh 拿不到 Python）。

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8
export MACWAVE_ALLOW_UNSIGNED=1

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

# Python 侧：把环境当成字典传进去，不碰真实进程环境
py_apply() {
    "$PYTHON" - "$REPO_DIR" "$1" <<'PY'
import json, sys
from pathlib import Path

repo, payload = Path(sys.argv[1]), sys.argv[2]
sys.path.insert(0, str(repo / "config"))
import envcompat

env = dict(json.loads(payload).get("env") or {})
filled = envcompat.apply(env)
again = envcompat.apply(env)
print(json.dumps({"env": env, "filled": sorted(filled), "second": sorted(again)}))
PY
}

echo "========== 1. 只有旧名：新名补出来 =========="

out=$(py_apply '{"env": {"MACWAVE_API_DOMAIN": "https://old.example", "PATH": "/bin"}}' )
case "$out" in
    *'"SUMMERWAVE_API_DOMAIN": "https://old.example"'*) pass "MACWAVE_ → SUMMERWAVE_" ;;
    *) fail "MACWAVE_ 没补出 SUMMERWAVE_：$out" ;;
esac
case "$out" in
    *'"LINUXWAVE_API_DOMAIN": "https://old.example"'*) pass "另一个旧名也补齐了" ;;
    *) fail "LINUXWAVE_ 没补齐：$out" ;;
esac

out=$(py_apply '{"env": {"LINUXWAVE_BOTTLE_DOMAIN": "https://linux.example"}}' )
case "$out" in
    *'"SUMMERWAVE_BOTTLE_DOMAIN": "https://linux.example"'*) pass "LINUXWAVE_ → SUMMERWAVE_" ;;
    *) fail "LINUXWAVE_ 没补出 SUMMERWAVE_：$out" ;;
esac

echo "========== 2. 只有新名：旧名补出来 =========="

out=$(py_apply '{"env": {"SUMMERWAVE_TEST": "/tmp/sandbox"}}' )
case "$out" in
    *'"MACWAVE_TEST": "/tmp/sandbox"'*'"LINUXWAVE_TEST": "/tmp/sandbox"'*) \
        pass "SUMMERWAVE_ → 两个旧名" ;;
    *) fail "新名没补出旧名：$out" ;;
esac

echo "========== 3. 都设了：新名赢 =========="

out=$(py_apply '{"env": {"SUMMERWAVE_API_DOMAIN": "https://new.example", "MACWAVE_API_DOMAIN": "https://old.example"}}' )
case "$out" in
    *'"MACWAVE_API_DOMAIN": "https://new.example"'*) pass "旧名被对齐到新值（同进程内不会两个值）" ;;
    *) fail "旧名没跟着新名走：$out" ;;
esac

echo "========== 4. 幂等 =========="

out=$(py_apply '{"env": {"MACWAVE_CACERT": "/tmp/ca.pem"}}' )
case "$out" in
    *'"second": []'*) pass "第二次跑没有改动" ;;
    *) fail "第二次还在改：$out" ;;
esac

echo "========== 5. 无关变量一个都不碰 =========="

out=$(py_apply '{"env": {"PATH": "/bin", "MACWAVE_": "", "SUMMERWAVE_": ""}}' )
case "$out" in
    *'"PATH": "/bin"'*) pass "PATH 原样保留" ;;
    *) fail "PATH 被动过：$out" ;;
esac
case "$out" in
    *'"MACWAVE_": ""'*'"SUMMERWAVE_": ""'*) pass "空前缀不展开（没有键基名）" ;;
    *) fail "空前缀被展开了：$out" ;;
esac

echo "========== 6. shell 版（install.sh / uninstall.sh）与 Python 版一致 =========="

# 从两份脚本里各抠出同一个函数来跑 —— 它们必须是同一份逻辑，否则装机和运行时
# 会得出两套结论（这正是这一整类 bug 的来源）。
extract_fn() {
    "$PYTHON" - "$1" <<'PY'
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
start = text.index("summerwave_alias_env() {")
end = text.index("\nsummerwave_alias_env\n", start)
print(text[start:end])
PY
}

for script in lib/install.sh lib/uninstall.sh; do
    fn=$(extract_fn "$REPO_DIR/$script")
    [ -n "$fn" ] || { fail "$script 里找不到 summerwave_alias_env"; continue; }
    out=$(
        env -i PATH=/usr/bin:/bin MACWAVE_API_DOMAIN="https://shell.example" \
            /bin/bash -c "set -u
$fn
summerwave_alias_env
printf '%s|%s|%s' \"\${SUMMERWAVE_API_DOMAIN:-}\" \"\${MACWAVE_API_DOMAIN:-}\" \"\${LINUXWAVE_API_DOMAIN:-}\""
    )
    case "$out" in
        "https://shell.example|https://shell.example|https://shell.example") \
            pass "$script 的 shell 版补齐三个名字" ;;
        *) fail "$script 的 shell 版结果不对：$out" ;;
    esac
done

echo "========== 7. 真跑一遍 wave：旧名也能决定镜像地址 =========="

# MACWAVE_API_DOMAIN 指向一个假地址，`wave mirror` 应该显示它是 active ——
# 这条走的是完整链路（lib/wave.py 的 envcompat.apply → envvar.raw），
# 不是上面那种单元级的字典对比。
source "$REPO_DIR/scripts/components.sh"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
BASE="$(sandbox_prefix "$WORK/root")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

out=$(env -u SUMMERWAVE_API_DOMAIN -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
          -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN -u SUMMERWAVE_CORE_DOMAIN \
          -u SUMMERWAVE_PYTHON_DOMAIN -u SUMMERWAVE_RELEASE_DOMAIN \
          MACWAVE_TEST="$WORK/root" \
          MACWAVE_API_DOMAIN="https://legacy.example/Summerwave/sealane/HEAD" \
          "$PYTHON" "$BASE/lib/wave.py" mirror 2>&1)
case "$out" in
    *"https://legacy.example/Summerwave/sealane/HEAD"*env*) pass "旧名 MACWAVE_API_DOMAIN 被认了" ;;
    *) fail "旧名没生效：$(printf '%s' "$out" | head -6)" ;;
esac

# 反过来：新名同样生效（防止「只兼容旧名」这种半吊子实现）
out=$(env -u SUMMERWAVE_API_DOMAIN -u MACWAVE_API_DOMAIN -u LINUXWAVE_API_DOMAIN \
          -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN -u SUMMERWAVE_CORE_DOMAIN \
          -u SUMMERWAVE_PYTHON_DOMAIN -u SUMMERWAVE_RELEASE_DOMAIN \
          MACWAVE_TEST="$WORK/root" \
          SUMMERWAVE_API_DOMAIN="https://fresh.example/Summerwave/sealane/HEAD" \
          "$PYTHON" "$BASE/lib/wave.py" mirror 2>&1)
case "$out" in
    *"https://fresh.example/Summerwave/sealane/HEAD"*env*) pass "新名 SUMMERWAVE_API_DOMAIN 仍然生效" ;;
    *) fail "新名没生效：$(printf '%s' "$out" | head -6)" ;;
esac

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All envcompat tests passed${RESET}"
