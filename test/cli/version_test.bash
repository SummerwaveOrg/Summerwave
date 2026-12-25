#!/bin/bash

# version_test.bash
# `wave version --json` 的契约回归 —— 图形界面（WaveUI）靠它探活：
#
#   1. 形状：version / protocol / capabilities 三个字段一定在；
#   2. 老 CLI 的判据：没有 protocol 就是老版本，界面该提示升级而不是抛解析错误；
#   3. capabilities 从命令表推出来，不是手写清单 —— 表里有 catalog，这里就有；
#   4. `wave -V --json` 与 `wave version --json` 是同一份输出（GUI 常用 -V 探活）；
#   5. 不带 --json 时仍是一行给人看的版本号，脚本里 `wave -V` 的老用法不能坏。

# 语言：英文断言，钉住 locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${PYTHON:-python3}"
source "$REPO_DIR/scripts/components.sh"

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

# json_ok <描述> <文档> <python 断言>
json_ok() {
    if "$PYTHON" -c "
import json, sys
doc = json.loads(sys.argv[1])
$3
" "$2" >/dev/null 2>&1; then
        pass "$1"
    else
        fail "$1 — 断言不成立"
        printf '%s\n' "$2" | head -20 | sed 's/^/      /'
    fi
}

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9@2026-01-01T0000Z'\n" > "$BASE/var/config.sh"

run_wave() {
    env -u MACWAVE_TEST \
        MACWAVE_TEST="$ROOT" \
        "$PYTHON" "$BASE/lib/wave.py" "$@"
}

echo "========== 1. wave version --json =========="

doc=$(run_wave version --json 2>&1)
json_ok "version 就是安装树里的那个" "$doc" \
    'assert doc["version"] == "9.9.9@2026-01-01T0000Z", doc'
json_ok "带协议号" "$doc" 'assert doc["protocol"] == 1, doc'
json_ok "capabilities 是排好序的字符串数组" "$doc" '
assert isinstance(doc["capabilities"], list)
assert all(isinstance(c, str) for c in doc["capabilities"])
assert doc["capabilities"] == sorted(doc["capabilities"]), doc["capabilities"]
'
json_ok "图形界面要的那几项都在" "$doc" '
wanted = {"status", "outdated", "outdated-json", "catalog", "catalog-json", "json-progress"}
missing = wanted - set(doc["capabilities"])
assert not missing, missing
'
json_ok "顺带给排查用的平台与安装根" "$doc" '
assert doc["platform"].startswith(("macos-", "linux-")), doc["platform"]
assert doc["prefix"].endswith("/opt/macwave") or ".linuxwave" in doc["prefix"], doc
'

echo "========== 2. capabilities 跟着命令表走 =========="

# 命令表里加一条命令，它就该自动出现 —— 手写清单一定会走散
RESULT=$("$PYTHON" - "$BASE" <<'PY'
import json, sys
from pathlib import Path

base = Path(sys.argv[1])
sys.path[:0] = [str(base / name) for name in
                ("lib", "config", "pkg", "net", "cli", "surfboard")]
import commands
import help

listed = sorted(command.name for command in commands.all() if command.listed)
found = help.capabilities()
print("missing" if set(listed) - set(found) else "ok")
PY
)
[[ "$RESULT" == "ok" ]] && pass "每条 listed 命令都出现在 capabilities 里" \
    || fail "capabilities 漏了命令表里的命令"

echo "========== 3. wave -V --json 是同一份 =========="

doc2=$(run_wave -V --json 2>&1)
[[ "$doc" == "$doc2" ]] && pass "-V --json 与 version --json 输出相同" \
    || fail "-V --json 与 version --json 不一致"

echo "========== 4. 不带 --json 时的老形状 =========="

out=$(run_wave -V 2>&1)
[[ "$out" == "🌊 Summerwave 9.9.9@2026-01-01T0000Z" ]] \
    && pass "-V 仍是一行给人看的版本号" \
    || fail "-V 的输出形状变了：$out"

echo "========== 4.5 --raw 的输出里没有表情符号 =========="

