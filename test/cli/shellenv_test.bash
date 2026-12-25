#!/bin/bash

# shellenv_test.bash
# `wave shellenv` 的两条不变量：
#
#   1. **启动器与 Python 的输出必须逐字一致。** 这条路径是刻意写成两份的：
#      `lib/wave` 启动器在 shell 层直接回答（2ms），`lib/shellenv.py` 是给
#      `python3 lib/wave.py shellenv` 走的（160ms，不能放进 ~/.zprofile）。
#      两份实现各自的理由都成立，唯一不能接受的是它们**慢慢走偏** —— 用户从
#      启动器拿到的和从 Python 拿到的必须是同一段 shell 代码。
#   2. eval 之后 `wave` 真的能用，且重复 eval 不会把 PATH 堆叠起来。
#
# 另外断言安装器不再替用户改 shell 配置（4.3 起只打印、不动手）。
#
# 全程离线，不装包、不发请求。

# 语言：install.sh 会按 locale / 系统首选语言自动切中文，断言因此会随开发者的
# 系统语言漂（中文 Mac 上所有英文断言一起红）。这里钉成英文 + 清掉外层的覆盖，
# 专测语言的那几段自己显式给 LANG。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

# 这些用例用的是赝品镜像，里面没有 latest.toml.sig，而验签 4.7 起是强制的
# （不通过就不装）。真实验签由 signature_test.bash 单独覆盖，这里放开。
export MACWAVE_ALLOW_UNSIGNED=1

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

# shellcheck source=./components.sh
source "$REPO_DIR/scripts/components.sh"

# 物理路径：configpaths 会 resolve() 测试根，/var → /private/var 的差异
# 会让两份输出对不上。
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

TEST_ROOT="$WORK/root"
HOME_DIR="$WORK/home"

# 安装根按平台写死，MACWAVE_TEST 把它映射进测试根：问客户端要，不自己拼。
export MACWAVE_TEST="$TEST_ROOT"
BASE="$(sandbox_prefix "$TEST_ROOT")"
mkdir -p "$HOME_DIR" "$BASE/var" "$BASE/bin" "$BASE/sbin"
copy_components "$BASE/"
printf "MACWAVE_VERSION='4.3.0'\n" > "$BASE/var/config.sh"

# ==========================================
# 从 install.sh 抽出启动器正文，渲染成一个真的启动器
# ==========================================
# 不 hand-write 一份「像启动器的东西」：那样测的是这份测试自己。
LAUNCHER_SRC="$REPO_DIR/lib/install.sh"
sed -n "/cat > \"\$tmp\" <<'LAUNCHER'/,/^LAUNCHER$/p" "$LAUNCHER_SRC" \
    | sed '1d;$d' > "$WORK/launcher.tpl"

if ! grep -q 'shellenv' "$WORK/launcher.tpl"; then
    echo -e "${RED_BOLD}🌊 Error: 没能从 install.sh 抽出含 shellenv 的启动器${RESET}"
    exit 1
fi

sed 's|#__MACWAVE_PYTHON__|MACWAVE_PYTHON=""|' "$WORK/launcher.tpl" > "$BASE/lib/wave"
chmod 755 "$BASE/lib/wave"
ln -sfn ../lib/wave "$BASE/bin/wave"

echo "========== 1. 启动器与 Python 逐字一致 =========="

FROM_LAUNCHER="$("$BASE/lib/wave" shellenv 2>&1)"
FROM_PYTHON="$(cd "$REPO_DIR" && MACWAVE_TEST="$TEST_ROOT" \
    MACWAVE_COMPONENT_PATHS="$(component_paths)" \
    BASE_LIB="$BASE/lib" "$PYTHON" - <<'PYEOF'
import os
import sys
sys.path[:0] = os.environ["MACWAVE_COMPONENT_PATHS"].split(os.pathsep)
from shellenv import render
from configpaths import load_prefix
sys.stdout.write(render(load_prefix()))
PYEOF
)"

