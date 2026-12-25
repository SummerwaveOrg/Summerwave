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

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${PYTHON:-python3}"
source "$REPO_DIR/scripts/components.sh"

TEST_DIR="/tmp/sw_version"
RESULTS="$TEST_DIR/results/version.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

WAVE_MARK=$'\360\237\214\212'

# json_ok <description> <document> <python assertion>
json_ok() {
    if "$PYTHON" -c "
import json, sys
doc = json.loads(sys.argv[1])
$3
" "$2" >/dev/null 2>&1; then
        pass "$1"
    else
        fail "$1 -- assertion failed"
        printf '%s\n' "$2" | head -20 | sed 's/^/      /'
    fi
}

set +x
WORK="$(cd "$(mktemp -d)" && pwd -P)"
set -x
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
set +x
BASE="$(sandbox_prefix "$ROOT")"
set -x
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9@2026-01-01T0000Z'\n" > "$BASE/var/config.sh"

run_wave() {
    env -u MACWAVE_TEST \
        MACWAVE_TEST="$ROOT" \
        "$PYTHON" "$BASE/lib/wave.py" "$@"
}

section "wave version --json"

set +x
doc=$(run_wave version --json 2>&1) || true
set -x
json_ok "version is the one in the install tree" "$doc" \
    'assert doc["version"] == "9.9.9@2026-01-01T0000Z", doc'
json_ok "carries a protocol number" "$doc" 'assert doc["protocol"] == 1, doc'
json_ok "capabilities is a sorted array of strings" "$doc" '
assert isinstance(doc["capabilities"], list)
assert all(isinstance(c, str) for c in doc["capabilities"])
assert doc["capabilities"] == sorted(doc["capabilities"]), doc["capabilities"]
'
json_ok "the entries the GUI needs are all present" "$doc" '
wanted = {"status", "outdated", "outdated-json", "catalog", "catalog-json", "json-progress"}
missing = wanted - set(doc["capabilities"])
assert not missing, missing
'
json_ok "also carries platform and prefix for diagnosis" "$doc" '
assert doc["platform"].startswith(("macos-", "linux-")), doc["platform"]
assert doc["prefix"].endswith("/opt/macwave") or ".linuxwave" in doc["prefix"], doc
'

section "capabilities follow the command table"

# 命令表里加一条命令，它就该自动出现 —— 手写清单一定会走散
set +x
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
) || true
set -x
if [[ "$RESULT" == "ok" ]]; then
    pass "every listed command appears in capabilities"
else
    fail "capabilities is missing a command from the command table"
fi

section "wave -V --json is the same document"

set +x
doc2=$(run_wave -V --json 2>&1) || true
set -x
if [[ "$doc" == "$doc2" ]]; then
    pass "-V --json and version --json output the same"
else
    fail "-V --json and version --json differ"
fi

section "The old shape without --json"

set +x
out=$(run_wave -V 2>&1) || true
set -x
if [[ "$out" == "$WAVE_MARK Summerwave 9.9.9@2026-01-01T0000Z" ]]; then
    pass "-V is still a one-line human version number"
else
    fail "-V output shape changed: $out"
fi

section "--raw output has no emoji"

# 所有接受 --raw 的命令都走同一条规则：不带 wave mark、不带颜色。版本号之前是例外，
# 这里钉住 `-V --raw` / `--version --raw` / `version --raw` 三种写法。
for form in "-V --raw" "--version --raw" "version --raw"; do
    # shellcheck disable=SC2086
    set +x
    out=$(run_wave $form 2>&1) || true
    set -x
    if [[ "$out" == "Summerwave 9.9.9@2026-01-01T0000Z" ]]; then
        pass "$form is the version number without an emoji"
    else
        fail "$form output shape is wrong: $out"
    fi
done

set +x
out=$(run_wave --raw -V 2>&1) || true
set -x
if [[ "$out" == "Summerwave 9.9.9@2026-01-01T0000Z" ]]; then
    pass "--raw placed before -V is also recognized"
else
    fail "--raw -V output shape is wrong: $out"
fi

section "Version number and early flags do not call defaults"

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
    set +x
    rm -f "$WORK/defaults.called"
    DEFAULTS_CALLED="$WORK/defaults.called" PATH="$WORK/bin:$PATH" \
        env -u LANG -u LC_ALL -u LC_MESSAGES -u MACWAVE_LANG \
        MACWAVE_TEST="$ROOT" "$PYTHON" "$BASE/lib/wave.py" "$@" \
        >"$WORK/slow-defaults.out" 2>&1 || true
    set -x
}

run_with_slow_defaults -V
set +x
out=$(cat "$WORK/slow-defaults.out")
set -x
if [[ "$out" == "$WAVE_MARK Summerwave 9.9.9@2026-01-01T0000Z" && ! -e "$WORK/defaults.called" ]]; then
    pass "-V does not call defaults; the version number does not depend on cfprefsd"
else
    fail "-V still calls defaults or output changed: $out"
fi

run_with_slow_defaults -V --json
set +x
out=$(cat "$WORK/slow-defaults.out")
set -x
if [[ "$out" == *'"protocol": 1'* && ! -e "$WORK/defaults.called" ]]; then
    pass "-V --json also does not call defaults"
