#!/bin/bash

# prefix_test.bash
# `wave prefix` / `wave --prefix` 的四条不变量：
#
#   1. 默认输出带 wave mark，内容是写死的安装根（MACWAVE_TEST 下映射进测试根）；
#   2. `--raw` 与 Homebrew 风格的 `wave --prefix` 输出**原样**的绝对路径 ——
#      不折 ~、不带 wave mark、不带颜色，因为 `~` 只在词首、未加引号时才展开，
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

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}

TEST_DIR="/tmp/sw_prefix"
RESULTS="$TEST_DIR/results/prefix.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

WAVE_MARK=$'\360\237\214\212'

# has_escape <text>: does text contain an ESC byte?
has_escape() {
    printf '%s' "$1" | python3 -c 'import sys; sys.exit(0 if chr(27) in sys.stdin.read() else 1)'
}

# shellcheck source=./components.sh
source "$REPO_DIR/scripts/components.sh"

# 物理路径：configpaths 会 resolve() 测试根，/var -> /private/var 的差异
# 会让后面的字符串比对全部落空。
set +x
WORK="$(cd "$(mktemp -d)" && pwd -P)"
set -x
trap 'rm -rf "$WORK"' EXIT

# 组件拷进 <root>/opt/macwave，并放一份状态文件 —— 没有它，configerror 会把
# 「在 git 仓库里直接跑」当成装了一半。
ROOT="$WORK/root"
set +x
BASE="$(sandbox_prefix "$ROOT")"
set -x
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

run_wave() {
    MACWAVE_TEST="$ROOT" "$PYTHON" "$REPO_DIR/lib/wave.py" "$@"
}

section "Default shape and --raw"

set +x
DEFAULT_OUT="$(run_wave prefix 2>&1)" || true
RAW_OUT="$(run_wave prefix --raw 2>&1)" || true
set -x

if [[ "$DEFAULT_OUT" == "$WAVE_MARK $BASE" ]]; then
    pass "default output is the hardwired install root"
else
    fail "default output is wrong: $DEFAULT_OUT"
fi

if [[ "$RAW_OUT" == "$BASE" ]]; then
    pass "--raw outputs the literal absolute path"
else
    fail "--raw output is wrong: $RAW_OUT"
fi

if [[ "$RAW_OUT" == *"$WAVE_MARK"* ]] || has_escape "$RAW_OUT"; then
    fail "--raw output still has the wave mark or colour codes"
else
    pass "--raw has no wave mark and no colour"
fi

# --raw 的用途就是喂给 shell：它必须能直接 cd 进去
if [[ -d "$RAW_OUT" ]] && ( cd "$RAW_OUT" ); then
    pass "--raw path can be cd'd into directly"
else
    fail "--raw path cannot be cd'd into: $RAW_OUT"
fi

set +x
FLAG_OUT="$(run_wave --prefix 2>&1)" || true
set -x
if [[ "$FLAG_OUT" == "$BASE" ]]; then
    pass "wave --prefix outputs the literal absolute path"
else
    fail "wave --prefix output is wrong: $FLAG_OUT"
fi

if [[ "$FLAG_OUT" == *"$WAVE_MARK"* ]] || has_escape "$FLAG_OUT"; then
    fail "wave --prefix output still has the wave mark or colour codes"
else
    pass "wave --prefix has no wave mark and no colour"
fi

# `--raw` 在两种写法、任意位置都认，输出与 `wave --prefix` 逐字相同
check_raw_form() {
    local form="$1" out
    # shellcheck disable=SC2086  # 这里就是要按空格拆成多个 argv
    set +x
    out="$(run_wave $form 2>&1)" || true
    set -x
    if [[ "$out" == "$FLAG_OUT" ]]; then
        pass "wave $form output matches wave --prefix"
    else
        fail "wave $form output is wrong: $out"
    fi
}
check_raw_form "--prefix --raw"
check_raw_form "prefix --raw"
check_raw_form "--raw --prefix"
check_raw_form "--raw prefix"

section "The config file no longer affects the result"

mkdir -p "$ROOT/opt/macwave_config"
printf '{"prefix": "/tmp/elsewhere"}\n' > "$ROOT/opt/macwave_config/config.json"
set +x
DECOY_OUT="$(run_wave prefix --raw 2>&1)" || true
set -x
if [[ "$DECOY_OUT" == "$BASE" ]]; then
    pass "prefix in config.json is ignored"
else
    fail "config.json still affected the result: $DECOY_OUT"
fi
rm -rf "$ROOT/opt/macwave_config"

section "Things that must be rejected"

