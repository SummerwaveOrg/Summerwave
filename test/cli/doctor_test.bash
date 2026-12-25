#!/bin/bash

# doctor_test.bash
# `wave doctor` 的体检：找得出该找的，不误报不该报的，退出码 = 问题数，且**只读**。
#
# 为什么需要它：doctor 的价值全在「报得准」。报错了会让人去删好好的东西；漏报了
# 等于没做。两条都要钉住：造坏树 → 必须报出那一条并给出修复命令；造好树 → 必须全绿。
# 另外钉住「只读」：跑完 doctor，整棵树的 mtime 与内容一个字节都不能变。
#
# 全程离线：只摆目录和软链接，不下载、不碰真实安装树。

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.bash
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u
set +e

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
# sandbox_prefix（安装根按平台算）来自这里
source "$REPO_DIR/scripts/components.sh"
PYTHON=${PYTHON:-python3}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/doctor_test.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0
pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }

SANDBOX="$WORK/sandbox"
BASE="$(sandbox_prefix "$SANDBOX")"
mkdir -p "$BASE"/{bin,Shore,downloads/tmp,var}
printf "MACWAVE_VERSION='4.99.0'\n" > "$BASE/var/config.sh"
for component in cli config lib net pkg surfboard; do
    ln -sfn "$REPO_DIR/$component" "$BASE/$component"
done

doctor() {  # 输出在 OUT，退出码在 RC
    OUT=$(MACWAVE_TEST="$SANDBOX" "$PYTHON" "$BASE/lib/wave.py" doctor "$@" 2>&1)
    RC=$?
}

# 造一棵树：healthy / broken 两种形态
build_tree() {  # build_tree healthy|broken
    rm -rf "${BASE:?}/bin" "$BASE/Shore"
    mkdir -p "$BASE/Shore/jq/1.8.2" "$BASE/Shore/yq/2.0" "$BASE/Shore/gcc/13" "$BASE/bin"
    # 内置运行时：健康树里它们必须在（doctor 的 runtime 检查盯着）。
    # 真的执行不需要，只要是个可执行文件。
    mkdir -p "$BASE/libexec"
    printf '#!/bin/sh\ntrue\n' > "$BASE/libexec/openssl"
    printf '#!/bin/sh\ntrue\n' > "$BASE/libexec/curl"
    chmod +x "$BASE/libexec/openssl" "$BASE/libexec/curl"
    printf '#!/bin/sh\ntrue\n' > "$BASE/Shore/jq/1.8.2/jq"
    printf '#!/bin/sh\ntrue\n' > "$BASE/Shore/yq/2.0/yq"
    chmod +x "$BASE/Shore/jq/1.8.2/jq" "$BASE/Shore/yq/2.0/yq"
    # 依赖树与包同构，靠收据里的 requested 区分
    : > "$BASE/Shore/gcc/13/.depped_pkg_jq@1.8.2"
    printf '{"schema": 1, "name": "gcc", "version": "13", "requested": false}\n' \
        > "$BASE/Shore/gcc/13/Note"
    printf '{"schema": 1, "name": "jq", "version": "1.8.2", "requested": true}\n' \
        > "$BASE/Shore/jq/1.8.2/Note"
    printf '{"schema": 1, "name": "yq", "version": "2.0", "requested": true}\n' \
        > "$BASE/Shore/yq/2.0/Note"
    ln -s ../Shore/jq/1.8.2/jq "$BASE/bin/jq"
    ln -s ../Shore/yq/2.0/yq "$BASE/bin/yq"

    if [ "${1:-healthy}" = "broken" ]; then
        : > "$BASE/Shore/jq/1.8.2/README"        # 主可执行文件被换掉
        rm -f "$BASE/Shore/jq/1.8.2/jq"
        rm -f "$BASE/bin/yq"                      # yq 装了但没链接
        ln -s ../Shore/gone/9/gone "$BASE/bin/gone"   # 悬空链接
        # 整树包升级后旧版附属命令留下的死链：提示必须指向包名，而不是命令名
        mkdir -p "$BASE/Shore/python3/3.15.3/bin"
        printf '#!/bin/sh\ntrue\n' > "$BASE/Shore/python3/3.15.3/bin/python3"
        chmod +x "$BASE/Shore/python3/3.15.3/bin/python3"
        printf '{"schema": 1, "name": "python3", "version": "3.15.3", "requested": true}\n' \
            > "$BASE/Shore/python3/3.15.3/Note"
        ln -s ../Shore/python3/3.15.3/bin/python3 "$BASE/bin/python3"
        ln -s ../Shore/python3/3.15.2/bin/macho_dump "$BASE/bin/macho_dump"
        mkdir -p "$BASE/Shore/old/1"              # 没人引用的依赖树
        printf '{"schema": 1, "name": "old", "version": "1", "requested": false}\n' \
            > "$BASE/Shore/old/1/Note"
        mkdir -p "$BASE/Shore/broken/1.0.bak"     # 中断留下的备份目录
        printf 'x' > "$BASE/downloads/tmp/a.partial"
        mkdir -p "$BASE/Shore/gitui"              # 装到一半，版本目录没落下
        mkdir -p "$BASE/downloads/tmp/extract_1234"   # 解压暂存没删掉
        printf 'x' > "$BASE/downloads/tmp/leftover.tar.bz2"   # 下完但没装上
    fi
}