else
    fail "-V --json called defaults or output is wrong: $(printf '%s' "$out" | head -3)"
fi

run_with_slow_defaults version --json
set +x
out=$(cat "$WORK/slow-defaults.out")
set -x
if [[ "$out" == *'"version": "9.9.9@2026-01-01T0000Z"'* && ! -e "$WORK/defaults.called" ]]; then
    pass "wave version --json also does not call defaults (the GUI's other liveness path)"
else
    fail "wave version --json called defaults or output is wrong: $(printf '%s' "$out" | head -3)"
fi

run_with_slow_defaults version
set +x
out=$(cat "$WORK/slow-defaults.out")
set -x
if [[ "$out" == "$WAVE_MARK Summerwave 9.9.9@2026-01-01T0000Z" && ! -e "$WORK/defaults.called" ]]; then
    pass "wave version also does not call defaults"
else
    fail "wave version called defaults or output is wrong: $out"
fi

run_with_slow_defaults prefix
set +x
out=$(cat "$WORK/slow-defaults.out")
set -x
if [[ "$out" == "$WAVE_MARK $BASE" && ! -e "$WORK/defaults.called" ]]; then
    pass "a normal command (wave prefix) does not probe language for dispatch"
else
    fail "wave prefix called defaults or output is wrong: $out"
fi

section "-V / --prefix do not run git when the state file is missing"

# check_environment 在状态文件缺失时会跑 `git rev-parse`；有的机器上 git 会卡住
# （例如 Xcode 命令行工具未装而弹出安装提示）。早期旗标必须在它之前返回。
ROOT2="$WORK/root2"
set +x
BASE2="$(sandbox_prefix "$ROOT2")"
set -x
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
    set +x
    rm -f "$WORK/git.called"
    GIT_CALLED="$WORK/git.called" PATH="$WORK/gitbin:$PATH" \
        MACWAVE_TEST="$ROOT2" "$PYTHON" "$BASE2/lib/wave.py" "$@" \
        >"$WORK/slow-git.out" 2>&1 || true
    set -x
}

run_with_slow_git -V
set +x
out=$(cat "$WORK/slow-git.out")
set -x
if [[ "$out" == *"Summerwave"* && ! -e "$WORK/git.called" ]]; then
    pass "-V does not run git even when the state file is missing"
else
    fail "-V ran git or output is wrong: $out"
fi

run_with_slow_git --prefix
set +x
out=$(cat "$WORK/slow-git.out")
set -x
if [[ "$out" == "$BASE2" && ! -e "$WORK/git.called" ]]; then
    pass "--prefix does not run git even when the state file is missing"
else
    fail "--prefix ran git or output is wrong: $out"
fi

section "Help"

set +x
out=$(run_wave version --help 2>&1) || true
set -x
if [[ "$out" == *"--json"* ]]; then pass "version --help mentions --json"; else fail "version --help does not mention --json"; fi

set +x
help_out=$(run_wave help 2>&1) || true
dash_h_out=$(run_wave -h 2>&1) || true
set -x
if [[ -n "$help_out" && "$help_out" == "$dash_h_out" ]]; then
    pass "wave help and wave -h output the same"
else
    fail "wave help and wave -h output differently"
fi

set +x
zh_help_out=$(run_wave help --zh 2>&1) || true
zh_dash_h_out=$(run_wave -h --zh 2>&1) || true
set -x
if [[ -n "$zh_help_out" && "$zh_help_out" == "$zh_dash_h_out" ]]; then
    pass "wave help --zh and wave -h --zh output the same"
else
    fail "wave help --zh and wave -h --zh output differently"
fi

# -h 不展开高级网络旗标，只在底部指向 --help-all；完整版才列出它们。
if [[ "$dash_h_out" != *"--http-version"* && "$dash_h_out" == *"--help-all"* ]]; then
    pass "-h omits advanced network flags and points at --help-all"
else
    fail "-h should omit advanced flags like --http-version and point at --help-all"
fi

set +x
help_all_out=$(run_wave --help-all 2>&1) || true
set -x
if [[ "$help_all_out" == *"--http-version"* && "$help_all_out" == *"--tls13-ciphers"* ]]; then
    pass "--help-all lists advanced network flags"
else
    fail "--help-all does not list advanced network flags"
fi

for alias in "help -a" "help -all" "help --all" "help-all"; do
    # shellcheck disable=SC2086
    set +x
    out=$(run_wave $alias 2>&1) || true
    set -x
    if [[ "$out" == "$help_all_out" ]]; then
        pass "wave ${alias} is equivalent to --help-all"
    else
        fail "wave ${alias} and --help-all output differently"
    fi
done

set +x
out=$(run_wave install --help 2>&1) || true
set -x
if [[ "$out" != *"--http-version"* && "$out" == *"install --help-all"* ]]; then
    pass "subcommand --help also omits advanced flags and points at --help-all"
else
    fail "subcommand --help should omit advanced flags and point at --help-all"
fi

set +x
out=$(run_wave install --help-all 2>&1) || true
set -x
if [[ "$out" == *"--http-version"* ]]; then
    pass "subcommand --help-all lists advanced flags"
else
    fail "subcommand --help-all does not list advanced flags"
fi

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All version tests passed"