set +x
SET_RC=0
SET_OUT="$(run_wave prefix --set "$WORK/moved" 2>&1)" || SET_RC=$?
set -x
if [[ $SET_RC -eq 1 && "$SET_OUT" == *"--set has been removed"* && "$SET_OUT" == *"$BASE"* ]]; then
    pass "--set errors, names that it was removed, and states the hardwired path"
else
    fail "--set was handled wrong (exit ${SET_RC}): $SET_OUT"
fi

set +x
SET2_RC=0
SET2_OUT="$(run_wave prefix --set="$WORK/moved" 2>&1)" || SET2_RC=$?
set -x
if [[ $SET2_RC -eq 1 && "$SET2_OUT" == *"--set has been removed"* ]]; then
    pass "--set=<path> is rejected as well"
else
    fail "--set=<path> was handled wrong (exit ${SET2_RC}): $SET2_OUT"
fi

set +x
DRY_RC=0
DRY_OUT="$(run_wave prefix --dry-run 2>&1)" || DRY_RC=$?
set -x
if [[ $DRY_RC -eq 1 && "$DRY_OUT" == *"--set"* ]]; then
    pass "--dry-run only makes sense with --set; alone it must error"
else
    fail "--dry-run was handled wrong (exit ${DRY_RC}): $DRY_OUT"
fi

set +x
BAD_RC=0
BAD="$(run_wave prefix --bogus 2>&1)" || BAD_RC=$?
set -x
if [[ $BAD_RC -eq 1 && "$BAD" == *"--help"* ]]; then
    pass "unknown flag errors and points at --help"
else
    fail "unknown flag was handled wrong (exit ${BAD_RC}): $BAD"
fi

set +x
SILENT_RC=0
SILENT="$(run_wave prefix -s 2>&1)" || SILENT_RC=$?
set -x
if [[ $SILENT_RC -eq 1 && "$SILENT" != *"$BASE"* ]]; then
    pass "-s is rejected and does not print the path"
else
    fail "-s was handled wrong (exit ${SILENT_RC}): $SILENT"
fi

section "--test: skips the git checkout check"

# 状态文件缺失、当前目录又在 git 仓库里时，configerror 认定「从 clone 里直接跑」
# 并退出 1。`--test` 把这一条检查当它通过，命令照常执行。
# 用一个自己 git init 的目录当 cwd，免得依赖仓库本身是不是 git 检出。
NO_STATE_ROOT="$WORK/no-state"
set +x
NO_STATE_BASE="$(sandbox_prefix "$NO_STATE_ROOT")"
set -x
mkdir -p "$NO_STATE_BASE/var"
copy_components "$NO_STATE_BASE/"
# 故意不写 var/config.sh —— 那正是 check_environment 要拦的情形。

FAKE_GIT="$WORK/fake-git"
mkdir -p "$FAKE_GIT"
git init -q "$FAKE_GIT"

set +x
rc=0
out=$(cd "$FAKE_GIT" && MACWAVE_TEST="$NO_STATE_ROOT" "$PYTHON" "$REPO_DIR/lib/wave.py" prefix 2>&1) || rc=$?
set -x
if [[ "$rc" -eq 1 && "$out" == *"git clone"* ]]; then
    pass "without --test: the repo check still blocks (exit 1)"
else
    fail "without --test the repo check did not block (exit ${rc}): $out"
fi

set +x
rc=0
out=$(cd "$FAKE_GIT" && MACWAVE_TEST="$NO_STATE_ROOT" "$PYTHON" "$REPO_DIR/lib/wave.py" prefix --test 2>&1) || rc=$?
set -x
if [[ "$rc" -eq 0 && "$out" == "$WAVE_MARK $NO_STATE_BASE" ]]; then
    pass "--test skips the repo check and the command runs normally"
else
    fail "--test did not skip the repo check (exit ${rc}): $out"
fi

# `--test` 不是任何命令的旗标：摘不干净就会变成 unknown flag / illegal option
set +x
rc=0
out=$(cd "$FAKE_GIT" && MACWAVE_TEST="$NO_STATE_ROOT" "$PYTHON" "$REPO_DIR/lib/wave.py" install jq --test --help 2>&1) || rc=$?
set -x
if [[ "$rc" -eq 0 && "$out" == *"wave install"* && "$out" != *"illegal option"* ]]; then
    pass "--test is not treated as an unknown flag (install --test --help works)"
else
    fail "--test was treated as an unknown flag (exit ${rc}): $out"
fi

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ $FAILED -eq 0 ]]; then
    log "All prefix checks passed"
    exit 0
else
    log "prefix checks failed"
    exit 1
fi