# 所有接受 --raw 的命令都走同一条规则：不带 🌊、不带颜色。版本号之前是例外，
# 这里钉住 `-V --raw` / `--version --raw` / `version --raw` 三种写法。
for form in "-V --raw" "--version --raw" "version --raw"; do
    # shellcheck disable=SC2086
    out=$(run_wave $form 2>&1)
    if [[ "$out" == "Summerwave 9.9.9@2026-01-01T0000Z" ]]; then
        pass "$form 是不带表情符号的版本号"
    else
        fail "$form 的输出形状不对：$out"
    fi
done

out=$(run_wave --raw -V 2>&1)
[[ "$out" == "Summerwave 9.9.9@2026-01-01T0000Z" ]] \
    && pass "--raw 放在 -V 前面也认" \
    || fail "--raw -V 的输出形状不对：$out"

echo "========== 5. 版本号与早期旗标不调用 defaults =========="

# cfprefsd 卡住时 `defaults read` 可能长时间不返回。版本号是 GUI 的探活命令，
# 它不该为了语言判断去碰 defaults。用一个会留下标记并 sleep 的假 defaults 钉住。
mkdir -p "$WORK/bin"
cat > "$WORK/bin/defaults" <<'SH'
#!/bin/sh
: > "$DEFAULTS_CALLED"
sleep 5
SH
chmod +x "$WORK/bin/defaults"

run_with_slow_defaults() {
    rm -f "$WORK/defaults.called"
    DEFAULTS_CALLED="$WORK/defaults.called" PATH="$WORK/bin:$PATH" \
        env -u LANG -u LC_ALL -u LC_MESSAGES -u MACWAVE_LANG \
        MACWAVE_TEST="$ROOT" "$PYTHON" "$BASE/lib/wave.py" "$@" \
        >"$WORK/slow-defaults.out" 2>&1
}

run_with_slow_defaults -V
out=$(cat "$WORK/slow-defaults.out")
if [[ "$out" == "🌊 Summerwave 9.9.9@2026-01-01T0000Z" && ! -e "$WORK/defaults.called" ]]; then
    pass "-V 不调用 defaults，版本号不依赖 cfprefsd"
else
    fail "-V 仍在调用 defaults 或输出变了：$out"
fi

run_with_slow_defaults -V --json
out=$(cat "$WORK/slow-defaults.out")
if [[ "$out" == *'"protocol": 1'* && ! -e "$WORK/defaults.called" ]]; then
    pass "-V --json 也不调用 defaults"
else
    fail "-V --json 调用了 defaults 或输出不对：$(printf '%s' "$out" | head -3)"
fi

run_with_slow_defaults version --json
out=$(cat "$WORK/slow-defaults.out")
if [[ "$out" == *'"version": "9.9.9@2026-01-01T0000Z"'* && ! -e "$WORK/defaults.called" ]]; then
    pass "wave version --json 也不调用 defaults（GUI 另一条探活路径）"
else
    fail "wave version --json 调用了 defaults 或输出不对：$(printf '%s' "$out" | head -3)"
fi

run_with_slow_defaults version
out=$(cat "$WORK/slow-defaults.out")
if [[ "$out" == "🌊 Summerwave 9.9.9@2026-01-01T0000Z" && ! -e "$WORK/defaults.called" ]]; then
    pass "wave version 也不调用 defaults"
else
    fail "wave version 调用了 defaults 或输出不对：$out"
fi

run_with_slow_defaults prefix
out=$(cat "$WORK/slow-defaults.out")
if [[ "$out" == "🌊 $BASE" && ! -e "$WORK/defaults.called" ]]; then
    pass "普通命令（wave prefix）不为了分发去探测语言"
else
    fail "wave prefix 调用了 defaults 或输出不对：$out"
fi

echo
echo "========== 5b. -V / --prefix 不跑 git（状态文件缺失时） =========="

