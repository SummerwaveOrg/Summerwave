#!/bin/bash

# link_test.bash
# 不带版本号软链接的回归测试：
#   装完自动链接 → 不带版本号能跑 → link / unlink / linkquery → link -a / unlink -a
#   → 卸载最高版自动降级 → uninstall --no-link 不降级 → install --no-link 不建链接
#   → 卸掉最后一个版本时删掉链接

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.bash
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -e

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
WAVE_BIN="$REPO_DIR/lib/wave.py"

if [[ ! -f "$WAVE_BIN" ]]; then
    echo -e "${RED_BOLD}🌊 Error: wave.py not found at $WAVE_BIN${RESET}"
    exit 1
fi

# 沙箱：这个测试会真装真卸，必须在自己的树里跑。以前它读的是**真实**安装的
# prefix，跑一次就把现有安装改一遍（2026-11-24 的教训）。
SANDBOX_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/link_test.XXXXXX")"
sandbox_install_tree "$SANDBOX_ROOT"
PREFIX="$SANDBOX_BASE"
PAYLOAD_DIR="$PREFIX/Shore"
BIN_DIR="$PREFIX/bin"
SBIN_DIR="$PREFIX/sbin"

PKG="test_bin_no_ext"
VER="1.0"
UNV="$BIN_DIR/$PKG"

FAILED=0
PASSED=0

pass() {
    echo -e "${GREEN}🌊 PASS: $1${RESET}"
    PASSED=$((PASSED + 1))
}

fail() {
    echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"
    FAILED=$((FAILED + 1))
}

# check <描述> <实际> <期望>
check() {
    if [[ "$2" == "$3" ]]; then
        pass "$1"
    else
        fail "$1 (expected '$3', got '$2')"
    fi
}

link_state() {
    if [[ -L "$1" ]]; then echo yes; else echo no; fi
}

unversioned_count() {
    ls "$BIN_DIR" 2>/dev/null | grep -v '@' | wc -l | tr -d ' '
}

# 造一个“已装好”的包：bin/<名>@<版本>/<名> + 带版本号的软链接。全程离线。
install_fake() {
    local version="$1"
    mkdir -p "$PAYLOAD_DIR/$PKG/$version"
    printf '#!/bin/sh\necho "Test Successful! (no-extension)"\n' > "$PAYLOAD_DIR/$PKG/$version/$PKG"
    chmod +x "$PAYLOAD_DIR/$PKG/$version/$PKG"
    ln -sfn "../Shore/$PKG/$version/$PKG" "$BIN_DIR/$PKG@$version"
}

# 造一个“已装好”的整树包：bin/<名>@<版本>/bin/<名> + .is_a_tree 标记。
# 链接目标要比单文件包多一层 bin/，linker 靠标记区分这两种形态。
install_fake_tree() {
    local version="$1"
    mkdir -p "$PAYLOAD_DIR/$PKG/$version/bin" "$PAYLOAD_DIR/$PKG/$version/share/templates"
    printf '#!/bin/sh\necho "Tree Successful!"\n' > "$PAYLOAD_DIR/$PKG/$version/bin/$PKG"
    chmod +x "$PAYLOAD_DIR/$PKG/$version/bin/$PKG"
    # 整树包里除了主命令还会有别的命令（dtc 的 fdtget、testdisk 的 photorec…）
    printf '#!/bin/sh\necho "Tree Extra!"\n' > "$PAYLOAD_DIR/$PKG/$version/bin/$PKG-extra"
    chmod +x "$PAYLOAD_DIR/$PKG/$version/bin/$PKG-extra"
    : > "$PAYLOAD_DIR/$PKG/$version/.is_a_tree"
    # 安装时 depsmanager.sh 会给每个可执行文件各建一条 bin/<名>@<版本>，
    # 主命令之外那些在卸载时最容易漏 —— 这里照它的样子造出来。
    ln -sfn "../Shore/$PKG/$version/bin/$PKG" "$BIN_DIR/$PKG@$version"
    ln -sfn "../Shore/$PKG/$version/bin/$PKG-extra" "$BIN_DIR/$PKG-extra@$version"
}

