#!/bin/bash

# multi_install_test.sh
# `wave install a, b, c@ver` —— 逗号分隔的多包安装。
#
# 为什么要单独测：
#   * 「逗号后面可以没有空格」是解析层的约定，`jq,yq` 与 `jq, yq` 在 shell 里
#     是**不同的 argv 形态**（一个词 vs 两个词），解析必须两种都认；
#   * 一个包失败不能拖垮其余 —— 汇总里要能看出哪个成了、哪个没成；
#   * 旗标（--no-link / --proxy / --ver）不能因为多包而错位，尤其是带值的旗标，
#     它们的值不能被抓成包名。
#
# 全程离线：假索引与假产物都起在 127.0.0.1，安装目录是 MACWAVE_TEST 临时根。

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.sh
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
PYTHON=${PYTHON:-python3}

# 索引按 arm64 / amd64 分目录，而 CI 的 Linux runner 是 x86_64 —— 写死 arm64
# 会让产物名与客户端要的对不上（platform.machine() 决定它去要哪个）。按本机选。
case "$(uname -m)" in
    arm64|aarch64) ARCH=arm64 ;;
    *) ARCH=amd64 ;;
esac
# 0.1.0 的产物标签：<os>-<arch>，写进版本记录名（与 config/platforminfo.py 的
# bottle_tag() 一致）。
case "$(uname -s)" in
    Darwin) BOTTLE_TAG="macos-$ARCH" ;;
    *)      BOTTLE_TAG="linux-$ARCH" ;;
esac

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

# shellcheck source=./components.sh
source "$SCRIPT_DIR/components.sh"

WORK=$(mktemp -d)
PORT=$((18000 + RANDOM % 1000))
SERVER_PID=""
cleanup() {
    [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

MIRROR="$WORK/mirror"
ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"

echo "========== 0. 造一个本地镜像（三个假包） =========="
mkdir -p "$MIRROR/infosource" "$MIRROR/bottle" "$BASE/var"
copy_components "$BASE/" >/dev/null
printf "MACWAVE_VERSION='4.5.0'\n" > "$BASE/var/config.sh"

make_pkg() {
    local name="$1" alias="${2:-}" alias2="${3:-}" dir
    dir="$WORK/src-$name"
    mkdir -p "$dir" "$MIRROR/bottle/$name" "$MIRROR/infosource/$name"
    printf '#!/bin/sh\necho %s\n' "$name" > "$dir/$name"
    chmod 755 "$dir/$name"
    tar cjf "$MIRROR/bottle/$name/$name@1.0.$BOTTLE_TAG.tar.bz2" -C "$dir" "$name"

    local sha
    sha=$(shasum -a 256 "$MIRROR/bottle/$name/$name@1.0.$BOTTLE_TAG.tar.bz2" | cut -d' ' -f1)
    cat > "$MIRROR/infosource/$name/_$name@common" <<EOF
bin_name: "$name"
des: "multi-install probe"
hom: "https://example.invalid/"
lic: "MIT"
aut: "probe"
EOF
    if [[ -n "$alias" ]]; then
        echo "aliases: \"$alias\"" >> "$MIRROR/infosource/$name/_$name@common"
        [[ -n "$alias2" ]] && echo "         \"$alias2\"" >> "$MIRROR/infosource/$name/_$name@common"
    fi
    cat > "$MIRROR/infosource/$name/_$name@1.0.$BOTTLE_TAG" <<EOF
sha256: "$sha"
file: "${name}_${ARCH}.tar.bz2"
url: "http://127.0.0.1:$PORT/bottle/$name/$name%401.0.$BOTTLE_TAG.tar.bz2"
min_os: "12.0"
EOF
}

for name in test_x test_y test_z; do
    make_pkg "$name"
done
make_pkg test_a test_alias test_alias2

"$PYTHON" "$REPO_DIR/scripts/build_versions_index.py" \
    --infosource "$MIRROR/infosource" --mirror "$MIRROR" >/dev/null 2>&1

(cd "$MIRROR" && exec "$PYTHON" -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) &
SERVER_PID=$!
sleep 1

if curl -s -o /dev/null -w '%{http_code}' \
        "http://127.0.0.1:$PORT/infosource/versions" | grep -q 200; then
    pass "本地镜像起来了（${PORT}）"
else
    fail "本地镜像没起来，后面的用例都会误报"
    exit 1
fi

export MACWAVE_TEST="$ROOT"
export SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT/infosource"
export SUMMERWAVE_BOTTLE_DOMAIN="http://127.0.0.1:$PORT/bottle"

run_wave() { "$PYTHON" "$REPO_DIR/lib/wave.py" "$@" </dev/null; }

echo
echo "========== 1. 逗号分隔、其中一个是坏名字 =========="
OUT=$(run_wave install "test_x, test_zzz" 2>&1); RC=$?
if [ "$RC" -ne 0 ]; then
    pass "有包失败时退出码非 0"
else
    fail "有包失败却返回 0：$OUT"
fi
case "$OUT" in
    *"Installed 1 of 2"*) pass "汇总写明装成 1 个 / 共 2 个" ;;
    *) fail "汇总行不对：$(printf '%s' "$OUT" | tail -3)" ;;