echo "========== 1. 健康的树：全绿、退出码 0 =========="

build_tree healthy
doctor
[[ "$RC" -eq 0 ]] && pass "健康树退出码 0" || fail "健康树退出码是 ${RC}：$(printf '%.300s' "$OUT")"
[[ "$OUT" == *"No problems found"* ]] && pass "说了一句全绿" \
    || fail "没有全绿提示：$(printf '%.300s' "$OUT")"
[[ "$OUT" != *"Error"* ]] && pass "健康树里没有假错误" \
    || fail "健康树被报出了问题：$(printf '%.400s' "$OUT")"

echo
echo "========== 2. 坏树：每一条都要报出来 =========="

build_tree broken
doctor
[[ "$RC" -gt 0 ]] && pass "有问题时退出码非 0（当前 ${RC}）" || fail "有问题却返回 0"
[[ "$OUT" == *"jq@1.8.2 has no jq"* ]] && pass "报出「版本目录里没有可执行文件」" \
    || fail "漏了缺可执行文件：$(printf '%.400s' "$OUT")"
[[ "$OUT" == *"wave reinstall jq@1.8.2"* ]] && pass "并给出 wave reinstall" \
    || fail "缺可执行文件没给修复命令"
[[ "$OUT" == *"bin/gone points at something that is gone"* ]] && pass "报出悬空链接" \
    || fail "漏了悬空链接"
[[ "$OUT" == *"wave unlink gone"* ]] && pass "包已卸载的悬空链接建议 wave unlink gone" \
    || fail "悬空链接的修复命令不对"
[[ "$OUT" == *"bin/macho_dump points at something that is gone"* ]] && pass "报出整树包旧版附属命令的死链" \
    || fail "漏了附属命令的死链"
[[ "$OUT" == *"wave link python3"* ]] && pass "附属命令的修复命令指向所属包名" \
    || fail "附属命令的死链没指向所属包名"
[[ "$OUT" != *"wave link macho_dump"* ]] && pass "不会把附属命令当成包名" \
    || fail "把附属命令当成包名给了错的修复命令"
[[ "$OUT" == *"yq is installed but has no unversioned link"* ]] && pass "报出「装了没链接」" \
    || fail "漏了「装了没链接」"
[[ "$OUT" == *"wave link yq"* ]] && pass "并给出 wave link yq" || fail "没给 wave link"
[[ "$OUT" == *"Shore/old/1 is not referenced"* ]] && pass "报出孤儿依赖树" \
    || fail "漏了孤儿依赖树"