install_fake_sudo() {
    local version="$1"
    mkdir -p "$PAYLOAD_DIR/$PKG/$version/bin" "$SBIN_DIR"
    printf '#!/bin/sh\necho "Sudo Tool!"\n' > "$PAYLOAD_DIR/$PKG/$version/bin/$PKG"
    chmod +x "$PAYLOAD_DIR/$PKG/$version/bin/$PKG"
    : > "$PAYLOAD_DIR/$PKG/$version/.is_a_tree"
    : > "$PAYLOAD_DIR/$PKG/$version/.needs_sudo"
    ln -sfn "../Shore/$PKG/$version/bin/$PKG" "$SBIN_DIR/$PKG@$version"
}

cleanup() {
    rm -rf "${PAYLOAD_DIR:?}/${PKG:?}/${VER:?}" "$BIN_DIR/$PKG@2.0"
    rm -f "$BIN_DIR/$PKG@$VER" "$BIN_DIR/$PKG@2.0" "$UNV" "$BIN_DIR/$PKG-extra" \
        "$BIN_DIR/$PKG-extra@$VER" "$BIN_DIR/$PKG-extra@2.0" \
        "$SBIN_DIR/$PKG" "$SBIN_DIR/$PKG@4.0" "$SBIN_DIR/$PKG@$VER"
    # 整个沙箱一起删：这个测试现在跑在自己的安装树里，不再碰真实安装。
    rm -rf "$SANDBOX_ROOT"
}

trap cleanup EXIT

# 这里以前还有一句 `cleanup`：那是测试还跑在**真实**安装树里时留下的「先清上次
# 残留」。现在 cleanup 会把整个沙箱删掉，紧跟在建好沙箱之后调用等于把树拆了，
# 第 1 段就报 "No such file or directory"。沙箱本身就是 mktemp 新建的，不需要预清。

echo ""
echo "========== 1. 建不带版本号的链接 =========="
install_fake "$VER"
VERSIONED_LINK="$BIN_DIR/$PKG@$VER"
python3 "$WAVE_BIN" link "$PKG" </dev/null >/dev/null
check "link 后 $UNV 存在" "$(link_state "$UNV")" "yes"
check "linkquery 报告 $PKG => $VER" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "🌊 $PKG => $VER"
RUN_OUTPUT=$("$UNV")
check "不带版本号也能跑" "$([[ "$RUN_OUTPUT" == *"Test Successful! (no-extension)"* ]] && echo yes || echo no)" "yes"
check "带版本号的链接不受影响" "$(link_state "$VERSIONED_LINK")" "yes"
# 带版本号的链接可能缺失（老安装树 / 手工删掉）：wave link 要一并补齐。
rm -f "$VERSIONED_LINK"
python3 "$WAVE_BIN" link "$PKG" </dev/null >/dev/null
check "link 补齐带版本号的链接" "$(link_state "$VERSIONED_LINK")" "yes"
check "带版本号可以直接调用" "$("$VERSIONED_LINK")" "Test Successful! (no-extension)"

echo ""
echo "========== 2. unlink 与 link =========="
python3 "$WAVE_BIN" unlink "$PKG" >/dev/null
check "unlink 后链接消失" "$(link_state "$UNV")" "no"
python3 "$WAVE_BIN" link "$PKG" >/dev/null
check "link 后链接恢复" "$(link_state "$UNV")" "yes"
check "重复 link 不改指向" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "🌊 $PKG => $VER"

echo ""
echo "========== 3. -a / --all =========="
VERSIONED_BEFORE=$(ls "$BIN_DIR" | grep -c '@' || true)
python3 "$WAVE_BIN" unlink -a >/dev/null
check "unlink -a 清空无版本号链接" "$(unversioned_count)" "0"
check "unlink -a 不动带版本号的链接" "$(ls "$BIN_DIR" | grep -c '@' || true)" "$VERSIONED_BEFORE"
# bin/wave 是客户端入口（-> ../lib/wave），不是软件包链接；unlink -a 不能删它。
ln -sfn ../lib/wave "$BIN_DIR/wave"
python3 "$WAVE_BIN" unlink -a >/dev/null
check "unlink -a 不删 bin/wave" "$(link_state "$BIN_DIR/wave")" "yes"
rm -f "$BIN_DIR/wave"
python3 "$WAVE_BIN" link -a >/dev/null
check "link -a 后仍指向 $PKG => $VER" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "🌊 $PKG => $VER"
check "link -a 不动带版本号的链接" "$(ls "$BIN_DIR" | grep -c '@' || true)" "$VERSIONED_BEFORE"

# 造一个同包的更高版本（避免依赖 infosource 里真有 2.0）
make_v2() {
    install_fake 2.0
}

