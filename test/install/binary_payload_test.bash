#!/bin/bash

# binary_payload_test.bash
# 单文件产物里「哪个文件才是可执行文件」怎么挑。
#
# 必现场景（2026-12-03 用户实际撞上）：
#   `wave install trollrestore` 打出
#       Warning: No file named 'trollrestore' found, using the first one.
#   装完跑 `trollrestore` 报 `line 1: @loader_path: command not found` ——
#   装上去的是重打包留下的 _RELOCATED 标记（13 字节），不是那个 51 MB 的二进制。
#   同一个产物还演示了第二种坑：上游叫 TrollRestore，索引写的是 trollrestore。
#
# 直接测 surfboard/depsmanager.sh 里的真函数：把函数体抽出来 source 进临时脚本，
# 不跑整个安装器（那需要索引、产物与网络）。抽不到函数体就判红 —— 否则文件一改
# 名，这个测试会「通过」得毫无意义。
#
# 全程离线。

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.bash
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
YELLOW='\033[33m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
DEPSMANAGER="$REPO_DIR/surfboard/depsmanager.sh"

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/binary_payload_test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

echo "========== 0. 抽出 mw_looks_like_program 与 mw_extract_binary =========="
{
    echo '#!/bin/bash'
    sed -n '/^mw_looks_like_program()/,/^}/p' "$DEPSMANAGER"
    sed -n '/^mw_extract_binary()/,/^}/p' "$DEPSMANAGER"
} > "$WORK/funcs.sh"

for name in mw_looks_like_program mw_extract_binary; do
    if grep -q "^$name()" "$WORK/funcs.sh"; then
        pass "抽到了 $name"
    else
        fail "没抽到 $name —— depsmanager.sh 的函数形状变了，这个测试需要跟着改"
    fi
done

# 抽出来的函数体里用着 depsmanager.sh 顶部的颜色变量，导出给它们用
export RED_BOLD GREEN YELLOW RESET

# 解压脚本的位置参数与 pkg/unarchive.sh 一致：$1 原文件，$2 解到哪儿
cat > "$WORK/unzip.sh" <<'UNZIP'
#!/bin/bash
tar -xf "$1" -C "$2"
UNZIP

# 在子 shell 里跑：函数内部是 `exit 1`，直接调会把测试本身带走。
# 输出分两路：stdout 是选中的路径（生产的调用方式就是 $(...)），
# stderr 是提示。两个都留着给断言用。
extract() {
    local archive="$1" bin_name="$2"
    local dir="$WORK/x.$RANDOM$RANDOM"
    OUT=$( ( source "$WORK/funcs.sh"; mw_extract_binary "$archive" "$dir" "$WORK/unzip.sh" "$bin_name" ) 2>"$WORK/err" )
    RC=$?
    ERR=$(cat "$WORK/err")
}

# 造一个 tar.bz2：依次放进给定的「成员名:类型」，类型 program 写 Mach-O 魔数，
# 其余写成普通文本。tar 的成员顺序就是打包顺序 —— 正是「用第一个」那条老路
# 会踩到的顺序。
make_archive() {
    local archive="$1"; shift
    local stage="$WORK/stage.$RANDOM$RANDOM"
    mkdir -p "$stage"
    local spec name kind
    for spec in "$@"; do
        name="${spec%%:*}"
        kind="${spec##*:}"
        if [[ "$kind" == "program" ]]; then
            printf '\xcf\xfa\xed\xfe\x07\x00\x00\x01' > "$stage/$name"
        elif [[ "$kind" == "script" ]]; then
            printf '#!/bin/sh\necho hi\n' > "$stage/$name"
        else
            printf '@loader_path\n' > "$stage/$name"
        fi
    done
    tar -cjf "$archive" -C "$stage" .
}

echo
echo "========== 1. 有同名文件：直接用它，一句话都不多说 =========="
make_archive "$WORK/a1.tbz2" "tool:program" "README:junk"
extract "$WORK/a1.tbz2" tool
if [[ "$RC" -eq 0 && "$(basename "$OUT")" == "tool" ]]; then
    pass "选中了同名文件"
else
    fail "没选中同名文件（rc=$RC, out=${OUT}）"
fi
if [[ -z "$ERR" ]]; then
    pass "没有多余提示"
else
    fail "不该有提示：${ERR}"