[[ "$OUT" == *"leftover backup directory Shore/broken/1.0.bak"* ]] && pass "报出中断留下的 .bak" \
    || fail "漏了 .bak 目录"
[[ "$OUT" == *"unfinished download(s)"* ]] && pass "提醒了没下完的 .partial" \
    || fail "没提 .partial"
[[ "$OUT" == *"empty package directory Shore/gitui"* ]] && pass "报出中断留下的空包目录" \
    || fail "漏了空包目录：$(printf '%.400s' "$OUT")"
[[ "$OUT" == *"rm -rf"*"Shore/gitui"* ]] && pass "并给出可执行的清理命令" \
    || fail "空包目录没给修复命令"
[[ "$OUT" == *"leftover extraction directory"*"extract_1234"* ]] && pass "报出没删的 extract_*" \
    || fail "漏了 extract_* 暂存目录：$(printf '%.400s' "$OUT")"
[[ "$OUT" == *"no installed package uses"*"leftover.tar.bz2"* ]] && pass "报出没人引用的已下载归档" \
    || fail "漏了未安装的归档：$(printf '%.400s' "$OUT")"

echo
echo "========== 3. note 不计入退出码 =========="

# 只有 .partial（note）时，退出码应当是 0
build_tree healthy
printf 'x' > "$BASE/downloads/tmp/b.partial"
# 仍有收据引用的归档不算残渣
printf '{"schema": 1, "name": "jq", "version": "1.8.2", "requested": true, "bottle": {"file": "kept.tar.bz2"}}\n' \
    > "$BASE/Shore/jq/1.8.2/Note"
printf 'x' > "$BASE/downloads/tmp/kept.tar.bz2"
doctor
[[ "$RC" -eq 0 ]] && pass "只有 note 时退出码 0" || fail "note 被算成了问题（rc=${RC}）"
[[ "$OUT" == *"unfinished download(s)"* ]] && pass "但仍然打出来" || fail "note 没打出来"
[[ "$OUT" == *"leftover extraction"* ]] && pass "extract_* 残渣同样按 note 处理" \
    || fail "extract_* 没打出来：$(printf '%.300s' "$OUT")"
[[ "$OUT" == *"no installed package uses"* ]] && pass "未安装的归档同样按 note 处理" \
    || fail "未安装归档没打出来：$(printf '%.300s' "$OUT")"
[[ "$OUT" != *"kept.tar.bz2"* ]] && pass "收据里引用过的归档不误报" \
    || fail "把还有主的归档报成了残渣：$(printf '%.300s' "$OUT")"
[[ "$OUT" == *"note(s)"* ]] && pass "汇总里说明了有几条 note" || fail "汇总没提 note"
rm -f "$BASE/downloads/tmp/b.partial" "$BASE/downloads/tmp/kept.tar.bz2"

echo
echo "========== 4. --raw：一行一条、可 grep、无 🌊 =========="

build_tree broken
doctor --raw
[[ "$RC" -gt 0 ]] && pass "--raw 的退出码同样非 0" || fail "--raw 退出码是 0"
[[ "$OUT" != *"🌊"* ]] && pass "--raw 里没有 🌊" || fail "--raw 里还有 🌊"
[[ "$OUT" == *"problem"$'\t'* ]] && pass "--raw 的第一列是严重程度（制表符分隔）" \
    || fail "--raw 的格式不对：$(printf '%.300s' "$OUT")"

echo
echo "========== 5. 单跑一个检查项 =========="

doctor links
[[ "$RC" -gt 0 ]] && pass "单跑 links 报出了问题" || fail "单跑 links 没报问题"
[[ "$OUT" != *"Shore/old"* ]] && pass "没把别的检查项的结果带进来" \
    || fail "单跑 links 却报了依赖问题：$(printf '%.400s' "$OUT")"

doctor prefix
[[ "$RC" -eq 0 ]] && pass "单跑 prefix 全绿" || fail "prefix 报了问题：$(printf '%.300s' "$OUT")"

