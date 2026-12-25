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

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}

TEST_DIR="/tmp/sw_shellenv"
RESULTS="$TEST_DIR/results/shellenv.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

WAVE_MARK=$'\360\237\214\212'

# shellcheck source=./components.sh
source "$REPO_DIR/scripts/components.sh"

# 物理路径：configpaths 会 resolve() 测试根，/var -> /private/var 的差异
# 会让两份输出对不上。
set +x
WORK="$(cd "$(mktemp -d)" && pwd -P)"
set -x
trap 'rm -rf "$WORK"' EXIT

TEST_ROOT="$WORK/root"
HOME_DIR="$WORK/home"

# 安装根按平台写死，MACWAVE_TEST 把它映射进测试根：问客户端要，不自己拼。
export MACWAVE_TEST="$TEST_ROOT"
set +x
BASE="$(sandbox_prefix "$TEST_ROOT")"
set -x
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
    log "Error: could not extract a launcher containing shellenv from install.sh"
    exit 1
fi

sed 's|#__MACWAVE_PYTHON__|MACWAVE_PYTHON=""|' "$WORK/launcher.tpl" > "$BASE/lib/wave"
chmod 755 "$BASE/lib/wave"
ln -sfn ../lib/wave "$BASE/bin/wave"

section "Launcher and Python match word for word"

set +x
FROM_LAUNCHER="$("$BASE/lib/wave" shellenv 2>&1)" || true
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
)" || true
set -x

if [[ -z "$FROM_LAUNCHER" ]]; then
    fail "launcher printed nothing"
elif [[ "$FROM_LAUNCHER" == "$FROM_PYTHON" ]]; then
    pass "both outputs match word for word"
else
    fail "launcher and Python outputs differ"
    diff <(printf '%s' "$FROM_LAUNCHER") <(printf '%s' "$FROM_PYTHON") | sed 's/^/    /'
fi

section "Output contains only shell statements"

if [[ "$FROM_LAUNCHER" == *"$WAVE_MARK"* ]]; then
    fail "output has the wave mark mixed in -- it would be executed by eval"
else
    pass "no wave mark or similar decoration"
fi

if [[ "$FROM_LAUNCHER" == *"$BASE/bin"* && "$FROM_LAUNCHER" == *"$BASE/sbin"* && "$FROM_LAUNCHER" != *"$BASE/lib"* ]]; then
    pass "PATH contains only bin / sbin, not lib"
else
    fail "PATH directories are wrong: $FROM_LAUNCHER"
fi

section "After eval wave works, and eval can be repeated"

# 用一个干净的 sh，把 lib 从 PATH 里拿掉，只靠 eval 加回来
set +x
PROBE=$(PATH=/usr/bin:/bin "$BASE/lib/wave" shellenv) || true
RESOLVED=$(PATH=/usr/bin:/bin sh -c "eval \"\$1\"; command -v wave || true" _ "$PROBE") || true
set -x
if [[ "$RESOLVED" == "$BASE/bin/wave" ]]; then
    pass "after eval, command -v wave points at bin/wave"
else
    fail "wave not found after eval (got: ${RESOLVED:-empty})"
fi

set +x
ONCE=$(PATH=/usr/bin:/bin sh -c "eval \"\$1\"; printf '%s' \"\$PATH\"" _ "$PROBE") || true
TWICE=$(PATH=/usr/bin:/bin sh -c "eval \"\$1\"; eval \"\$1\"; printf '%s' \"\$PATH\"" _ "$PROBE") || true
set -x
if [[ "$ONCE" == "$TWICE" ]]; then
    pass "evaluating twice does not stack the path"
else
    fail "repeated eval stacks PATH"
    printf '    once:  %s\n' "$ONCE"
    printf '    twice: %s\n' "$TWICE"
fi

# 两个目录都在时不动：这保证「.zprofile 与 .zshrc 都写了这一行」不会出乱子
set +x
ALREADY=$(sh -c "PATH=\"\$1:\$2:\$PATH\"; eval \"\$3\"; printf '%s' \"\$PATH\"" _ "$BASE/bin" "$BASE/sbin" "$PROBE") || true
set -x
if [[ "$ALREADY" == "$BASE/bin:$BASE/sbin:"* ]]; then
    pass "when both directories exist, keep as is without duplicating"
else
    fail "both directories exist but PATH was still rewritten: $ALREADY"
fi

