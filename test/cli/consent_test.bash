#!/bin/bash

# consent_test.bash
# `-y / --yes` 与「问不到人」的统一契约（cli/consent.py）。
#
# 三处会问人的地方以前各不相同：min_os 拒绝、--skip-ssl 当成同意、-X 直接全删。
# 同一个处境（静默 / --json-progress / 没有 tty）给出三种答案，脚本与图形界面
# 无从预期。现在只有两条规则：
#
#   · 写了 -y / --yes            → 三处都按同意处理
#   · 问不到人又没写 -y / --yes  → 三处都按拒绝处理，且往安全的方向拒绝
#
# 这里直接调那三个函数（不起网络、不装任何东西）：证明的是**判定**，
# 端到端的安装流程由 install_flags_test / upgrade_test 覆盖。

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
pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1（期望 $3，实际 $2）"; fi; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

# 装三个旧版本，`-X` 那条才有得删
for version in 1.0 1.1 1.2; do
    mkdir -p "$BASE/Shore/jq/$version"
    : > "$BASE/Shore/jq/$version/jq"
done

# run_scenario <silent|progress|plain> <yes|no> <python 片段>
#
# 片段一律往 stderr 打结果：progressjson 打开后 fd 1 被指到 /dev/null（那是它的
# 本意），往 stdout 打印会静默消失。
#
# 每种组合都在独立进程里跑：silent 与 progressjson 是模块级开关，同进程里
# 反复设置会把上一轮的结论带进下一轮。
run_scenario() {
    local mode="$1" yes="$2" snippet="$3"
    MACWAVE_TEST="$ROOT" MODE="$mode" YES="$yes" "$PYTHON" - <<PY
import sys
sys.path[:0] = ["$BASE/lib", "$BASE/config", "$BASE/pkg", "$BASE/net",
                "$BASE/cli", "$BASE/surfboard"]
import consent, progressjson, silent

mode = "$mode"
consent.configure("$yes" == "yes")
if mode == "silent":
    silent.set_silent(True)
elif mode == "progress":
    progressjson.enable()

$snippet
PY
}

echo "========== 1. min_os 声明高于本机 =========="

RECORD='min_os: "99.0"'
SNIPPET_MIN_OS="
import pkginstaller
try:
    rc = pkginstaller.confirm_min_os('''$RECORD''', 'jq', '1.8.2')
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:' + str(rc), file=_sys.stderr)
"

check "静默 + 没有 -y → 拒绝" \
    "$(run_scenario silent no "$SNIPPET_MIN_OS" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "False"
check "静默 + -y → 继续装" \
    "$(run_scenario silent yes "$SNIPPET_MIN_OS" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "True"
check "--json-progress + 没有 -y → 拒绝" \
    "$(run_scenario progress no "$SNIPPET_MIN_OS" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "False"
check "--json-progress + -y → 继续装" \
    "$(run_scenario progress yes "$SNIPPET_MIN_OS" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "True"
check "没有 -y 但也没有声明 → 照旧放行" \
    "$(MODE=none run_scenario plain no "
import pkginstaller
import sys as _sys; print('RESULT:' + str(pkginstaller.confirm_min_os('des: "x"', 'jq', '1.8.2')), file=_sys.stderr)
" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "True"

echo "========== 2. --skip-ssl 的询问 =========="

SNIPPET_SKIP_SSL="
import tls
import pkginstaller
tls.configure(True)   # wave.py 在分发前做这一步（--skip-ssl 是公共旗标）
try:
    rc = pkginstaller.confirm_skip_ssl(['--skip-ssl'])
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:%s/%s' % (rc, tls.enabled()), file=_sys.stderr)
"

check "静默 + 没有 -y → 明确失败，且不许跳过校验" \
    "$(run_scenario silent no "$SNIPPET_SKIP_SSL" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "exit-1/False"
check "静默 + -y → 允许跳过校验" \
    "$(run_scenario silent yes "$SNIPPET_SKIP_SSL" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "True/True"
check "--json-progress + 没有 -y → 明确失败" \
    "$(run_scenario progress no "$SNIPPET_SKIP_SSL" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "exit-1/False"

echo "========== 2.5 已安装时的重装询问 =========="

# confirm_reinstall(pkg_name, bin_name, pkg_version, version_explicit)
# sandbox 里 jq 已经装了 1.0 / 1.1 / 1.2 三个版本。
SNIPPET_REINSTALL_INSTALLED="
import pkginstaller
try:
    rc = pkginstaller.confirm_reinstall('jq', 'jq', '1.1', True)
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:' + str(rc), file=_sys.stderr)
"
SNIPPET_REINSTALL_ANY="
import pkginstaller
try:
    rc = pkginstaller.confirm_reinstall('jq', 'jq', '2.0', False)
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:' + str(rc), file=_sys.stderr)
"
SNIPPET_REINSTALL_ABSENT="
import pkginstaller
try:
    rc = pkginstaller.confirm_reinstall('jq', 'jq', '9.9', True)
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:' + str(rc), file=_sys.stderr)
"

check "指明版本且已装 + 静默无 -y → 保持旧行为，照旧重装" \
    "$(run_scenario silent no "$SNIPPET_REINSTALL_INSTALLED" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "True"
check "指明版本且已装 + -y → 重装" \
    "$(run_scenario silent yes "$SNIPPET_REINSTALL_INSTALLED" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "True"
