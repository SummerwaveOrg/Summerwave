#!/bin/bash

# openssl_cli_test.bash
# 内置 openssl（<安装根>/libexec/openssl）的三条契约：
#
#   1. 它是**唯一**的哈希与验签实现来源：装了它就不再看 PATH 上哪一份；
#   2. 一个都没有时**明确失败**，绝不静默放行或抛 Python 栈；
#   3. install.sh 里的硬编码校验值与 config/runtime.toml 一致（走散测试）。
#
# 全程离线：验签用现场生成的密钥，不碰网络。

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

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1（期望 $3，实际 $2）"; fi; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var" "$BASE/libexec"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

echo "========== 1. 校验值与镜像表一致 =========="
if "$PYTHON" "$REPO_DIR/scripts/check_runtime_shas.py" >/dev/null 2>&1; then
    pass "runtime.toml 与 install.sh 的 4 个平台校验值一致"
else
    fail "runtime.toml 与 install.sh 不一致：$( "$PYTHON" "$REPO_DIR/scripts/check_runtime_shas.py" 2>&1 | head -3 )"
fi

echo "========== 2. 有自带 openssl 时优先用它 =========="
# 用系统那份当样本：/usr/bin/openssl 只链 libSystem（LibreSSL）。
# 不要用 `command -v openssl` —— 在装了 SeaLane openssl 包的机器上它指向
# /opt/macwave/bin/openssl，那是动态链接的，离开 Shore/ 的 lib/ 起不来。
SYSTEM_OPENSSL="/usr/bin/openssl"
if [[ -z "$SYSTEM_OPENSSL" ]]; then
    fail "这台机器没有 openssl，无法准备被测样本（跳过本节）"
else
    # 用软链而不是拷贝：Apple Silicon 上把 /usr/bin/openssl 复制到别处会被
    # AMFI 直接 SIGKILL（签名跟着路径走）。软链过去仍是那个已签名的文件，
    # 对 `os.access(X_OK)` 与执行都成立 —— 这一节要验的是「选谁」，不是「复制」。
    ln -sf "$SYSTEM_OPENSSL" "$BASE/libexec/openssl"
    chosen=$(MACWAVE_TEST="$ROOT" "$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/net', '$BASE/pkg', '$BASE/cli', '$BASE/surfboard']
import selfupdate
print(selfupdate.openssl_executable()[0])
" 2>&1)
    check "selfupdate 选中 libexec/openssl" "$chosen" "$BASE/libexec/openssl"

    # 端到端：用自带那份签一个样本，再走 selfupdate._verify 验回来。
    # PATH 里故意只放一个空目录 —— 证明这条路上没有退回系统 openssl。
    printf 'signed payload\n' > "$WORK/doc"
    "$BASE/libexec/openssl" genrsa -out "$WORK/key.pem" 2048 >/dev/null 2>&1
    "$BASE/libexec/openssl" rsa -in "$WORK/key.pem" -pubout -out "$WORK/pub.pem" >/dev/null 2>&1
    "$BASE/libexec/openssl" dgst -sha256 -sign "$WORK/key.pem" -out "$WORK/doc.sig" "$WORK/doc"
    ABS_PYTHON="$(command -v "$PYTHON")"
    verdict=$(mkdir -p "$WORK/emptybin" && PATH="$WORK/emptybin" MACWAVE_TEST="$ROOT" "$ABS_PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/net', '$BASE/pkg', '$BASE/cli', '$BASE/surfboard']
import selfupdate
print('good', selfupdate._verify('$WORK/doc', '$WORK/doc.sig', '$WORK/pub.pem'))
open('$WORK/doc', 'w').write('tampered payload\n')
print('bad ', selfupdate._verify('$WORK/doc', '$WORK/doc.sig', '$WORK/pub.pem'))
" 2>&1)
    check "自带 openssl 验签：好的过、改过的不过" \
        "$(echo "$verdict" | tr '\n' ' ' | sed 's/ *$//')" "good True bad  False"
fi

echo "========== 3. 一个 openssl 都没有时明确失败 =========="
out=$(MACWAVE_TEST="$ROOT" "$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/net', '$BASE/pkg', '$BASE/cli', '$BASE/surfboard']
import selfupdate
# 模拟「这台机器一份 openssl 都没有」：把候选全判成不可执行
import os
real_access = os.access
os.access = lambda path, mode: False if 'openssl' in str(path) else real_access(path, mode)
import shutil
shutil.which = lambda name, *a, **k: None
try:
    selfupdate._verify('$WORK/doc', '$WORK/doc.sig', '$WORK/pub.pem')
    print('NOT-RAISED')
except SystemExit as exit_code:
    print('EXIT', exit_code.code)
" 2>&1)
if [[ "$out" == *"EXIT 1"* && "$out" == *"no openssl to verify"* ]]; then
    pass "没有 openssl → 写清原因并退出 1，不是 traceback"
else
    fail "缺 openssl 时的行为不对：$(echo "$out" | tail -3 | tr '\n' ' ')"
fi

echo "========== 4. install.sh 的哈希工具选择 =========="
# 把两个函数抠出来跑：install.sh 末尾会执行 main，不能直接 source。
{
    sed -n '/^mw_sha256_pick()/,/^}/p' "$BASE/lib/install.sh"
    sed -n '/^mw_sha256()/,/^}/p' "$BASE/lib/install.sh"
} > "$WORK/hashfn.sh"
check "mw_sha256 优先用 libexec/openssl" \
    "$(LIBEXEC_DIR="$BASE/libexec" bash -c "
        RED_BOLD=''; RESET=''
        source '$WORK/hashfn.sh'
        printf 'summerwave\n' > '$WORK/f'
        # 直接调用、把输出重定向到文件：\$(mw_sha256 …) 会开子 shell，
        # _MW_SHA256_KIND 是在那个子 shell 里设的，外面读不到。
        mw_sha256 '$WORK/f' > '$WORK/digest'
        printf '%s %s\n' \"\$_MW_SHA256_KIND\" \"\$(cat '$WORK/digest')\"
    " 2>&1)" \
    "openssl $(printf 'summerwave\n' | "$BASE/libexec/openssl" dgst -sha256 -r | awk '{print $1}')"

check "自带那份不在时退回绝对路径（不当成空串）" \
    "$(LIBEXEC_DIR="$WORK/nonexistent" bash -c "
        RED_BOLD=''; RESET=''
        source '$WORK/hashfn.sh'
        printf 'summerwave\n' > '$WORK/f'
        printf '%s\n' \"\$(mw_sha256 '$WORK/f')\"
    " 2>&1)" \
    "$(printf 'summerwave\n' | shasum -a 256 | awk '{print $1}')"

# 不能靠清空 PATH 来模拟「一个都没有」：awk 也在 PATH 里，那一来先挂的是 awk，
# 验的就不是我们的分支了。改成让挑选函数直接报「找不到」。
out=$(LIBEXEC_DIR="$WORK/nonexistent" bash -c "
    RED_BOLD=''; RESET=''
    source '$WORK/hashfn.sh'
    mw_sha256_pick() { return 1; }
    mw_sha256 '$WORK/f'
" 2>&1; echo "rc=$?")
if [[ "$out" == *"no sha256 tool"* && "$out" == *"rc=1"* ]]; then
    pass "一个工具都没有时明确报错并退出 1"
else
    fail "缺工具时的输出不对：$(echo "$out" | tail -2 | tr '\n' ' ')"
fi

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="
[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All bundled openssl tests passed${RESET}"