# check_environment 在状态文件缺失时会跑 `git rev-parse`；有的机器上 git 会卡住
# （例如 Xcode 命令行工具未装而弹出安装提示）。早期旗标必须在它之前返回。
ROOT2="$WORK/root2"
BASE2="$(sandbox_prefix "$ROOT2")"
mkdir -p "$BASE2/var"
copy_components "$BASE2/"
# 故意不写 config.sh：状态文件缺失，check_environment 会想跑 git

mkdir -p "$WORK/gitbin"
cat > "$WORK/gitbin/git" <<'SH'
#!/bin/sh
: > "$GIT_CALLED"
echo "true"
SH
chmod +x "$WORK/gitbin/git"

run_with_slow_git() {
    rm -f "$WORK/git.called"
    GIT_CALLED="$WORK/git.called" PATH="$WORK/gitbin:$PATH" \
        MACWAVE_TEST="$ROOT2" "$PYTHON" "$BASE2/lib/wave.py" "$@" \
        >"$WORK/slow-git.out" 2>&1
}

run_with_slow_git -V
out=$(cat "$WORK/slow-git.out")
if [[ "$out" == *"Summerwave"* && ! -e "$WORK/git.called" ]]; then
    pass "-V 在状态文件缺失时也不跑 git"
else
    fail "-V 跑了 git 或输出不对：$out"
fi

run_with_slow_git --prefix
out=$(cat "$WORK/slow-git.out")
if [[ "$out" == "$BASE2" && ! -e "$WORK/git.called" ]]; then
    pass "--prefix 在状态文件缺失时也不跑 git"
else
    fail "--prefix 跑了 git 或输出不对：$out"
fi

echo "========== 6. 帮助 =========="

out=$(run_wave version --help 2>&1)
[[ "$out" == *"--json"* ]] && pass "version --help 提到 --json" \
    || fail "version --help 没提 --json"

help_out=$(run_wave help 2>&1)
dash_h_out=$(run_wave -h 2>&1)
if [[ -n "$help_out" && "$help_out" == "$dash_h_out" ]]; then
    pass "wave help 与 wave -h 输出相同"
else
    fail "wave help 与 wave -h 输出不同"
fi

zh_help_out=$(run_wave help --zh 2>&1)
zh_dash_h_out=$(run_wave -h --zh 2>&1)
if [[ -n "$zh_help_out" && "$zh_help_out" == "$zh_dash_h_out" ]]; then
    pass "wave help --zh 与 wave -h --zh 输出相同"
else
    fail "wave help --zh 与 wave -h --zh 输出不同"
fi

# -h 不展开高级网络旗标，只在底部指向 --help-all；完整版才列出它们。
if [[ "$dash_h_out" != *"--http-version"* && "$dash_h_out" == *"--help-all"* ]]; then
    pass "-h 不列高级网络旗标，并指向 --help-all"
else
    fail "-h 应当省略 --http-version 等高级旗标并指向 --help-all"
fi

help_all_out=$(run_wave --help-all 2>&1)
if [[ "$help_all_out" == *"--http-version"* && "$help_all_out" == *"--tls13-ciphers"* ]]; then
    pass "--help-all 列出高级网络旗标"
else
    fail "--help-all 没列出高级网络旗标"
fi

for alias in "help -a" "help -all" "help --all" "help-all"; do
    # shellcheck disable=SC2086
    out=$(run_wave $alias 2>&1)
    if [[ "$out" == "$help_all_out" ]]; then
        pass "wave ${alias} 等同于 --help-all"
    else
        fail "wave ${alias} 与 --help-all 输出不同"
    fi
done

out=$(run_wave install --help 2>&1)
[[ "$out" != *"--http-version"* && "$out" == *"install --help-all"* ]] \
    && pass "子命令 --help 也省略高级旗标并指向 --help-all" \
    || fail "子命令 --help 应当省略高级旗标并指向 --help-all"

out=$(run_wave install --help-all 2>&1)
[[ "$out" == *"--http-version"* ]] \
    && pass "子命令 --help-all 列出高级旗标" \
    || fail "子命令 --help-all 没列出高级旗标"

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All version tests passed${RESET}"