echo ""
echo "========== 4. 卸载最高版时自动降级 =========="
make_v2
python3 "$WAVE_BIN" link "$PKG@2.0" >/dev/null
check "已链到最高版 2.0" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "🌊 $PKG => 2.0"
python3 "$WAVE_BIN" uninstall "$PKG@2.0" >/dev/null
check "卸载 2.0 后降到 $VER" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "🌊 $PKG => $VER"

echo ""
echo "========== 5. uninstall --no-link 不会留下坏链接 =========="
make_v2
python3 "$WAVE_BIN" link "$PKG@2.0" >/dev/null

# 5.1 要删的正是链接指向的版本 → 必须报错拒绝，且什么都不删
set +e
python3 "$WAVE_BIN" uninstall "$PKG@2.0" --no-link >/dev/null 2>&1
UNLINK_EXIT=$?
set -e
check "删链接指向的版本时拒绝执行" "$UNLINK_EXIT" "1"
check "被拒绝后版本仍在" "$([[ -d "$PAYLOAD_DIR/$PKG/2.0" ]] && echo yes || echo no)" "yes"
check "被拒绝后链接未被破坏" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "🌊 $PKG => 2.0"

# 5.2 要删的不是链接指向的版本 → 允许，链接继续指向 2.0
python3 "$WAVE_BIN" uninstall "$PKG@$VER" --no-link >/dev/null
check "--no-link 后仍指向 2.0" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "🌊 $PKG => 2.0"

echo ""
echo "========== 6. 安装器接受 --no-link（离线）=========="
# 用带引号的 heredoc，不要用 `-c "…"`：Python 里的 ("--no-link", "--unlink")
# 会被 shell 当成「A"B"C"」，引号在传给 Python 之前就被吃掉了 —— 实际跑出来是
# (--no-link, --unlink)，Python 报 NameError，断言永远是空的。
# 这类写法会被 shellcheck 的 SC2140 抓住（CI 用 -S warning，直接算失败）。
FLAG_CHECK=$(cd "$PREFIX" && MACWAVE_COMPONENT_NAMES="$(components)" python3 - <<'PYCODE'
import os
import sys
sys.path[:0] = os.environ['MACWAVE_COMPONENT_NAMES'].split()
import pkginstaller as p
# 规范写法与新名字都认；旧名 --unlink 只是别名
ok = all(f in p.ALLOWED_FLAGS for f in ("--no-link", "--unlink"))
ok = ok and '--no-link' in p.parse_flags('wave install test_bin_zip@1.0 --no-link')
ok = ok and '--unlink' in p.parse_flags('wave install test_bin_zip@1.0 --unlink')
print('yes' if ok else 'no')
PYCODE
)
check "6.1 --no-link 是合法安装参数（旧名 --unlink 也认）" "$FLAG_CHECK" "yes"

# 「install 后自动建链接 / install --no-link 不建链接」需要真实下载，
# 这两条断言放在同样跑真实安装的 test/install/format_test.bash 里。

# 重建一个“装好”的 2.0，供第 7 步验证
make_v2
python3 "$WAVE_BIN" link "$PKG@2.0" </dev/null >/dev/null

echo ""
echo "========== 7. 卸掉最后一个版本时删掉链接 =========="
python3 "$WAVE_BIN" uninstall "$PKG@2.0" >/dev/null
check "已无版本可指向，链接被删除" "$(link_state "$UNV")" "no"

set +e
python3 "$WAVE_BIN" linkquery "$PKG" >/dev/null 2>&1
QUERY_EXIT=$?
set -e
check "linkquery 未链接时退出码为 1" "$QUERY_EXIT" "1"

echo ""
echo "========== 8. 悬空链接会被发现 =========="
# 不联网：用假目录造一个“已装版本”并链上，再把目录删掉，链接就悬空了
mkdir -p "$PAYLOAD_DIR/$PKG/$VER"
ln -sfn "../Shore/$PKG/$VER/$PKG" "$BIN_DIR/$PKG@$VER"
python3 "$WAVE_BIN" link "$PKG" >/dev/null
check "8.1 链接先正常建立" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "🌊 $PKG => $VER"
rm -rf "${PAYLOAD_DIR:?}/${PKG:?}/${VER:?}"
set +e
DANGLE_OUT=$(python3 "$WAVE_BIN" linkquery "$PKG" 2>&1)
DANGLE_EXIT=$?
set -e
check "8.2 悬空链接退出码为 1" "$DANGLE_EXIT" "1"
check "8.3 报出指向的版本已不存在" "$([[ "$DANGLE_OUT" == *"is not installed"* ]] && echo yes || echo no)" "yes"
# 悬空的包目录已经删了，此时它不在「已装包名」里 —— 只按包名遍历的 -a 会漏掉它
set +e
ALL_DANGLE=$(python3 "$WAVE_BIN" linkquery -a 2>&1)
ALL_DANGLE_EXIT=$?
set -e
check "8.4 linkquery -a 也能发现悬空链接" \
    "$([[ "$ALL_DANGLE" == *"$PKG"*"is not installed"* ]] && echo yes || echo no)" "yes"