esac
case "$OUT" in
    *"failed test_zzz"*) pass "汇总里点名失败的是 test_zzz" ;;
    *) fail "没点名失败的包" ;;
esac
if [ -L "$BASE/bin/test_x" ]; then
    pass "失败的那个没妨碍 test_x 装好"
else
    fail "test_x 没装上（一个坏名字拖垮了整批）"
fi
if [ -L "$BASE/bin/test_x@1.0" ]; then
    pass "安装同时建了带版本号的链接 bin/test_x@1.0"
else
    fail "安装没有建带版本号的链接 bin/test_x@1.0"
fi
if [ -x "$BASE/bin/test_x@1.0" ] && [[ "$("$BASE/bin/test_x@1.0")" == "test_x" ]]; then
    pass "test_x@1.0 可以直接调用"
else
    fail "test_x@1.0 不能直接调用"
fi

echo
echo "========== 2. 逗号后面不带空格 =========="
OUT=$(run_wave install "test_y,test_z" 2>&1); RC=$?
if [ "$RC" -eq 0 ]; then
    pass "test_y,test_z（无空格）安装成功"
else
    fail "无空格写法失败（rc=${RC}）：$(printf '%s' "$OUT" | tail -3)"
fi
for name in test_y test_z; do
    if [ -L "$BASE/bin/$name" ]; then
        pass "$name 的链接在"
    else
        fail "$name 没装上"
    fi
done
LIST_OUT=$(run_wave list 2>&1)
case "$LIST_OUT" in
    *test_x*) pass "wave list 里能看到 test_x" ;;
    *) fail "wave list 缺 test_x：$LIST_OUT" ;;
esac
case "$LIST_OUT" in
    *test_z*) pass "wave list 里能看到 test_z" ;;
    *) fail "wave list 缺 test_z：$LIST_OUT" ;;
esac

echo
echo "========== 3. 带值的旗标不能被当成包名 =========="
OUT=$(run_wave install --ver 1.0 "test_x, test_y" 2>&1); RC=$?
case "$OUT" in
    *"--ver cannot be used when installing several packages"*)
        pass "多包 + --ver 明确拒绝" ;;
    *) fail "多包 + --ver 没给出清楚的拒绝（rc=${RC}）：$(printf '%s' "$OUT" | tail -3)" ;;
esac
if [ "$RC" -ne 0 ]; then
    pass "多包 + --ver 退出码非 0"
else
    fail "多包 + --ver 返回了 0"
fi

