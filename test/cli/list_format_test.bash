#!/bin/bash

# list_format_test.bash
# `wave list` 的两竖列排版与 `--raw`。
#
# 钉住四件事：
#   1. 列优先（先上下、再左右），行数 = ceil(n/2) —— 与 `brew list` / `ls` 一致；
#   2. 每行只有一个 wave mark，且第二列的起始位置在各行一致；
#   3. 行尾不留空格（整行复制不该带尾巴）；
#   4. `--raw` 一行一个、不带 wave mark、不分列、空列表零输出。
#
# 全程离线：只往 MACWAVE_TEST 的 bin/ 里放空目录，不下载、不碰真实安装。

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

TEST_DIR="/tmp/sw_list_format"
RESULTS="$TEST_DIR/results/list_format.log"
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

set +x
WORK=$(mktemp -d)
set -x
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
set +x
BASE="$(sandbox_prefix "$ROOT")"
set -x
mkdir -p "$BASE/var"
copy_components "$BASE/" >/dev/null
# 状态文件必须先在：缺了它 configpaths 会判定「未安装」，而源码目录是 git 检出，
# 于是走到「MacWave is a git clone!」那条错误上，跟排版毫无关系
printf "MACWAVE_VERSION='0.1.0'\n" > "$BASE/var/config.sh"

export MACWAVE_TEST="$ROOT"

list_wave() { "$PYTHON" "$REPO_DIR/lib/wave.py" list "$@" 2>&1; }

# 装 16 个（偶数），名字长短不一，用来看对齐
PKGS=(
    jq@1.8.2 yq@4.45.1 fzf@0.65.0 git@2.56.1 aria2c@1.37.0 ripgrep@14.1.1
    ffmpeg@7.1.1 pandoc@3.13 neovim@0.11.4 tmux@3.5a wget@1.25.0 curl@8.17.0
    bash@5.2.37 openssl@3.6.0 python@3.13.9 cmatrix@2.0
)

# 0.1.0 的布局：<根>/Shore/<名>/<版本>/，包与依赖同构
install_fixture() {
    rm -rf "${BASE:?}/Shore"
    mkdir -p "$BASE/Shore"
    local spec
    for spec in "$@"; do
        mkdir -p "$BASE/Shore/${spec%@*}/${spec##*@}"
    done
}

section "16 packages -> 8 rows, one wave mark per row"
install_fixture "${PKGS[@]}"
set +x
OUT=$(list_wave) || true
set -x
LINES=$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')
if [ "$LINES" -eq 8 ]; then
    pass "16 packages laid out in 8 rows"
else
    fail "16 packages should be 8 rows, actually $LINES"
fi

# 数 wave mark 用 python 而不是 awk：Debian 的 mawk 在 C locale 下按字节处理多字节
# 字符，统计口径与 macOS 的 awk 不一定一致，而这条断言不该取决于跑在哪。
set +x
BAD=$(LIST_OUT="$OUT" "$PYTHON" - <<'PYCOUNT'
import os
bad = []
for number, line in enumerate(os.environ["LIST_OUT"].splitlines(), 1):
    if line.count("\U0001f30a") != 1:
        bad.append(f"{number}: {line.count(chr(0x1F30A))} marks")
print("; ".join(bad))
PYCOUNT
) || true
set -x
if [ -z "$BAD" ]; then
    pass "every row has exactly one wave mark"
else
    fail "some row does not have exactly one wave mark: $BAD"
fi

# 列优先 + 对齐 + 行尾无空格，一次交给 python 判
set +x
PROBLEMS=$(LIST_OUT="$OUT" "$PYTHON" - "${PKGS[@]}" <<'PYCHECK'
import os, re, sys
lines = [line for line in os.environ["LIST_OUT"].splitlines() if line]
expected = sorted(sys.argv[1:])
problems = []

if any(line != line.rstrip() for line in lines):
    problems.append("a line has trailing spaces")

# 第二列从第一段连续空格之后开始
cells, starts = [], []
for line in lines:
    body = line[len("\U0001f30a "):]
    match = re.search(r" {2,}", body)
    if match:
        cells.extend([body[:match.start()], body[match.end():]])
        starts.append(match.end())
    else:
        cells.append(body)

if starts and len(set(starts)) != 1:
    problems.append(f"second column start positions differ: {sorted(set(starts))}")

if sorted(cells) != expected:
    problems.append("names in output do not match the installed ones")

# 列优先：左列正好是排序后的前一半
rows = len(lines)
got_left = [line[len("\U0001f30a "):].split("  ")[0] for line in lines]
if got_left != expected[:rows]:
    problems.append(f"not column-major: left column {got_left}, expected {expected[:rows]}")

print("; ".join(problems))
PYCHECK
) || true
set -x
if [ -z "$PROBLEMS" ]; then
    pass "column-major, aligned, no trailing spaces, complete content"
else
    fail "$PROBLEMS"
fi

section "Odd count (15) -> last row has only the left column"
install_fixture "${PKGS[@]:0:15}"
set +x
OUT=$(list_wave) || true
set -x
LINES=$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')
if [ "$LINES" -eq 8 ]; then
    pass "15 packages also take 8 rows"
else
    fail "15 packages should be 8 rows, actually $LINES"
fi
LAST=$(printf '%s\n' "$OUT" | tail -1)
if printf '%s' "$LAST" | grep -qE "$WAVE_MARK [^ ]+$"; then
    pass "the last row has only one name"