check "8.5 有悬空链接时 -a 退出码为 1" "$ALL_DANGLE_EXIT" "1"
python3 "$WAVE_BIN" unlink "$PKG" >/dev/null
check "8.6 unlink 可以清掉悬空链接" "$(link_state "$UNV")" "no"

echo ""
echo "========== 9. 整树软件包（.is_a_tree） =========="
install_fake_tree "$VER"
python3 "$WAVE_BIN" link "$PKG" >/dev/null
check "9.1 linkquery 报告 $PKG => $VER" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "🌊 $PKG => $VER"
check "9.2 链接指向 bin/ 下那一个可执行文件" \
    "$(readlink "$UNV")" "../Shore/$PKG/$VER/bin/$PKG"
RUN_OUTPUT=$("$UNV")
check "9.3 不带版本号也能跑" "$([[ "$RUN_OUTPUT" == *"Tree Successful!"* ]] && echo yes || echo no)" "yes"
check "9.4 安装目录仍是 bin/<名>@<版本>" "$([[ -d "$PAYLOAD_DIR/$PKG/$VER" ]] && echo yes || echo no)" "yes"
EXTRA_UNV="$BIN_DIR/$PKG-extra"
check "9.5 其余命令也建了不带版本号的链接" "$(link_state "$EXTRA_UNV")" "yes"
check "9.6 其余命令的链接指向同一个包的 bin/" \
    "$(readlink "$EXTRA_UNV")" "../Shore/$PKG/$VER/bin/$PKG-extra"
check "9.7 其余命令能跑" "$("$EXTRA_UNV")" "Tree Extra!"
# 这一步是回退过的东西：附属命令不是包，拿它的名字去 bin/ 里找 {名}@{版} 永远找不到，
# 于是 -a 在每台装了整树包的机器上都吐一片「is not linked」并以 1 退出。
check "9.8 附属命令按包名回答" \
    "$(python3 "$WAVE_BIN" linkquery "$PKG-extra")" "🌊 $PKG-extra => $PKG@$VER"
set +e
TREE_ALL=$(python3 "$WAVE_BIN" linkquery -a 2>&1)
TREE_ALL_EXIT=$?
set -e
check "9.9 linkquery -a 不误报整树包的附属命令" \
    "$([[ "$TREE_ALL" == *"(not linked)"* ]] && echo yes || echo no)" "no"
# 包多时 -a 会排两列，名字与版本之间补多少空格取决于最长的名字 —— 所以分两段
# 找：某一行同时有这个名字和这个版本，不去数中间的空格。
check "9.10 linkquery -a 里有 ${PKG} => ${VER}" \
    "$(printf '%s\n' "$TREE_ALL" | grep -F "${PKG}" | grep -qF "=> ${VER}" && echo yes || echo no)" "yes"
check "9.11 全部正常时 -a 退出码为 0" "$TREE_ALL_EXIT" "0"
python3 "$WAVE_BIN" unlink "$PKG" >/dev/null
check "9.12 unlink 后主命令链接消失" "$(link_state "$UNV")" "no"
check "9.13 unlink 后其余命令的链接也消失" "$(link_state "$EXTRA_UNV")" "no"
check "9.13b unlink 不动带版本号的链接" "$(link_state "$BIN_DIR/$PKG@$VER")" "yes"
check "9.13c 附属命令的带版本号链接也还在" "$(link_state "$BIN_DIR/$PKG-extra@$VER")" "yes"
# 卸载同样要摘掉它们。只删「链接名 == 包名」那一条会留下死链：命令变成 command not
# found，`linkquery -a` 还会把它报成孤儿（random_test 就是这么发现的）。
install_fake_tree "$VER"
python3 "$WAVE_BIN" link "$PKG" >/dev/null
check "9.14 重新装上附属命令的链接还在" "$(link_state "$EXTRA_UNV")" "yes"
# --raw 是给脚本的完整链接表：一行一个 名字@版本，含附属命令，不含没链接的包。
RAW_OUT=$(python3 "$WAVE_BIN" linkquery --raw)
check "9.14b --raw 里有 ${PKG}@${VER}" \
    "$(printf '%s\n' "$RAW_OUT" | grep -qxF "${PKG}@${VER}" && echo yes || echo no)" "yes"
