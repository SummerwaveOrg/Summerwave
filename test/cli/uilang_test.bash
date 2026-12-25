#!/bin/bash

# uilang_test.bash
# 界面语言的判定：`wave -h`、`wave manual` 这些文案该用中文还是英文。
# 规则必须与 lib/install.sh 的 mw_detect_lang 一致 —— 安装器问中文、
# 装完 `wave -h` 却是英文，是同一台机器上最刺眼的不一致。
# 全程离线，只跑 config/uilang.py 的纯判定。

unset MACWAVE_LANG LC_ALL LC_MESSAGES LANG
export LANG=en_US.UTF-8

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
UILANG="$REPO_DIR/config/uilang.py"

TEST_DIR="/tmp/sw_uilang"
RESULTS="$TEST_DIR/results/uilang.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

FAILED=0
PASSED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

if [[ ! -f "$UILANG" ]]; then
    log "Error: uilang.py not found at $UILANG"
    exit 1
fi

# probe <expected> <description> [var=value ...]
#
# `defaults read -g AppleLanguages` 在开发机上是真实存在的，会盖住「没有环境变量
# 时该退回英文」这类断言。所以每条用例都显式给一个语言变量：除特别说明外都用
# LANG。真想测「什么都没有」时传 NO_DEFAULTS=1（改用空 PATH 让 defaults 找不到）。
probe() {
    local want="$1" label="$2"
    shift 2
    local got
    set +x
    got="$(env -u MACWAVE_LANG -u LC_ALL -u LC_MESSAGES -u LANG "$@" \
        python3 "$UILANG" 2>/dev/null)" || true
    set -x
    if [[ "$got" == "$want" ]]; then
        pass "$label -> $got"
    else
        fail "${label}: expected ${want}, got ${got:-<empty>}"
    fi
}

section "locale detection"
probe zh "zh_CN.UTF-8" LANG=zh_CN.UTF-8
probe zh "zh_TW.UTF-8" LANG=zh_TW.UTF-8
probe zh "zh_CN.utf8 (lowercase suffix)" LANG=zh_CN.utf8
probe zh "zh-Hans (no charset)" LANG=zh-Hans
probe en "en_US.UTF-8" LANG=en_US.UTF-8
probe en "zh_CN.eucCN (non-UTF-8 Chinese falls back to English)" LANG=zh_CN.eucCN
probe en "zh_TW.Big5 (same as above)" LANG=zh_TW.Big5
probe en "ja_JP.UTF-8" LANG=ja_JP.UTF-8

section "Precedence"
probe zh "MACWAVE_LANG=zh overrides LANG=en" MACWAVE_LANG=zh LANG=en_US.UTF-8
probe en "MACWAVE_LANG=en overrides LANG=zh" MACWAVE_LANG=en LANG=zh_CN.UTF-8
probe zh "LC_ALL takes precedence over LANG" LC_ALL=zh_CN.UTF-8 LANG=en_US.UTF-8
probe en "LC_ALL=en takes precedence over LANG=zh (explicit English wins)" LC_ALL=en_US.UTF-8 LANG=zh_CN.UTF-8
probe zh "LC_MESSAGES takes precedence over LANG" LC_MESSAGES=zh_CN.UTF-8 LANG=en_US.UTF-8

section "Nothing is set"
# 没有环境变量时回落到 `defaults read -g AppleLanguages`。把 PATH 清空就取不到
# defaults 的输出，于是这条只验证「取不到时给英文」。
# 用绝对路径的系统解释器：`command -v python3` 在这台机器上多半是 pyenv 的
# shim 脚本，而它自己依赖 PATH —— PATH 清空后 shim 根本起不来。
set +x
got="$(env -u MACWAVE_LANG -u LC_ALL -u LC_MESSAGES -u LANG PATH=/nonexistent \
    /usr/bin/python3 "$UILANG" 2>/dev/null)" || true
set -x
if [[ "$got" == "en" ]]; then
    pass "falls back to English when the system language cannot be read"
else
    fail "should fall back to English when the system language cannot be read, got ${got:-<empty>}"
fi

section "Compare item by item with the installer rule table"
# 直接拿 install.sh 里的 mw_lang_of_tag 跑同一批输入，两边必须同答案。
INSTALL_SH="$REPO_DIR/lib/install.sh"
if [[ -f "$INSTALL_SH" ]]; then
    mismatch=0
    for tag in zh_CN.UTF-8 zh_TW.UTF-8 zh_CN.utf8 zh-Hans en_US.UTF-8 \
               zh_CN.eucCN zh_TW.Big5 ja_JP.UTF-8 ""; do
        set +x
        sh_side="$(/bin/bash -c '
            eval "$(sed -n "/^mw_lang_of_tag()/,/^}/p" "$1")"
            mw_lang_of_tag "$2" 2>/dev/null || echo none
        ' _ "$INSTALL_SH" "$tag")" || true
        py_side="$(env -u MACWAVE_LANG -u LC_ALL -u LC_MESSAGES -u LANG \
            TAG="$tag" python3 -c '
import os, sys
sys.path.insert(0, sys.argv[1])
from uilang import lang_of_tag
print(lang_of_tag(os.environ["TAG"]) or "none")
' "$REPO_DIR/config")" || true
        set -x
        if [[ "$sh_side" != "$py_side" ]]; then
            fail "rule mismatch: tag='$tag' shell=$sh_side python=$py_side"
            mismatch=$((mismatch + 1))
        fi
    done
    if [[ "$mismatch" -eq 0 ]]; then pass "install.sh and uilang.py agree on every case"; fi
else
    log "SKIP: install.sh is absent, skipping comparison"
fi

section "Language detection for wave manual"
# 与 `wave -h` / `wave help` 同一套规则：--zh / --en 强制，否则按 locale 探测。
# 只起 manual 模块（不需要安装树或第三方依赖），直接看输出里的节标题。
set +x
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

# Chinese word for "Flags", used to verify the Chinese locale output
ZH_FLAGS = "\u65d7\u6807"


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
if ZH_FLAGS not in output("manual install", "zh_CN.UTF-8"):
    problems.append("Chinese locale did not output Chinese by default")
if "Flags" not in output("manual install", "en_US.UTF-8"):
    problems.append("English locale did not output English by default")
if "Flags" not in output("manual install --en", "zh_CN.UTF-8"):
    problems.append("--en did not override the Chinese locale")
if ZH_FLAGS not in output("manual install --zh", "en_US.UTF-8"):
    problems.append("--zh did not override the English locale")
print("; ".join(problems))
PYEOF
) || true
set -x
if [ -z "$MANUAL_CHECK" ]; then
    pass "wave manual detects locale and --zh/--en can force it"
else
    fail "wave manual language detection is wrong -- ${MANUAL_CHECK}"
fi

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All UI language tests passed"
