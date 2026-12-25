#!/bin/bash

# uilang_test.bash
# 界面语言的判定：`wave -h`、`wave manual` 这些文案该用中文还是英文。
# 规则必须与 lib/install.sh 的 mw_detect_lang 一致 —— 安装器问中文、
# 装完 `wave -h` 却是英文，是同一台机器上最刺眼的不一致。
# 全程离线，只跑 config/uilang.py 的纯判定。

unset MACWAVE_LANG LC_ALL LC_MESSAGES LANG
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
UILANG="$REPO_DIR/config/uilang.py"

FAILED=0
PASSED=0
pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }

if [[ ! -f "$UILANG" ]]; then
    echo -e "${RED_BOLD}🌊 Error: uilang.py not found at $UILANG${RESET}"
    exit 1
fi

# probe <期望> <说明> [变量=值 ...]
#
# `defaults read -g AppleLanguages` 在开发机上是真实存在的，会盖住「没有环境变量
# 时该退回英文」这类断言。所以每条用例都显式给一个语言变量：除特别说明外都用
# LANG。真想测「什么都没有」时传 NO_DEFAULTS=1（改用空 PATH 让 defaults 找不到）。
probe() {
    local want="$1" label="$2"
    shift 2
    local got
    got="$(env -u MACWAVE_LANG -u LC_ALL -u LC_MESSAGES -u LANG "$@" \
        python3 "$UILANG" 2>/dev/null)"
    if [[ "$got" == "$want" ]]; then
        pass "$label → $got"
    else
        fail "${label}：期望 ${want}，得到 ${got:-<空>}"
    fi
}

echo "========== 1. locale 判定 =========="
probe zh "zh_CN.UTF-8" LANG=zh_CN.UTF-8
probe zh "zh_TW.UTF-8" LANG=zh_TW.UTF-8
probe zh "zh_CN.utf8（小写后缀）" LANG=zh_CN.utf8
probe zh "zh-Hans（无 charset）" LANG=zh-Hans
probe en "en_US.UTF-8" LANG=en_US.UTF-8
probe en "zh_CN.eucCN（非 UTF-8 中文退回英文）" LANG=zh_CN.eucCN
probe en "zh_TW.Big5（同上）" LANG=zh_TW.Big5
probe en "ja_JP.UTF-8" LANG=ja_JP.UTF-8

echo
echo "========== 2. 优先级 =========="
probe zh "MACWAVE_LANG=zh 盖过 LANG=en" MACWAVE_LANG=zh LANG=en_US.UTF-8
probe en "MACWAVE_LANG=en 盖过 LANG=zh" MACWAVE_LANG=en LANG=zh_CN.UTF-8
probe zh "LC_ALL 优先于 LANG" LC_ALL=zh_CN.UTF-8 LANG=en_US.UTF-8
probe en "LC_ALL=en 优先于 LANG=zh（显式要英文就照办）" LC_ALL=en_US.UTF-8 LANG=zh_CN.UTF-8
probe zh "LC_MESSAGES 优先于 LANG" LC_MESSAGES=zh_CN.UTF-8 LANG=en_US.UTF-8

echo
echo "========== 3. 什么都没设 =========="
# 没有环境变量时回落到 `defaults read -g AppleLanguages`。把 PATH 清空就取不到
# defaults 的输出，于是这条只验证「取不到时给英文」。
# 用绝对路径的系统解释器：`command -v python3` 在这台机器上多半是 pyenv 的
# shim 脚本，而它自己依赖 PATH —— PATH 清空后 shim 根本起不来。
got="$(env -u MACWAVE_LANG -u LC_ALL -u LC_MESSAGES -u LANG PATH=/nonexistent \
    /usr/bin/python3 "$UILANG" 2>/dev/null)"
if [[ "$got" == "en" ]]; then
    pass "取不到系统语言时退回英文"
else
    fail "取不到系统语言时应退回英文，得到 ${got:-<空>}"
fi

echo
echo "========== 4. 与安装器的规则表逐条对照 =========="
# 直接拿 install.sh 里的 mw_lang_of_tag 跑同一批输入，两边必须同答案。
INSTALL_SH="$REPO_DIR/lib/install.sh"
if [[ -f "$INSTALL_SH" ]]; then
    mismatch=0
    for tag in zh_CN.UTF-8 zh_TW.UTF-8 zh_CN.utf8 zh-Hans en_US.UTF-8 \
               zh_CN.eucCN zh_TW.Big5 ja_JP.UTF-8 ""; do
        sh_side="$(/bin/bash -c '
            eval "$(sed -n "/^mw_lang_of_tag()/,/^}/p" "$1")"
            mw_lang_of_tag "$2" 2>/dev/null || echo none
        ' _ "$INSTALL_SH" "$tag")"
        py_side="$(env -u MACWAVE_LANG -u LC_ALL -u LC_MESSAGES -u LANG \
            TAG="$tag" python3 -c '
import os, sys
sys.path.insert(0, sys.argv[1])
from uilang import lang_of_tag
print(lang_of_tag(os.environ["TAG"]) or "none")
' "$REPO_DIR/config")"
        if [[ "$sh_side" != "$py_side" ]]; then
            fail "规则不一致：tag='$tag' shell=$sh_side python=$py_side"
            mismatch=$((mismatch + 1))
        fi
    done
    [[ "$mismatch" -eq 0 ]] && pass "install.sh 与 uilang.py 的判定逐条一致"
else
    echo "🌊 SKIP: install.sh 不在，跳过对照"
fi

echo
echo "========== 5. wave manual 的语言判定 =========="
# 与 `wave -h` / `wave help` 同一套规则：--zh / --en 强制，否则按 locale 探测。
# 只起 manual 模块（不需要安装树或第三方依赖），直接看输出里的节标题。
MANUAL_CHECK=$(python3 - "$REPO_DIR" <<'PYEOF'
import io
import os
import sys
from pathlib import Path

repo = Path(sys.argv[1])
sys.path.insert(0, str(repo / "scripts"))
from components import paths as component_paths
sys.path[:0] = [str(path) for path in component_paths(repo)]

import manual


def output(argv, lang):
    for name in ("MACWAVE_LANG", "LC_ALL", "LC_MESSAGES", "LANG"):
        os.environ.pop(name, None)
    os.environ["LANG"] = lang
    buffer = io.StringIO()
    old = sys.stdout
    sys.stdout = buffer
    try:
        manual.handle_manual("wave " + argv)
    finally:
        sys.stdout = old
    return buffer.getvalue()


problems = []
if "旗标" not in output("manual install", "zh_CN.UTF-8"):
    problems.append("中文 locale 下没默认输出中文")
if "Flags" not in output("manual install", "en_US.UTF-8"):
    problems.append("英文 locale 下没默认输出英文")
if "Flags" not in output("manual install --en", "zh_CN.UTF-8"):
    problems.append("--en 没压过中文 locale")
if "旗标" not in output("manual install --zh", "en_US.UTF-8"):
    problems.append("--zh 没压过英文 locale")
print("；".join(problems))
PYEOF
)
if [ -z "$MANUAL_CHECK" ]; then
    pass "wave manual 按 locale 探测，--zh/--en 可强制"
else
    fail "wave manual 的语言判定不对 —— ${MANUAL_CHECK}"
fi

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="
[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All UI language tests passed${RESET}"