check "9.14c --raw 里有附属命令" \
    "$(printf '%s\n' "$RAW_OUT" | grep -qxF "${PKG}-extra@${VER}" && echo yes || echo no)" "yes"
check "9.14d --raw 里没有 🌊" "$(printf '%s\n' "$RAW_OUT" | grep -c '🌊')" "0"
python3 "$WAVE_BIN" uninstall "$PKG@$VER" >/dev/null 2>&1 || true
check "9.15 卸载后附属命令的链接一起消失" "$(link_state "$EXTRA_UNV")" "no"
# 带版本号的那一套（bin/<名>@<版本>）同样要摘掉。它们只覆盖了主命令时，
# random_test 的「bin/ 没有残留」会在装过 dtc / git 的机器上红。
check "9.16 卸载后附属命令的带版本链接也消失" \
    "$(link_state "$BIN_DIR/$PKG-extra@$VER")" "no"
check "9.17 主命令的带版本链接也没了" "$(link_state "$BIN_DIR/$PKG@$VER")" "no"

echo ""
echo "========== 10. relink：只补树里新冒出来的命令 =========="
# 典型来源是 `pip install black`：脚本被写进 Shore/<包>/<版本>/bin/，
# 而 PATH 上只有 <根>/bin 一个目录 —— 不补链的话命令装上了却找不到。
install_fake_tree "3.0"
python3 "$WAVE_BIN" link "$PKG@3.0" </dev/null >/dev/null
check "10.1 link 之后主命令有链接" "$(link_state "$BIN_DIR/$PKG")" "yes"

# 模拟 pip 往树里再写一个脚本：这一条在安装那一刻并不存在。
printf '#!/bin/sh\necho "New Tool!"\n' > "$PAYLOAD_DIR/$PKG/3.0/bin/$PKG-new"
chmod +x "$PAYLOAD_DIR/$PKG/3.0/bin/$PKG-new"
check "10.2 新命令一开始没有链接" "$(link_state "$BIN_DIR/$PKG-new")" "no"

RE_OUT=$(python3 "$WAVE_BIN" relink "$PKG" </dev/null)
check "10.3 relink 之后新命令有链接" "$(link_state "$BIN_DIR/$PKG-new")" "yes"
check "10.3b relink 也给新命令补了带版本号的链接" "$(link_state "$BIN_DIR/$PKG-new@3.0")" "yes"
check "10.4 relink 报告补了哪个命令" \
    "$(printf '%s\n' "$RE_OUT" | grep -c "$PKG-new")" "1"

# 只补缺的：已有的链接一个都不动（否则会把用户的 wave unlink 撤销掉）。
python3 "$WAVE_BIN" unlink "$PKG" </dev/null >/dev/null
RE_OUT=$(python3 "$WAVE_BIN" relink "$PKG" </dev/null)
check "10.5 unlink 过的主命令不会被 relink 复活" "$(link_state "$BIN_DIR/$PKG")" "no"
check "10.6 但同树里还没链过的命令照样补上" "$(link_state "$BIN_DIR/$PKG-new")" "yes"
# 再跑一次：这一回真的没东西可补（上面那次把 extra/new 都补上了）。
RE_OUT=$(python3 "$WAVE_BIN" relink "$PKG" </dev/null)
check "10.7 没有可补的时候直说" \
    "$(printf '%s\n' "$RE_OUT" | grep -c "Nothing to relink")" "1"

rm -f "$BIN_DIR/$PKG-new" "$BIN_DIR/$PKG-new@3.0"
rm -rf "${PAYLOAD_DIR:?}/${PKG:?}/3.0"

