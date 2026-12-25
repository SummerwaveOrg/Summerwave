#!/bin/bash

# prefix_test.bash
# `wave prefix` / `wave --prefix` 的四条不变量：
#
#   1. 默认输出带 🌊，内容是写死的安装根（MACWAVE_TEST 下映射进测试根）；
#   2. `--raw` 与 Homebrew 风格的 `wave --prefix` 输出**原样**的绝对路径 ——
#      不折 ~、不带 🌊、不带颜色，因为 `~` 只在词首、未加引号时才展开，
#      `cd "$(wave --prefix)"` 会把它当字面量；`wave --prefix --raw`、
#      `wave prefix --raw`、`wave --raw --prefix` 与 `wave --raw prefix`
#      都是同一份输出（`--raw` 在两种写法、任意位置都认）；
#   3. `--set` 已经删除：路径写死，搬不动，命令必须明确报错而不是静默忽略；
#   4. 未知旗标指向 --help；`-s/--silent` 不许用在 prefix 上（这条命令存在的
#      意义就是输出，静默它等于把命令废掉）。
#
# 自带隔离：MACWAVE_TEST 临时根，不碰真实的 /opt。

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.bash
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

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
# 会让后面的字符串比对全部落空。
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# 组件拷进 <root>/opt/macwave，并放一份状态文件 —— 没有它，configerror 会把
# 「在 git 仓库里直接跑」当成装了一半。
ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

run_wave() {
    MACWAVE_TEST="$ROOT" "$PYTHON" "$REPO_DIR/lib/wave.py" "$@"
}

echo "========== 1. 默认形态与 --raw =========="

DEFAULT_OUT="$(run_wave prefix 2>&1)"
RAW_OUT="$(run_wave prefix --raw 2>&1)"

if [[ "$DEFAULT_OUT" == "🌊 $BASE" ]]; then
    pass "默认输出是写死的安装根（${DEFAULT_OUT}）"
else
    fail "默认输出不对：$DEFAULT_OUT"
fi

if [[ "$RAW_OUT" == "$BASE" ]]; then
    pass "--raw 输出原样的绝对路径"
else
    fail "--raw 输出不对：$RAW_OUT"
fi

if [[ "$RAW_OUT" == *"🌊"* || "$RAW_OUT" == *$'\033'* ]]; then
    fail "--raw 的输出里还有 🌊 或颜色码"
else
    pass "--raw 不带 🌊、不带颜色"
fi

# --raw 的用途就是喂给 shell：它必须能直接 cd 进去
if [[ -d "$RAW_OUT" ]] && ( cd "$RAW_OUT" ); then
    pass "--raw 的路径可以直接 cd"
else
    fail "--raw 的路径 cd 不进去：$RAW_OUT"
fi

FLAG_OUT="$(run_wave --prefix 2>&1)"
if [[ "$FLAG_OUT" == "$BASE" ]]; then
    pass "wave --prefix 输出原样的绝对路径"
else
    fail "wave --prefix 输出不对：$FLAG_OUT"
fi

if [[ "$FLAG_OUT" == *"🌊"* || "$FLAG_OUT" == *$'\033'* ]]; then
    fail "wave --prefix 的输出里还有 🌊 或颜色码"
else
    pass "wave --prefix 不带 🌊、不带颜色"
fi

# `--raw` 在两种写法、任意位置都认，输出与 `wave --prefix` 逐字相同
check_raw_form() {
    local form="$1" out
    # shellcheck disable=SC2086  # 这里就是要按空格拆成多个 argv
    out="$(run_wave $form 2>&1)"
    if [[ "$out" == "$FLAG_OUT" ]]; then
        pass "wave $form 与 wave --prefix 输出相同"
    else
        fail "wave $form 输出不对：$out"
    fi
}
check_raw_form "--prefix --raw"
check_raw_form "prefix --raw"
check_raw_form "--raw --prefix"
check_raw_form "--raw prefix"

echo
echo "========== 2. 配置文件不再影响结果 =========="

mkdir -p "$ROOT/opt/macwave_config"
printf '{"prefix": "/tmp/elsewhere"}\n' > "$ROOT/opt/macwave_config/config.json"
DECOY_OUT="$(run_wave prefix --raw 2>&1)"
if [[ "$DECOY_OUT" == "$BASE" ]]; then
    pass "config.json 里的 prefix 被忽略"
else
    fail "config.json 仍然影响了结果：$DECOY_OUT"
fi
rm -rf "$ROOT/opt/macwave_config"

echo
echo "========== 3. 该拒绝的几处 =========="