check "未指明版本但包已装 + 静默无 -y → 保持旧行为，照旧重装" \
    "$(run_scenario silent no "$SNIPPET_REINSTALL_ANY" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "True"
check "指明版本但该版本没装 → 直接装，不询问" \
    "$(run_scenario silent no "$SNIPPET_REINSTALL_ABSENT" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "True"

# 显式 `--no`：事先拒绝重装，就不能再照旧重装。
check "指明版本且已装 + --no → 不重装" \
    "$(MACWAVE_TEST="$ROOT" "$PYTHON" - <<PY 2>&1 | sed -n 's/^RESULT://p' | tail -1
import sys
sys.path[:0] = ["$BASE/lib", "$BASE/config", "$BASE/pkg", "$BASE/net",
                "$BASE/cli", "$BASE/surfboard"]
import consent, pkginstaller
consent.configure(False, refuse=True)
try:
    rc = pkginstaller.confirm_reinstall('jq', 'jq', '1.1', True)
except SystemExit as exc:
    rc = 'exit-%s' % exc.code
import sys as _sys; print('RESULT:' + str(rc), file=_sys.stderr)
PY
)" "False"

echo "========== 3. -X 删旧版本 =========="

SNIPPET_REMOVE_OLD="
import upgrader
upgrader.remove_old_versions('jq', '1.2')
from pathlib import Path
import sys as _sys; print('RESULT:' + repr(sorted(p.name for p in Path('$BASE/Shore/jq').iterdir())), file=_sys.stderr)
"

check "静默 + 没有 -y → 旧版本留着" \
    "$(run_scenario silent no "$SNIPPET_REMOVE_OLD" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "['1.0', '1.1', '1.2']"
check "静默 + -y → 全删，只留新版" \
    "$(run_scenario silent yes "$SNIPPET_REMOVE_OLD" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "['1.2']"

# 上一轮删掉的两个版本要补回来，否则后面的断言看到的是空目录
for version in 1.0 1.1; do
    mkdir -p "$BASE/Shore/jq/$version"
    : > "$BASE/Shore/jq/$version/jq"
done

echo "========== 4. --json-progress + -y 删旧版本 =========="

check "--json-progress + -y → 也删" \
    "$(run_scenario progress yes "$SNIPPET_REMOVE_OLD" 2>&1 | sed -n 's/^RESULT://p' | tail -1)" "['1.2']"

echo "========== 5. 旗标只给会提问的命令 =========="

RESULT=$("$PYTHON" - "$BASE" <<'PY'
import sys
from pathlib import Path

base = Path(sys.argv[1])
sys.path[:0] = [str(base / name) for name in
                ("lib", "config", "pkg", "net", "cli", "surfboard")]
import commands
import flags

problems = []
for command in commands.all():
    accepts = "-y" in flags.COMMAND_FLAGS.get(command.name, set())
    if command.name in ("install", "upgrade", "reinstall") and not accepts:
        problems.append(f"{command.name} 会提问却不认 -y")
    if command.name not in ("install", "upgrade", "reinstall") and accepts:
        problems.append(f"{command.name} 没有询问可跳过却认 -y")
print("; ".join(problems) if problems else "ok")
PY
)
[[ "$RESULT" == "ok" ]] && pass "-y 只出现在 install / upgrade / reinstall 上" \
    || fail "$RESULT"

# 帮助里只宣传长写法：`-y` 仍然接受（老脚本、老 CI 里到处都有），但不该再出现。
# 短字母要留给以后加的旗标，所以这一条同时钉住「--yes / --no 在，-y 不在」。
out=$(MACWAVE_TEST="$ROOT" "$PYTHON" "$BASE/lib/wave.py" install jq --help 2>&1)
if [[ "$out" == *"--yes"* && "$out" == *"--no"* && "$out" != *"-y, --yes"* ]]; then
    pass "install --help 宣传长写法 --yes / --no，不再列 -y"
else
    fail "install --help 的 --yes / --no 写法不对"
fi

# 老写法仍然认：`-y` 是兼容入口，不能因为改了文案就悄悄失效。
out=$(printf '' | MACWAVE_TEST="$ROOT" SUMMERWAVE_BOTTLE_DOMAIN="http://127.0.0.1:9/b" \
      "$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/pkg', '$BASE/net', '$BASE/cli', '$BASE/surfboard']
import common
print('YES', common.parse('wave install jq -y').assume_yes)
print('LONG', common.parse('wave install jq --yes').assume_yes)
print('NO', common.parse('wave install jq --no').assume_no)
" 2>&1)
[[ "$out" == *"YES True"* && "$out" == *"LONG True"* && "$out" == *"NO True"* ]] \
    && pass "-y 仍被接受，--yes / --no 都解析得出" \
    || fail "-y/--yes/--no 的解析结果不对：$out"

# 两个方向同时给没有合理解释，必须报错而不是替用户挑一个。
out=$(MACWAVE_TEST="$ROOT" "$PYTHON" -c "
import sys
sys.path[:0] = ['$BASE/lib', '$BASE/config', '$BASE/pkg', '$BASE/net', '$BASE/cli', '$BASE/surfboard']
import common
try:
    common.parse('wave install jq --yes --no')
    print('NO-ERROR')
except SystemExit:
    print('REJECTED')
" 2>&1)
[[ "$out" == *"REJECTED"* ]] && pass "--yes 与 --no 同时给会被拒绝" \
    || fail "--yes 与 --no 同时给没有报错"

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All consent tests passed${RESET}"