if [[ -z "$FROM_LAUNCHER" ]]; then
    fail "启动器什么都没输出"
elif [[ "$FROM_LAUNCHER" == "$FROM_PYTHON" ]]; then
    pass "两份输出逐字相同"
else
    fail "启动器与 Python 的输出不一致"
    diff <(printf '%s' "$FROM_LAUNCHER") <(printf '%s' "$FROM_PYTHON") | sed 's/^/    /'
fi

echo
echo "========== 2. 输出只有 shell 语句 =========="

if [[ "$FROM_LAUNCHER" == *"🌊"* ]]; then
    fail "输出里混进了 🌊 —— 它会被 eval 执行"
else
    pass "没有 🌊 之类的装饰"
fi

if [[ "$FROM_LAUNCHER" == *"$BASE/bin"* && "$FROM_LAUNCHER" == *"$BASE/sbin"* && "$FROM_LAUNCHER" != *"$BASE/lib"* ]]; then
    pass "PATH 只含 bin / sbin，不含 lib"
else
    fail "PATH 目录不对：$FROM_LAUNCHER"
fi

echo
echo "========== 3. eval 之后 wave 能用，且可重复 eval =========="

# 用一个干净的 sh，把 lib 从 PATH 里拿掉，只靠 eval 加回来
PROBE=$(PATH=/usr/bin:/bin "$BASE/lib/wave" shellenv)
RESOLVED=$(PATH=/usr/bin:/bin sh -c "eval \"\$1\"; command -v wave || true" _ "$PROBE")
if [[ "$RESOLVED" == "$BASE/bin/wave" ]]; then
    pass "eval 之后 command -v wave 指向 bin/wave"
else
    fail "eval 之后找不到 wave（得到：${RESOLVED:-空}）"
fi

ONCE=$(PATH=/usr/bin:/bin sh -c "eval \"\$1\"; printf '%s' \"\$PATH\"" _ "$PROBE")
TWICE=$(PATH=/usr/bin:/bin sh -c "eval \"\$1\"; eval \"\$1\"; printf '%s' \"\$PATH\"" _ "$PROBE")
if [[ "$ONCE" == "$TWICE" ]]; then
    pass "eval 两次路径不叠加"
else
    fail "重复 eval 会叠加 PATH"
    echo "    一次: $ONCE"
    echo "    两次: $TWICE"
fi

# 两个目录都在时不动：这保证「.zprofile 与 .zshrc 都写了这一行」不会出乱子
ALREADY=$(sh -c "PATH=\"\$1:\$2:\$PATH\"; eval \"\$3\"; printf '%s' \"\$PATH\"" _ "$BASE/bin" "$BASE/sbin" "$PROBE")
if [[ "$ALREADY" == "$BASE/bin:$BASE/sbin:"* ]]; then
    pass "两个目录都在时保持原样，不重复插入"
else
    fail "两个目录都在时仍然改写了 PATH：$ALREADY"
fi

# 旧 PATH 里已经有 bin、只缺 sbin：必须只补 sbin，不能因为 bin 存在就整段跳过
PARTIAL=$(sh -c "PATH=\"\$1:/usr/bin:/bin\"; eval \"\$2\"; printf '%s' \"\$PATH\"" _ "$BASE/bin" "$PROBE")
if [[ "$PARTIAL" == "$BASE/sbin:$BASE/bin:/usr/bin:/bin" ]]; then
    pass "只缺 sbin 时补上 sbin"
else
    fail "只缺 sbin 时没有正确补齐：$PARTIAL"
fi

echo
echo "========== 4. 安装器不再替用户改 shell 配置 =========="

# 4.3 起 install.sh 只打印两条命令，不往任何 rc 文件里写。
if grep -qE '>>[[:space:]]*"\$RC_FILE"|>>[[:space:]]*"\$HOME/\.' "$LAUNCHER_SRC"; then
    fail "install.sh 仍在往用户的 rc 文件里追加内容"
