#!/bin/bash

# suggest_test.bash
# `cli/suggest.py` —— 两类「你是不是想敲……」的建议：
#   命令名（MISTYPED 语义表 + 拼写纠错）与包名（编辑距离 + 相似度）。
#
# 这两段平时都碰不到：命令名写对、包名写对时一次都不会跑。退化成「什么建议都不给」
# 时，表现只是少一行提示，没人会当成 bug 报上来，所以单独钉住。
#
# 为什么单独一个测试：这段代码只在「索引里没有这个名字」时才会跑到，
# 平时 install 正常工作一次都碰不到。它悄悄退化成「什么建议都不给」时，
# 表现只是少了一行提示，没人会当成 bug 报上来。
#
# 全程离线，不碰网络，也不需要装好的 MacWave。

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.bash
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"

TEST_DIR="/tmp/sw_suggest"
RESULTS="$TEST_DIR/results/suggest.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

set +x
COMPONENT_PATHS_STR="$(component_paths)"
COMPONENT_NAMES_STR="$(components)"
set -x

section "closest_name"

rc=0
MACWAVE_COMPONENT_PATHS="$COMPONENT_PATHS_STR" \
MACWAVE_COMPONENT_NAMES="$COMPONENT_NAMES_STR" \
    python3 - "$REPO_DIR" <<'PY' || rc=$?
import os
import sys
from pathlib import Path

repo = Path(sys.argv[1])
sys.path[:0] = os.environ["MACWAVE_COMPONENT_PATHS"].split(os.pathsep)

# suggest.py 只有纯函数，没有副作用，可以直接按文件导入。
import importlib.util

spec = importlib.util.spec_from_file_location("suggest", repo / "cli" / "suggest.py")
module = importlib.util.module_from_spec(spec)
sys.modules["suggest"] = module
spec.loader.exec_module(module)

# 与索引里真实存在的名字一致（去掉 test_* 那批负向夹具）
NAMES = ["atuin", "bat", "batt", "btop", "choma", "delta", "dust", "eza", "fd", "ffmpeg",
         "fileicon", "fx", "fzf", "htop", "hyperfine", "ipsw", "jq", "ldid", "lsd", "ncdu",
         "ollama", "palera1n", "pandoc", "rg", "sk", "starship", "taskwarrior-tui", "tmux",
         "tree", "trollrestore", "wget", "yq", "zoxide"]

problems = []


def expect(probe, want):
    got = module.closest_name(probe, NAMES)
    if got != want:
        problems.append(f"closest_name({probe!r}) -> {got!r}, expected {want!r}")


# 短名字只错一个字母：ratio 恰好 0.50，旧的 cutoff=0.6 一个建议都不给
expect("xk", "sk")
# 改名前的旧名，用户手上可能还记着
expect("skim", "sk")
# 长名字错一两个字母
expect("btp", "btop")
expect("rgs", "rg")
expect("jqq", "jq")
expect("fzz", "fzf")
expect("lsf", "lsd")
expect("treee", "tree")
# 距离 2、ratio 0.75：只有 ratio 判据能覆盖，别被这次改动弄丢
expect("htpz", "htop")

# 完全不像的必须给 None —— 乱指一条同样装不上的命令比不给建议更糟
for probe in ("curl", "python", "zz", "ab", "xyz", ""):
    if module.closest_name(probe, NAMES) is not None:
        problems.append(f"closest_name({probe!r}) gave a suggestion, should be none")

# 名字清单为空时不能崩
if module.closest_name("jq", []) is not None:
    problems.append("an empty name list should return None")

# 编辑距离本身
import itertools


def lev(a, b):
    return module.edit_distance(a, b)


if lev("", "") != 0 or lev("", "abc") != 3 or lev("abc", "") != 3:
    problems.append("edit distance for empty strings is wrong")
if lev("xk", "sk") != 1:
    problems.append("edit distance xk -> sk should be 1")
if lev("curl", "ncdu") != 4:
    problems.append("edit distance curl -> ncdu should be 4")
if lev("same", "same") != 0:
    problems.append("edit distance of identical strings should be 0")

if problems:
    for problem in problems:
        print(f"FAIL {problem}")
else:
    print(f"OK {len(NAMES)} names, suggestions and refusals both correct")
sys.exit(1 if problems else 0)
PY
if [[ "$rc" -eq 0 ]]; then
    pass "package name suggestions: one wrong letter is found, unrelated names are not guessed"
else
    fail "package name suggestion behaviour is wrong, see each item above"
fi

section "budget parameter completeness"

# 改超时的时候踩过：批量把 `timeout=30` 换成 `_to(budget or _fallback())`，
# 但某个函数签名里根本没有 budget —— NameError 被同层的
# `except Exception: return None, None` 吞掉，表现成「索引里没有这条记录」，
# 看着像数据问题，实际上是代码错。用静态检查挡住这一类。
rc=0
MACWAVE_COMPONENT_PATHS="$COMPONENT_PATHS_STR" \
MACWAVE_COMPONENT_NAMES="$COMPONENT_NAMES_STR" \
    python3 - "$REPO_DIR" <<'PY' || rc=$?