echo
echo "========== 6. --list-checks / 未知旗标 =========="

doctor --list-checks
[[ "$RC" -eq 0 ]] && pass "--list-checks 退出码 0" || fail "--list-checks 返回 ${RC}"
for name in prefix tree installed missed links unwaved dependencies arch downloads runtime; do
    [[ "$OUT" == *"$name"* ]] || fail "--list-checks 少了 ${name}"
done
pass "--list-checks 列出了全部十项"

doctor --bogus
[[ "$RC" -ne 0 ]] && pass "未知旗标被拒绝" || fail "未知旗标被放过了"
[[ "$OUT" == *"--list-checks"* ]] && pass "报错里指向正确用法" || fail "报错没给用法"

echo
echo "========== 7. 只读：跑完树一个字节都没变 =========="

build_tree broken
BEFORE=$(cd "$BASE" && find bin Shore downloads var -exec sh -c 'printf "%s %s\n" "$1" "$(stat -f %m "$1" 2>/dev/null || stat -c %Y "$1")"' _ {} \; 2>/dev/null | sort)
doctor > /dev/null
AFTER=$(cd "$BASE" && find bin Shore downloads var -exec sh -c 'printf "%s %s\n" "$1" "$(stat -f %m "$1" 2>/dev/null || stat -c %Y "$1")"' _ {} \; 2>/dev/null | sort)
[[ "$BEFORE" == "$AFTER" ]] && pass "doctor 没有改动安装树（含 mtime）" \
    || fail "doctor 改了东西：$(diff <(echo "$BEFORE") <(echo "$AFTER") | head -5)"

echo
echo "========== 8. 组件目录缺失 =========="

# 只拿 surfboard/ 开刀：它是纯 shell，wave.py 不 import 它，删掉之后 Python 还能跑起来，
# 体检才有机会报「组件目录缺失」。删 net/ 之类会让 wave 自己先 ImportError。
build_tree healthy
rm -rf "$BASE/surfboard"
doctor
[[ "$OUT" == *"component(s) missing"*"surfboard"* ]] && pass "报出组件目录缺失" \
    || fail "漏了组件目录缺失：$(printf '%.300s' "$OUT")"
[[ "$OUT" == *"wave selfupdate"* ]] && pass "并给出修复手段（重跑自更新）" \
    || fail "组件缺失没给修复命令"
ln -sfn "$REPO_DIR/surfboard" "$BASE/surfboard"

echo
echo "========== 9. 搬过来的树：架构与本机不同要报出来 =========="

# 场景：Mac 从 Intel 搬到 Apple Silicon，整棵 /opt/macwave 一起搬了过来。
# 路径与架构无关，所以 wave 还在原地、list 也照常 —— 但包全是另一架构的，
# 跑起来是 Bad CPU type。这条检查就是把「离原因很远的症状」当场点出来。
HOST_ARCH=$(python3 -c 'import platform; m = platform.machine().lower(); print("arm64" if m in ("arm64", "aarch64") else "amd64")')
if [[ "$HOST_ARCH" == "arm64" ]]; then FOREIGN_ARCH="amd64"; else FOREIGN_ARCH="arm64"; fi

build_tree healthy
printf '{"schema": 1, "name": "yq", "version": "2.0", "requested": true, "arch": "%s"}\n' \
    "$FOREIGN_ARCH" > "$BASE/Shore/yq/2.0/Note"
doctor
[[ "$RC" -gt 0 ]] && pass "架构不同时退出码非 0（当前 ${RC}）" || fail "架构不同却返回 0"
[[ "$OUT" == *"different CPU"* ]] && pass "报出「装的是别的 CPU 的产物」" \
    || fail "漏了架构不匹配：$(printf '%.400s' "$OUT")"
[[ "$OUT" == *"yq@2.0"* ]] && pass "点名是哪个包" || fail "没点名具体包"
[[ "$OUT" == *"wave reinstall -a"* ]] && pass "并给出 wave reinstall -a" \
    || fail "没给修复命令"