# 旧 PATH 里已经有 bin、只缺 sbin：必须只补 sbin，不能因为 bin 存在就整段跳过
set +x
PARTIAL=$(sh -c "PATH=\"\$1:/usr/bin:/bin\"; eval \"\$2\"; printf '%s' \"\$PATH\"" _ "$BASE/bin" "$PROBE") || true
set -x
if [[ "$PARTIAL" == "$BASE/sbin:$BASE/bin:/usr/bin:/bin" ]]; then
    pass "when only sbin is missing, add sbin"
else
    fail "sbin was not added correctly when only sbin was missing: $PARTIAL"
fi

section "The installer no longer edits the user's shell config"

# 4.3 起 install.sh 只打印两条命令，不往任何 rc 文件里写。
if grep -qE '>>[[:space:]]*"\$RC_FILE"|>>[[:space:]]*"\$HOME/\.' "$LAUNCHER_SRC"; then
    fail "install.sh still appends to the user's rc file"
else
    pass "install.sh does not write the user's rc file"
fi

# 结尾那一行由 SHELLENV_DISPLAY 拼出（家目录写成 ~），所以认变量名与 shellenv
# 调用两处，不再依赖某一种引号写法。
if grep -q 'SHELLENV_DISPLAY=' "$LAUNCHER_SRC" && grep -q 'wave shellenv)' "$LAUNCHER_SRC"; then
    pass "prints the eval line at the end of install"
else
    fail "install end does not hint the eval line"
fi

if grep -q '"/.bashrc"' "$LAUNCHER_SRC" && ! grep -q '\.bash_profile' "$LAUNCHER_SRC"; then
    fail "bash users are still pointed at ~/.bashrc (macOS login shells never read it)"
else
    pass "bash users are pointed at ~/.bash_profile"
fi

section "Refuse to output when the path contains quotes or dollar signs"

# 宁可报错，也不要输出一段会把用户 PATH 改坏的 shell 代码
set +x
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
) || true
set -x
if [[ "$UNSAFE" == "REJECTED" ]]; then
    pass "an install path with a double quote is rejected"
else
    fail "an install path with a double quote was not rejected (${UNSAFE})"
fi

section "-V / --version answered directly by the shell"

FAKE_BIN="$WORK/fakebin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/python3" <<'PYFAKE'
#!/bin/sh
echo "python3 should not run" >&2
exit 99
PYFAKE
chmod 755 "$FAKE_BIN/python3"

for _flag in -V --version; do
    _rc=0
    set +x
    _out="$(PATH="$FAKE_BIN:/usr/bin:/bin" "$BASE/lib/wave" "$_flag" 2>&1)" || _rc=$?
    set -x
    if [[ "$_rc" -eq 0 && "$_out" == "$WAVE_MARK Summerwave 4.3.0" ]]; then
        pass "$_flag does not start Python and its output matches print_version"
    else
        fail "$_flag went through Python or output is wrong (rc=$_rc: $_out)"
    fi
done

section "The generated lib/wave in the repo"

# 仓库里那份是 install.sh 模板的渲染结果，给 checkout 直接跑用（不进发版清单）。
# 模板改了没重生成，它就会悄悄落后 —— 这里用生成器的 --check 拦住。
if "$PYTHON" "$REPO_DIR/scripts/build_wave_launcher.py" --check >/dev/null 2>&1; then
    pass "lib/wave matches the install.sh template (build_wave_launcher.py --check)"
else
    fail "lib/wave lags behind the install.sh template; run python3 scripts/build_wave_launcher.py"
fi

REPO_LAUNCHER="$REPO_DIR/lib/wave"
if [[ -f "$REPO_LAUNCHER" && -x "$REPO_LAUNCHER" ]]; then
    pass "repo lib/wave exists and is executable"
else
    fail "repo lib/wave is missing or not executable"
fi

# shellenv 快路径：启动器按自身位置找根目录，仓库这份的根就是仓库本身。
_rc=0
set +x
_out="$("$REPO_LAUNCHER" shellenv 2>&1)" || _rc=$?
set -x
if [[ "$_rc" -eq 0 && "$_out" == *"$REPO_DIR/bin"* && "$_out" != *"$WAVE_MARK"* ]]; then
    pass "repo lib/wave answers shellenv directly (root is the repo)"
else
    fail "repo lib/wave shellenv is wrong (rc=${_rc}): ${_out}"
fi

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All shellenv checks passed"