import ast, os, sys
from pathlib import Path

repo = Path(sys.argv[1])
problems = []

files = []
for folder in os.environ["MACWAVE_COMPONENT_NAMES"].split():
    files.extend(sorted((repo / folder).glob("*.py")))

for path in files:
    try:
        tree = ast.parse(path.read_text(), filename=str(path))
    except SyntaxError:
        continue
    for node in ast.walk(tree):
        if not isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            continue

        # 只看这个函数**自己**的作用域：嵌套函数各自算各自的，
        # 否则内层用到的名字会被算到外层头上。
        loads, stores = set(), set()
        stack = list(node.body)
        while stack:
            child = stack.pop()
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda)):
                continue                      # 不进入嵌套作用域
            if isinstance(child, ast.Name) and child.id == "budget":
                (stores if isinstance(child.ctx, ast.Store) else loads).add(child.id)
            stack.extend(ast.iter_child_nodes(child))

        # 自己赋过值 = 局部变量，不需要参数；只读才要求它从外面来
        if not loads or stores:
            continue
        params = {a.arg for a in node.args.args} | {a.arg for a in node.args.kwonlyargs}
        if "budget" not in params and node.args.kwarg is None:
            problems.append(f"{path.name}:{node.lineno} {node.name}() reads budget but has no such parameter in its signature")

if problems:
    for problem in problems:
        print(f"FAIL {problem}")
else:
    print("OK every function using budget has this parameter")
sys.exit(1 if problems else 0)
PY
if [[ $rc -eq 0 ]]; then
    pass "budget parameters complete (cannot degrade into a NameError swallowed by except)"
else
    fail "some function uses budget without declaring the parameter, see above"
fi

section "Three timeout levels"

rc=0
MACWAVE_COMPONENT_PATHS="$COMPONENT_PATHS_STR" \
MACWAVE_COMPONENT_NAMES="$COMPONENT_NAMES_STR" \
    python3 - "$REPO_DIR" <<'PY' || rc=$?
import os
import sys
from pathlib import Path

repo = Path(sys.argv[1])
sys.path[:0] = os.environ["MACWAVE_COMPONENT_PATHS"].split(os.pathsep)
import common
import timeouts as T

problems = []

# 时长解析：与 --max-time 共用同一套规则
for text, want in [("40", 40.0), ("40s", 40.0), ("1min", 60.0),
                   ("1min20s", 80.0), ("250ms", 0.25), ("2h", 7200.0)]:
    got = T._parse_duration(text)
    if got != want:
        problems.append(f"_parse_duration({text!r}) = {got}, expected {want}")
for bad in ("abc", "", "0", "-5", "1x"):
    if T._parse_duration(bad) is not None:
        problems.append(f"_parse_duration({bad!r}) should reject")

# 三个旗标各自独立生效
cases = {
    "wave x":                                          (10, 30, 30),
    "wave x --connect-timeout=5":                      (5, 30, 30),
    "wave x --content-time=1min":                      (10, 60, 60),
    "wave x --max-time=10s":                           (10, 30, 10),
    "wave x --connect-timeout=3 --content-time=50":    (3, 50, 50),
}
# 走的是命令行真正的入口：common.parse() 抠值 + timeouts 换算
for cmd, (connect, content, total) in cases.items():
    b = common.parse(cmd).timeouts
    if (b.connect, b.content, b.total) != (connect, content, total):
        problems.append(f"{cmd!r} -> {(b.connect, b.content, b.total)}, "
                        f"expected {(connect, content, total)}")

# 没给 --max-time 时总时长不能被默认值压小于显式给的 content
b = common.parse("wave x --content-time=1min").timeouts
if b.total < b.content:
    problems.append(f"--content-time=1min was clamped down by total timeout {b.total}")

# requests 拿到的元组；read 会被「剩余总时长」压住，所以只要落在合理区间
b = common.parse("wave x --connect-timeout=3 --content-time=50").timeouts.start()
connect, read = b.request_timeout
if connect != 3.0 or not (49.0 < read <= 50.0):
    problems.append(f"request_timeout = {(connect, read)}; connect should be 3.0, read ~50")
b = common.parse("wave x --max-time=10s --content-time=50").timeouts.start()
if b.request_timeout[1] > 10:
    problems.append("with a total timeout of 10s, read still got 50s, making the total timeout useless")

if problems:
    for problem in problems:
        print(f"FAIL {problem}")
else:
    print("OK the three timeout levels parse and clamp each other correctly")
sys.exit(1 if problems else 0)
PY
if [[ $rc -eq 0 ]]; then
    pass "three timeout levels: parsing, independence, total-timeout clamp"
else
    fail "three timeout level behaviour is wrong, see each item above"
fi

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All suggestion tests passed"