else
    fail "the last row is not single-column: $LAST"
fi

section "Only one or two packages does not add empty columns"
install_fixture "jq@1.8.2"
set +x
OUT=$(list_wave) || true
set -x
if [ "$OUT" = "$WAVE_MARK jq@1.8.2" ]; then
    pass "one package is one row with one name"
else
    fail "single package output is wrong: $OUT"
fi

install_fixture "jq@1.8.2" "yq@4.45.1"
set +x
OUT=$(list_wave) || true
set -x
LINES=$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')
if [ "$LINES" -eq 1 ] && printf '%s' "$OUT" | grep -q 'jq@1.8.2.*yq@4.45.1'; then
    pass "two packages fit on one row"
else
    fail "two package output is wrong: $OUT"
fi

section "No packages installed"
install_fixture
set +x
OUT=$(list_wave) || true
set -x
case "$OUT" in
    *"No packages installed yet."*) pass "empty list gives a fixed hint" ;;
    *) fail "empty list hint changed: $OUT" ;;
esac
case "$OUT" in
    *"$WAVE_MARK"*) pass "the hint carries the wave mark" ;;
    *) fail "the hint has no wave mark" ;;
esac

section "--raw: one per line, no wave mark, no columns"
install_fixture "${PKGS[@]}"
set +x
OUT=$(list_wave --raw) || true
set -x
LINES=$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')
if [ "$LINES" -eq 16 ]; then
    pass "16 packages = 16 rows"
else
    fail "--raw should be 16 rows, actually $LINES"
fi
case "$OUT" in
    *"$WAVE_MARK"*) fail "--raw output still has the wave mark" ;;
    *) pass "--raw has no wave mark" ;;
esac
if printf '%s' "$OUT" | grep -q '  '; then
    fail "--raw still has padding spaces"
else
    pass "--raw has no padding spaces"
fi
SORTED=$(printf '%s\n' "${PKGS[@]}" | sort)
if [ "$OUT" = "$SORTED" ]; then
    pass "--raw is sorted names, one per line"
else
    fail "--raw content or order is wrong"
fi
set +x
WITHOUT_MARK=$(list_wave --raw | sed "s/^$WAVE_MARK //") || true
set -x
if [ "$OUT" = "$WITHOUT_MARK" ]; then
    pass "--raw is the name stream after removing the wave mark"
else
    fail "--raw does not match the names in default output"
fi

section "--raw empty list: not a single byte of output"
install_fixture
RC=0
set +x
OUT=$(list_wave --raw) || RC=$?
set -x
if [ -z "$OUT" ]; then
    pass "empty list --raw has no output"
else
    fail "empty list --raw printed something: $OUT"
fi
if [ "$RC" -eq 0 ]; then
    pass "empty list --raw exit code 0"
else
    fail "empty list --raw exit code is $RC"
fi

section "--raw typo must speak up"
install_fixture "jq@1.8.2"
set +x
OUT=$(list_wave --raww) || true
set -x
case "$OUT" in
    *"unknown flag '--raww'"*) pass "a typo is reported clearly" ;;
    *) fail "typo flag gave no hint: $OUT" ;;
esac
case "$OUT" in
    *"$WAVE_MARK jq@1.8.2"*) pass "on typo it still prints the default format" ;;
    *) fail "on typo even the list disappeared" ;;
esac

section "list still does not accept -s"
RC=0
set +x
OUT=$(list_wave -s) || RC=$?
set -x
if [ "$RC" -ne 0 ]; then
    pass "wave list -s is rejected"
else
    fail "wave list -s unexpectedly succeeded: $OUT"
fi

section "--json: grouped by package, versions ordered"
install_fixture "jq@1.7.1" "jq@1.8.2" "yq@4.45.1"
set +x
OUT=$(list_wave --json) || true
set -x
set +x
PROBLEM=$(OUT_JSON="$OUT" "$PYTHON" - <<'PY'
import json, os
d = json.loads(os.environ["OUT_JSON"])
names = [p["name"] for p in d["packages"]]
versions = {p["name"]: p["installed"] for p in d["packages"]}
problems = []
if names != sorted(names):
    problems.append("package names are not sorted")
if versions.get("jq") != ["1.7.1", "1.8.2"]:
    problems.append("jq versions are not grouped: %r" % (versions.get("jq"),))
if versions.get("yq") != ["4.45.1"]:
    problems.append("yq versions are wrong: %r" % (versions.get("yq"),))
print("; ".join(problems))
PY
) || true
set -x
if [ -z "$PROBLEM" ]; then
    pass "--json parses, groups by package, versions ordered"
else
    fail "$PROBLEM"
fi
case "$OUT" in
    *"$WAVE_MARK"*) fail "--json output still has the wave mark" ;;
    *) pass "--json has no wave mark" ;;
esac

install_fixture
set +x
OUT=$(list_wave --json) || true
set -x
if [ "$OUT" = '{
  "packages": []
}' ] || printf '%s' "$OUT" | "$PYTHON" -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)=={"packages":[]} else 1)'; then
    pass "empty list --json is an empty array"
else
    fail "empty list --json output is wrong: $OUT"
fi

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [ "$FAILED" -eq 0 ]; then
    log "All list format checks passed"
    exit 0
else
    log "list format checks failed"
    exit 1
fi