# 本机架构的收据不该被报（否则每台机器都常红）
build_tree healthy
printf '{"schema": 1, "name": "yq", "version": "2.0", "requested": true, "arch": "%s"}\n' \
    "$HOST_ARCH" > "$BASE/Shore/yq/2.0/Note"
doctor
[[ "$OUT" != *"different CPU"* ]] && pass "本机架构的包不误报" \
    || fail "本机架构的包被误报：$(printf '%.300s' "$OUT")"

echo
echo "========== 10. unwaved：不属于 Summerwave 的东西 =========="

build_tree healthy
printf '#!/bin/sh\ntrue\n' > "$BASE/bin/handmade"      # 用户手放进去的可执行文件
chmod +x "$BASE/bin/handmade"
ln -s /usr/bin/true "$BASE/bin/outside"                # 指向树外的链接
mkdir -p "$BASE/Shore/foreign/1.0"                     # 手工解压的包，没有收据
printf 'x' > "$BASE/Shore/foreign/1.0/foreign"
doctor unwaved
[[ "$RC" -eq 0 ]] && pass "unwaved 只是 note，不计入退出码" \
    || fail "unwaved 被算成了问题（rc=${RC}）"
[[ "$OUT" == *"not created by wave"*"bin/handmade"* ]] && pass "报出手工放进去的可执行文件" \
    || fail "没报 bin/handmade：$(printf '%.300s' "$OUT")"
[[ "$OUT" == *"bin/outside"* ]] && pass "报出指向树外的链接" \
    || fail "没报 bin/outside：$(printf '%.300s' "$OUT")"
[[ "$OUT" == *"without a receipt"*"Shore/foreign"* ]] && pass "报出没有收据的包目录" \
    || fail "没报 Shore/foreign：$(printf '%.300s' "$OUT")"
[[ "$OUT" != *"bin/jq"* && "$OUT" != *"bin/yq"* ]] && pass "wave 自己建的链接不误报" \
    || fail "把 wave 的链接报成了外来物：$(printf '%.300s' "$OUT")"

build_tree healthy
doctor unwaved
[[ "$OUT" != *"not created by wave"* && "$OUT" != *"without a receipt"* ]] \
    && pass "健康树没有 unwaved" \
    || fail "健康树报了 unwaved：$(printf '%.300s' "$OUT")"

echo
echo "========== 11. missed：收据记着、命令却不见了 =========="

build_tree healthy
printf '{"schema": 1, "name": "yq", "version": "2.0", "requested": true, "commands": ["yq"]}\n' \
    > "$BASE/Shore/yq/2.0/Note"
doctor missed
[[ "$OUT" != *"records"* ]] && pass "链接都在时不报 missed" \
    || fail "误报 missed：$(printf '%.300s' "$OUT")"

rm -f "$BASE/bin/yq"
doctor missed
[[ "$RC" -eq 0 ]] && pass "missed 只是 note，不计入退出码" \
    || fail "missed 被算成了问题（rc=${RC}）"
[[ "$OUT" == *"yq@2.0 records 1 command gone from bin/"* ]] && pass "报出收据里的命令没了" \
    || fail "没报 missed：$(printf '%.300s' "$OUT")"
[[ "$OUT" == *"wave reinstall yq@2.0"* ]] && pass "并给出 wave reinstall" \
    || fail "missed 没给修复命令"

# 依赖树（requested=false）本来就不链接，不能按 missed 报
build_tree healthy
rm -f "$BASE/bin/yq"
printf '{"schema": 1, "name": "gcc", "version": "13", "requested": false, "commands": ["gcc"]}\n' \
    > "$BASE/Shore/gcc/13/Note"
doctor missed
[[ "$OUT" != *"gcc@13"* ]] && pass "依赖树的收据不按 missed 报" \
    || fail "依赖树被报 missed：$(printf '%.300s' "$OUT")"

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