echo ""
echo "========== 11. sudo 包链接进 sbin/ =========="
# 模拟旧版：3.9 还是普通包，链接在 bin/；4.0 声明 sudo，重链时必须把旧裸链摘掉。
mkdir -p "$PAYLOAD_DIR/$PKG/3.9/bin"
printf '#!/bin/sh\necho "Old Tool!"\n' > "$PAYLOAD_DIR/$PKG/3.9/bin/$PKG"
chmod +x "$PAYLOAD_DIR/$PKG/3.9/bin/$PKG"
ln -sfn "../Shore/$PKG/3.9/bin/$PKG" "$BIN_DIR/$PKG@3.9"
ln -sfn "../Shore/$PKG/3.9/bin/$PKG" "$BIN_DIR/$PKG"
install_fake_sudo "4.0"
python3 "$WAVE_BIN" link "$PKG@4.0" </dev/null >/dev/null
check "11.0 旧 bin/ 裸链接被摘掉" "$(link_state "$BIN_DIR/$PKG")" "no"
check "11.1 sudo 包的主链接在 sbin/" "$(link_state "$SBIN_DIR/$PKG")" "yes"
check "11.2 sudo 包不再出现在 bin/" "$(link_state "$BIN_DIR/$PKG")" "no"
check "11.3 linkquery 仍能看到版本" "$(python3 "$WAVE_BIN" linkquery "$PKG")" "🌊 $PKG => 4.0"
python3 "$WAVE_BIN" unlink "$PKG" </dev/null >/dev/null
check "11.4 unlink 摘掉的是 sbin/ 的链接" "$(link_state "$SBIN_DIR/$PKG")" "no"
check "11.4b unlink 不动带版本号的链接" "$(link_state "$SBIN_DIR/$PKG@4.0")" "yes"
python3 "$WAVE_BIN" link "$PKG" </dev/null >/dev/null
check "11.5 link 重新建到 sbin/" "$(link_state "$SBIN_DIR/$PKG")" "yes"
rm -rf "${PAYLOAD_DIR:?}/${PKG:?}/4.0" "${PAYLOAD_DIR:?}/${PKG:?}/3.9"
rm -f "$SBIN_DIR/$PKG" "$SBIN_DIR/$PKG@4.0" "$BIN_DIR/$PKG@3.9"

echo ""
echo "========== 12. 升级后旧版附属命令的链接被摘掉 =========="
# python3 3.15.2 -> 3.15.3 的真实症状：旧版 bin/ 里 pip 装的 pyinstaller、
# pygmentize 在新版中不存在，不带版本号的链接却还指着已删的旧目录（doctor 报死链）。
TREE="tree_swap"
mkdir -p "$PAYLOAD_DIR/$TREE/5.0/bin"
printf '#!/bin/sh\necho main5\n' > "$PAYLOAD_DIR/$TREE/5.0/bin/$TREE"
printf '#!/bin/sh\necho extra5\n' > "$PAYLOAD_DIR/$TREE/5.0/bin/$TREE-extra"
chmod +x "$PAYLOAD_DIR/$TREE/5.0/bin/$TREE" "$PAYLOAD_DIR/$TREE/5.0/bin/$TREE-extra"
: > "$PAYLOAD_DIR/$TREE/5.0/.is_a_tree"
ln -sfn "../Shore/$TREE/5.0/bin/$TREE" "$BIN_DIR/$TREE@5.0"
ln -sfn "../Shore/$TREE/5.0/bin/$TREE-extra" "$BIN_DIR/$TREE-extra@5.0"
python3 "$WAVE_BIN" link "$TREE" </dev/null >/dev/null
check "12.0 旧版附属命令有链接" "$(link_state "$BIN_DIR/$TREE-extra")" "yes"

mkdir -p "$PAYLOAD_DIR/$TREE/5.1/bin"
printf '#!/bin/sh\necho main51\n' > "$PAYLOAD_DIR/$TREE/5.1/bin/$TREE"
chmod +x "$PAYLOAD_DIR/$TREE/5.1/bin/$TREE"
: > "$PAYLOAD_DIR/$TREE/5.1/.is_a_tree"
rm -rf "${PAYLOAD_DIR:?}/${TREE:?}/5.0"
python3 "$WAVE_BIN" link "$TREE" </dev/null >/dev/null
check "12.1 主命令改指 5.1" \
    "$(readlink "$BIN_DIR/$TREE")" "../Shore/$TREE/5.1/bin/$TREE"
check "12.2 新版不再提供的附属命令链接被摘掉" "$(link_state "$BIN_DIR/$TREE-extra")" "no"
check "12.3 旧版遗留的带版本链接也被摘掉" "$(link_state "$BIN_DIR/$TREE-extra@5.0")" "no"

echo ""
echo "=========================================="
echo "🌊 Passed: $PASSED"
echo "🌊 Failed: $FAILED"
echo "=========================================="

if [[ "$FAILED" -gt 0 ]]; then
    exit 1
fi

exit 0