echo
echo "========== 3.5 只用空格分隔（不带逗号）也认 =========="
# 这是「用户手滑/习惯」的那条路：apt、brew 都是空格分隔，所以这里也照收，
# 而不是把第二个词当噪声丢掉 —— 静默忽略参数比报错更危险。
OUT=$(run_wave install test_x test_y 2>&1); RC=$?
if [ "$RC" -eq 0 ]; then
    pass "wave install a b c（空格分隔）同样按多包处理"
else
    fail "空格分隔没被当成多包（rc=${RC}）：$(printf '%s' "$OUT" | tail -3)"
fi
case "$OUT" in
    *"Installed 2 of 2"*) pass "空格分隔的汇总也是 2 of 2" ;;
    *) fail "空格分隔的汇总不对：$(printf '%s' "$OUT" | tail -3)" ;;
esac

echo
echo "========== 4. 单个包的老写法不受影响 =========="
OUT=$(run_wave install test_y 2>&1); RC=$?
if [ "$RC" -eq 0 ]; then
    pass "wave install <单个包> 仍然可用"
else
    fail "单包安装坏了（rc=${RC}）：$(printf '%s' "$OUT" | tail -3)"
fi

echo
echo "========== 5. --no-link 真的不建链接 =========="
# 链接是 pkginstaller.sh 建的，以前只有 Python 那一步认这个旗标 —— 于是
# `wave install --no-link` 照样在 bin/ 下留一条链接（format-test 一直在报）。
run_wave uninstall test_y >/dev/null 2>&1
if [ -L "$BASE/bin/test_y" ]; then
    rm -f "$BASE/bin/test_y"
fi
OUT=$(run_wave install test_y --no-link 2>&1); RC=$?
if [ "$RC" -eq 0 ]; then
    pass "--no-link 安装成功"
else
    fail "--no-link 安装失败（rc=${RC}）：$(printf '%s' "$OUT" | tail -3)"
fi
if [ -L "$BASE/bin/test_y" ]; then
    fail "--no-link 仍然建出了 bin/test_y"
else
    pass "--no-link 没有建 bin/test_y"
fi
if [ -L "$BASE/bin/test_y@1.0" ]; then
    pass "--no-link 仍然建了带版本号的链接 bin/test_y@1.0"
else
    fail "--no-link 连带版本号的链接也没建"
fi
case "$OUT" in
    *"Link created at"*) fail "--no-link 还在宣称建了链接" ;;
    *) pass "--no-link 不宣称建了链接" ;;
esac

echo
echo "========== 6. 拼错的取值旗标：只报一次，值不当包名 =========="
# `--limit-rte 10k` 里 10k 是值，不是第二个包名。校验必须先于拆包名，
# 否则同一条参数错误会被打印两遍，还会多一次「failed 10k」。
OUT=$(run_wave install test_x --limit-rte 10k 2>&1); RC=$?
if [ "$RC" -ne 0 ]; then
    pass "写错取值旗标时退出码非 0"
else
    fail "写错取值旗标却返回 0：$(printf '%s' "$OUT" | tail -3)"
fi
count=$(printf '%s\n' "$OUT" | grep -c "illegal option --limit-rte")
if [ "$count" -eq 1 ]; then
    pass "同一条旗标错误只报一次"
else
    fail "旗标错误报了 ${count} 次：$(printf '%s' "$OUT" | grep 'illegal option')"
fi
case "$OUT" in
    *"Did you mean"*)
        if printf '%s' "$OUT" | grep -q -- "--limit-rate"; then
            pass "给出 --limit-rate 建议"
        else
            fail "建议里没有 --limit-rate：$(printf '%s' "$OUT" | tail -4)"
        fi
        ;;
    *) fail "没有 --limit-rate 建议：$(printf '%s' "$OUT" | tail -4)" ;;
esac
case "$OUT" in
    *"wave install test_x --limit-rate 10k"*) pass "给出可直接复制的完整命令" ;;
    *) fail "没有完整命令建议：$(printf '%s' "$OUT" | tail -4)" ;;