fi

echo
echo "========== 2. trollrestore 现场：只差大小写 + 一个 _RELOCATED =========="
# 这条是本次的真回归。老代码里 _RELOCATED 也算「一个文件」，于是路径落到
# 「没有同名文件，用第一个」—— 而第一个就是那行 13 字节的 @loader_path。
make_archive "$WORK/a2.tbz2" "TrollRestore:program" "_RELOCATED:junk"
extract "$WORK/a2.tbz2" trollrestore
if [[ "$RC" -eq 0 && "$(basename "$OUT")" == "TrollRestore" ]]; then
    pass "选中了 TrollRestore（只差大小写也认）"
else
    fail "没选中 TrollRestore（rc=$RC, out=${OUT}）"
fi
if [[ -z "$ERR" ]]; then
    pass "标记文件被排除在候选之外，没有误报「有多个文件」"
else
    fail "不该有提示：${ERR}"
fi
if grep -q '@loader_path' "$OUT" 2>/dev/null; then
    fail "装的还是那个标记文件"
else
    pass "装的是程序本体，不是标记文件"
fi

echo
echo "========== 3. 只有一个候选、名字完全对不上：用它，但要提示 =========="
make_archive "$WORK/a3.tbz2" "jq-macos-arm64:program" "_RELOCATED:junk"
extract "$WORK/a3.tbz2" jq
if [[ "$RC" -eq 0 && "$(basename "$OUT")" == "jq-macos-arm64" ]]; then
    pass "唯一候选被采用"
else
    fail "唯一候选没被采用（rc=$RC, out=${OUT}）"
fi
if printf '%s' "$ERR" | grep -q "using jq-macos-arm64"; then
    pass "提示里说清了用的是哪个文件"
else
    fail "提示没写用了哪个文件：${ERR}"
fi

echo
echo "========== 4. 多个候选里恰好一个像程序：挑那个程序 =========="
make_archive "$WORK/a4.tbz2" "LICENSE:junk" "bin-x86_64:program" "README.md:junk"
extract "$WORK/a4.tbz2" binx
if [[ "$RC" -eq 0 && "$(basename "$OUT")" == "bin-x86_64" ]]; then
    pass "跳过了 LICENSE / README，挑中了程序"
else
    fail "没挑中程序（rc=$RC, out=${OUT}）"
fi

echo
echo "========== 5. 脚本也算程序（shebang） =========="
make_archive "$WORK/a5.tbz2" "NOTES:junk" "wrapper:script"
extract "$WORK/a5.tbz2" wrapper-bin
if [[ "$RC" -eq 0 && "$(basename "$OUT")" == "wrapper" ]]; then
    pass "认得出带 shebang 的脚本"
else
    fail "没认出带 shebang 的脚本（rc=$RC, out=${OUT}）"
fi

echo
echo "========== 6. 两个都像程序、名字全对不上：宁可报错也不许瞎挑 =========="
make_archive "$WORK/a6.tbz2" "one:program" "two:program"
extract "$WORK/a6.tbz2" wanted
if [[ "$RC" -ne 0 ]]; then
    pass "安装失败（exit ${RC}）"
else
    fail "居然装上了：$OUT"
fi
if printf '%s' "$ERR" | grep -q "Cannot tell which file is 'wanted'"; then
    pass "说的是「分不清哪个是 wanted」"
else
    fail "错误信息没说清原因：${ERR}"
fi
if printf '%s' "$ERR" | grep -q "one" && printf '%s' "$ERR" | grep -q "two"; then
    pass "把候选都列了出来"
else
    fail "没列出候选：${ERR}"
fi

echo
echo "========== 7. 只剩标记文件：报错，不许装标记 =========="
make_archive "$WORK/a7.tbz2" "_RELOCATED:junk" ".DS_Store:junk"
extract "$WORK/a7.tbz2" something
if [[ "$RC" -ne 0 ]]; then
    pass "安装失败（exit ${RC}）"
else
    fail "把标记文件装成了程序：$OUT"
fi

echo
echo "================================"
echo -e "通过 ${GREEN}${PASSED}${RESET}，失败 ${RED_BOLD}${FAILED}${RESET}"
if [[ "$FAILED" -gt 0 ]]; then
    exit 1
fi
echo "全部通过 🌊"