else
    pass "install.sh 没有写用户的 rc 文件"
fi

# 结尾那一行由 SHELLENV_DISPLAY 拼出（家目录写成 ~），所以认变量名与 shellenv
# 调用两处，不再依赖某一种引号写法。
if grep -q 'SHELLENV_DISPLAY=' "$LAUNCHER_SRC" && grep -q 'wave shellenv)' "$LAUNCHER_SRC"; then
    pass "安装结束时打印 eval 那一行"
else
    fail "安装结束没有提示 eval 那一行"
fi

if grep -q '"/.bashrc"' "$LAUNCHER_SRC" && ! grep -q '\.bash_profile' "$LAUNCHER_SRC"; then
    fail "bash 用户仍被指向 ~/.bashrc（macOS 的登录 shell 从不读它）"
else
    pass "bash 用户指向 ~/.bash_profile"
fi

echo
echo "========== 5. 路径含引号/美元符时拒绝输出 =========="

# 宁可报错，也不要输出一段会把用户 PATH 改坏的 shell 代码
UNSAFE=$("$PYTHON" - <<PYEOF 2>&1
import sys
sys.path[:0] = "$(component_paths)".split(":")
from pathlib import Path
from shellenv import render
try:
    render(Path('/tmp/we"ird'))
    print("NO-ERROR")
except ValueError:
    print("REJECTED")
PYEOF
)
if [[ "$UNSAFE" == "REJECTED" ]]; then
    pass "含双引号的安装路径被拒绝"
else
    fail "含双引号的安装路径没有被拒绝（${UNSAFE}）"
fi

echo
echo "========== 6. -V / --version 由 shell 直接回答 =========="

FAKE_BIN="$WORK/fakebin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/python3" <<'PYFAKE'
#!/bin/sh
echo "python3 should not run" >&2
exit 99
PYFAKE
chmod 755 "$FAKE_BIN/python3"

for _flag in -V --version; do
    _out="$(PATH="$FAKE_BIN:/usr/bin:/bin" "$BASE/lib/wave" "$_flag" 2>&1)"
    _rc=$?
    if [[ "$_rc" -eq 0 && "$_out" == "🌊 Summerwave 4.3.0" ]]; then
        pass "$_flag 不启动 Python，输出与 print_version 一致"
    else
        fail "$_flag 走了 Python 或输出不对（rc=$_rc: $_out）"
    fi
done

echo
echo "========== 7. 仓库里的 lib/wave（生成物） =========="

# 仓库里那份是 install.sh 模板的渲染结果，给 checkout 直接跑用（不进发版清单）。
# 模板改了没重生成，它就会悄悄落后 —— 这里用生成器的 --check 拦住。
if "$PYTHON" "$REPO_DIR/scripts/build_wave_launcher.py" --check >/dev/null 2>&1; then
    pass "lib/wave 与 install.sh 的模板一致（build_wave_launcher.py --check）"
else
    fail "lib/wave 落后于 install.sh 的模板，请跑 python3 scripts/build_wave_launcher.py"
fi

REPO_LAUNCHER="$REPO_DIR/lib/wave"
if [[ -f "$REPO_LAUNCHER" && -x "$REPO_LAUNCHER" ]]; then
    pass "仓库里的 lib/wave 在且可执行"
else
    fail "仓库里的 lib/wave 缺失或不可执行"
fi

# shellenv 快路径：启动器按自身位置找根目录，仓库这份的根就是仓库本身。
_out="$("$REPO_LAUNCHER" shellenv 2>&1)"; _rc=$?
if [[ "$_rc" -eq 0 && "$_out" == *"$REPO_DIR/bin"* && "$_out" != *"🌊"* ]]; then
    pass "仓库里的 lib/wave 直接回答 shellenv（根目录是仓库）"
else
    fail "仓库里的 lib/wave shellenv 不对（rc=${_rc}）：${_out}"
fi

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All shellenv checks passed${RESET}"