esac
case "$OUT" in
    *"[1/2]"*|*"failed 10k"*|*"Installed 0 of 2"*)
        fail "值 10k 仍被当成包名：$(printf '%s' "$OUT" | tail -4)" ;;
    *) pass "值 10k 没有被当成包名" ;;
esac

OUT=$(run_wave install test_x --limit-rte=10k 2>&1); RC=$?
case "$OUT" in
    *"wave install test_x --limit-rate=10k"*) pass "--flag=value 的建议保留等号写法" ;;
    *) fail "--flag=value 的建议不对：$(printf '%s' "$OUT" | tail -4)" ;;
esac

OUT=$(run_wave install test_x --limit-rte 2>&1); RC=$?
case "$OUT" in
    *"wave install test_x --limit-rate 400K"*) pass "缺值时补上示例值 400K" ;;
    *) fail "缺值时的建议不对：$(printf '%s' "$OUT" | tail -4)" ;;
esac

OUT=$(run_wave install test_z --limit-rate 10k 2>&1); RC=$?
if [ "$RC" -eq 0 ]; then
    pass "拼写正确的 --limit-rate 仍然可用"
else
    fail "--limit-rate 被误判（rc=${RC}）：$(printf '%s' "$OUT" | tail -3)"
fi

echo
echo "========== 7. 别名：wave install <别名> 装到规范名下 =========="
if [ -f "$MIRROR/infosource/ALIASES.toml" ]; then
    pass "镜像生成了 ALIASES.toml 映射文件"
else
    fail "镜像没有 ALIASES.toml 映射文件"
fi

OUT=$(run_wave install test_alias 2>&1); RC=$?
if [ "$RC" -eq 0 ]; then
    pass "wave install test_alias 成功（没有快照，走 ALIASES.toml 文件）"
else
    fail "别名安装失败（rc=${RC}）：$(printf '%s' "$OUT" | tail -4)"
fi
if [ -d "$BASE/Shore/test_a/1.0" ]; then
    pass "装到规范包名的目录 Shore/test_a/1.0"
else
    fail "安装目录不对：$(ls "$BASE/Shore" 2>&1)"
fi
if [ -L "$BASE/bin/test_a" ] && [[ "$("$BASE/bin/test_a")" == "test_a" ]]; then
    pass "链接仍是 bin/test_a（与直接装 test_a 完全一样）"
else
    fail "bin/test_a 链接不对"
fi
if [ -e "$BASE/Shore/test_alias" ] || [ -e "$BASE/bin/test_alias" ]; then
    fail "别名不应该产生第二个目录或命令"
else
    pass "别名不产生第二个安装目录，也不建 bin/test_alias"
fi

LIST_OUT=$(run_wave list 2>&1)
case "$LIST_OUT" in
    *"test_a@1.0 (aliases: test_alias, test_alias2)"*) pass "wave list 显示安装名与多个别名" ;;
    *) fail "wave list 没显示别名：$LIST_OUT" ;;
esac

OUT=$(run_wave uninstall test_alias 2>&1); RC=$?
if [ "$RC" -eq 0 ] && [ ! -d "$BASE/Shore/test_a/1.0" ]; then
    pass "uninstall 认别名（用缓存下来的 aliases 映射）"
else
    fail "uninstall 别名失败（rc=${RC}）：$(printf '%s' "$OUT" | tail -3)"
fi

OUT=$(run_wave install test_alias2 2>&1); RC=$?
if [ "$RC" -eq 0 ] && [ -d "$BASE/Shore/test_a/1.0" ]; then
    pass "第二个别名 test_alias2 同样解析到 test_a（TOML 里多条映射）"
else
    fail "第二个别名失败（rc=${RC}）：$(printf '%s' "$OUT" | tail -3)"
fi

echo
echo "=========================================="
echo "🌊 Passed: $PASSED"
echo "🌊 Failed: $FAILED"
echo "=========================================="

if [ "$FAILED" -eq 0 ]; then
    echo "🌊 All multi-install checks passed"
    exit 0
else
    echo "🌊 multi-install checks failed"
    exit 1
fi