SET_OUT="$(run_wave prefix --set "$WORK/moved" 2>&1)"; SET_RC=$?
if [[ $SET_RC -eq 1 && "$SET_OUT" == *"--set has been removed"* && "$SET_OUT" == *"$BASE"* ]]; then
    pass "--set 报错、点名已删除、并说出写死的路径"
else
    fail "--set 的处理不对（exit ${SET_RC}）：$SET_OUT"
fi

SET2_OUT="$(run_wave prefix --set="$WORK/moved" 2>&1)"; SET2_RC=$?
if [[ $SET2_RC -eq 1 && "$SET2_OUT" == *"--set has been removed"* ]]; then
    pass "--set=<路径> 同样被拒绝"
else
    fail "--set=<路径> 的处理不对（exit ${SET2_RC}）：$SET2_OUT"
fi

DRY_OUT="$(run_wave prefix --dry-run 2>&1)"; DRY_RC=$?
if [[ $DRY_RC -eq 1 && "$DRY_OUT" == *"--set"* ]]; then
    pass "--dry-run 只在 --set 下有意义，单独给要报错"
else
    fail "--dry-run 的处理不对（exit ${DRY_RC}）：$DRY_OUT"
fi

BAD="$(run_wave prefix --bogus 2>&1)"; BAD_RC=$?
if [[ $BAD_RC -eq 1 && "$BAD" == *"--help"* ]]; then
    pass "未知旗标报错并指向 --help"
else
    fail "未知旗标的处理不对（exit ${BAD_RC}）：$BAD"
fi

SILENT="$(run_wave prefix -s 2>&1)"; SILENT_RC=$?
if [[ $SILENT_RC -eq 1 && "$SILENT" != *"$BASE"* ]]; then
    pass "-s 被拒绝，且没有把路径打出来"
else
    fail "-s 的处理不对（exit ${SILENT_RC}）：$SILENT"
fi

echo
echo "========== 4. --test：跳过「git 检出」检查 =========="

# 状态文件缺失、当前目录又在 git 仓库里时，configerror 认定「从 clone 里直接跑」
# 并退出 1。`--test` 把这一条检查当它通过，命令照常执行。
# 用一个自己 git init 的目录当 cwd，免得依赖仓库本身是不是 git 检出。
NO_STATE_ROOT="$WORK/no-state"
NO_STATE_BASE="$(sandbox_prefix "$NO_STATE_ROOT")"
mkdir -p "$NO_STATE_BASE/var"
copy_components "$NO_STATE_BASE/"
# 故意不写 var/config.sh —— 那正是 check_environment 要拦的情形。

FAKE_GIT="$WORK/fake-git"
mkdir -p "$FAKE_GIT"
git init -q "$FAKE_GIT"

out=$(cd "$FAKE_GIT" && MACWAVE_TEST="$NO_STATE_ROOT" "$PYTHON" "$REPO_DIR/lib/wave.py" prefix 2>&1); rc=$?
if [[ "$rc" -eq 1 && "$out" == *"git clone"* ]]; then
    pass "没有 --test：仓库检查照旧拦住（exit 1）"
else
    fail "没有 --test 时仓库检查没拦住（exit ${rc}）：$out"
fi

out=$(cd "$FAKE_GIT" && MACWAVE_TEST="$NO_STATE_ROOT" "$PYTHON" "$REPO_DIR/lib/wave.py" prefix --test 2>&1); rc=$?
if [[ "$rc" -eq 0 && "$out" == "🌊 $NO_STATE_BASE" ]]; then
    pass "--test 跳过仓库检查，命令照常执行"
else
    fail "--test 没有跳过仓库检查（exit ${rc}）：$out"
fi

# `--test` 不是任何命令的旗标：摘不干净就会变成 unknown flag / illegal option
out=$(cd "$FAKE_GIT" && MACWAVE_TEST="$NO_STATE_ROOT" "$PYTHON" "$REPO_DIR/lib/wave.py" install jq --test --help 2>&1); rc=$?
if [[ "$rc" -eq 0 && "$out" == *"wave install"* && "$out" != *"illegal option"* ]]; then
    pass "--test 不会被当成未知旗标（install --test --help 照常）"
else
    fail "--test 被当成了未知旗标（exit ${rc}）：$out"
fi

echo
echo "=========================================="
echo "🌊 Passed: $PASSED"
echo "🌊 Failed: $FAILED"
echo "=========================================="

if [[ $FAILED -eq 0 ]]; then
    echo "🌊 All prefix checks passed"
    exit 0
else
    echo "🌊 prefix checks failed"
    exit 1
fi
