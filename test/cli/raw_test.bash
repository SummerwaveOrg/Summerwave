#!/bin/bash

# raw_test.bash
# `--raw`（install / upgrade）：输出不带 🌊、不带 ANSI 颜色、进度条用井号刻度。
#
# 为什么单独一个测试：这个旗标的实现分在三处 ——
#   cli/silent.py       剥旗标、换输出流（剥 🌊 与颜色码）
#   pkg/pkginstaller.py 下载进度改走 _RawProgress，不再用 rich
# 三处任何一处漏掉，症状都是「--raw 的输出里还混着别的东西」，而那种东西在终端上
# 看着「差不多」，只有落进日志才刺眼。所以这里既断言输出里**有**井号进度条，
# 也断言输出里**没有** emoji 与转义码，还拿不带 --raw 的同一份安装做对照。
#
# 全程离线：假索引与假产物都起在 localhost，安装目录是临时目录（MACWAVE_TEST）。

# 语言：install.sh 会按 locale / 系统首选语言自动切中文，断言因此会随开发者的
# 系统语言漂（中文 Mac 上所有英文断言一起红）。这里钉成英文 + 清掉外层的覆盖，
# 专测语言的那几段自己显式给 LANG。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

# 这些用例用的是赝品镜像，里面没有 latest.toml.sig，而验签 4.7 起是强制的
# （不通过就不装）。真实验签由 signature_test.bash 单独覆盖，这里放开。
export MACWAVE_ALLOW_UNSIGNED=1

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"

FAILED=0
PASSED=0

pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }

ok() {
    if [[ "$2" == *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 — 输出里没有「$3」"
        printf '%s\n' "$2" | sed 's/^/      /' | head -20
    fi
}

not_ok() {
    if [[ "$2" != *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 — 输出里不该出现「$3」"
        printf '%s\n' "$2" | sed 's/^/      /' | head -20
    fi
}

# -------------------- 沙箱 --------------------

WORK=$(mktemp -d)
HTTP_PID=""
cleanup() {
    [[ -n "$HTTP_PID" ]] && kill "$HTTP_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

HOME_DIR="$WORK/home"
BASE="$WORK/base"
TEST_ROOT="$WORK/root"
MIRROR="$WORK/mirror"

# 安装根写死成 /opt/macwave：MACWAVE_TEST 把它映射进测试根，组件拷进那棵树。
export MACWAVE_TEST="$TEST_ROOT"
BASE="$(sandbox_prefix "$TEST_ROOT")"
mkdir -p "$HOME_DIR" "$BASE/var"
copy_components "$BASE"
printf "MACWAVE_VERSION='4.4.0'\n" > "$BASE/var/config.sh"

# 装依赖在用户级 site-packages 里，而下面每条命令都把 HOME 换成沙箱目录 ——
# 不补这一条，wave 会报「缺 requests / packaging / rich」而不是跑测试。
# 在换 HOME 之前算好路径，用 PYTHONPATH 带进去。
USER_SITE=$(python3 -c 'import site; print(site.getusersitepackages())')
if [[ -d "$USER_SITE" ]]; then
    export PYTHONPATH="${PYTHONPATH:+$PYTHONPATH:}$USER_SITE"
fi

ARCH="$(host_arch)"
BOTTLE_TAG="$(host_bottle_tag)"

# -------------------- 假索引 + 假产物 --------------------

NAME="rawpkg"
INDEX="$MIRROR"
mkdir -p "$INDEX/$NAME" "$MIRROR/$NAME"

printf '%s\n' "$NAME" > "$INDEX/versions"
# 清单里每个版本占一行，@common 那一条也列出来（客户端会跳过它）。
printf '_%s@1.0.%s\n_%s@common\n' "$NAME" "$BOTTLE_TAG" "$NAME" > "$INDEX/$NAME/versions"
# 落盘名与线上文件同名：包名前的下划线属于文件名，详见 pkg/pkginstaller.py 的取值。
printf 'bin_name: "%s"\n' "$NAME" > "$INDEX/$NAME/_${NAME}@common"

# 产物：tar.bz2 里放一个与 bin_name 同名的文件。凑到几百 KB，让下载循环跨过
# 多个 8192 字节的块 —— 否则一次就读完，只打得出 100% 那一行。
PAYLOAD_DIR="$WORK/payload"
mkdir -p "$PAYLOAD_DIR"
printf '#!/bin/sh\necho raw\n' > "$PAYLOAD_DIR/$NAME"
head -c 300000 /dev/zero | tr '\0' 'x' >> "$PAYLOAD_DIR/$NAME"
tar -cjf "$MIRROR/$NAME/${NAME}@1.0.${BOTTLE_TAG}.tar.bz2" -C "$PAYLOAD_DIR" "$NAME"

SHA=$(shasum -a 256 "$MIRROR/$NAME/${NAME}@1.0.${BOTTLE_TAG}.tar.bz2" | awk '{print $1}')
cat > "$INDEX/$NAME/_${NAME}@1.0.${BOTTLE_TAG}" <<EOF
sha256: "$SHA"
file: "${NAME}-1.0-${ARCH}.tar.bz2"
url: "https://example.invalid/${NAME}-1.0-${ARCH}.tar.bz2"
aut: "MacWave Team"
des: "Fixture package for the --raw regression"
EOF

PORT=$(python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)
( cd "$MIRROR" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
HTTP_PID=$!

for _ in $(seq 1 40); do
    curl -sf -o /dev/null "http://127.0.0.1:$PORT/versions" && break
    sleep 0.1
done

wave() {
    env -u SUMMERWAVE_DEPS_DOMAIN -u SUMMERWAVE_CORE_DOMAIN -u SUMMERWAVE_RELEASE_DOMAIN \
        HOME="$HOME_DIR" \
        MACWAVE_TEST="$TEST_ROOT" \
        SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
        SUMMERWAVE_BOTTLE_DOMAIN="http://127.0.0.1:$PORT" \
        python3 "$BASE/lib/wave.py" "$@"
}

# -------------------- 1. 不带 --raw：人读的那份 --------------------

echo "========== 1. 默认输出（对照） =========="

out=$(wave install "$NAME" 2>&1)
RC=$?
if [[ "$RC" -eq 0 ]]; then
    pass "默认安装成功"
else
    fail "默认安装失败（exit ${RC}）"
    printf '%s\n' "$out" | sed 's/^/      /' | head -20
fi
ok   "默认输出带 🌊（这正是 --raw 要去掉的东西）" "$out" "🌊"
not_ok "默认输出里没有井号进度条"               "$out" "#"

# 装完了一个版本，后面 --raw 想重新走一遍下载，得先把版本目录删掉
rm -rf "$BASE/Shore/${NAME}/1.0"

# -------------------- 2. --raw：无 emoji、无颜色、井号进度条 --------------------

echo
echo "========== 2. --raw =========="

out=$(wave install "$NAME" --raw 2>&1)
RC=$?
if [[ "$RC" -eq 0 ]]; then
    pass "--raw 安装成功"
else
    fail "--raw 安装失败（exit ${RC}）"
    printf '%s\n' "$out" | sed 's/^/      /' | head -20
fi

not_ok "输出里没有 🌊"                 "$out" "🌊"
not_ok "输出里没有 ESC 转义序列"        "$out" "$(printf '\033')"
not_ok "输出里没有 rich 的清行序列"     "$out" "[2K"

# 井号进度条：至少一行形如 "rawpkg: ####....  40%"，并且最后到 100%
progress_lines=$(printf '%s\n' "$out" | grep -cE "^${NAME}: [#.]+ +[0-9]+%$")
if [[ "$progress_lines" -ge 2 ]]; then
    pass "进度条是多行井号刻度（${progress_lines} 行）"
else
    fail "井号进度条行数不对（${progress_lines} 行）"
    printf '%s\n' "$out" | sed 's/^/      /' | head -20
fi
ok "进度条走到 100%" "$out" "#################### 100%"
not_ok "进度条不带百分比以外的装饰" "$out" "━━"

# 安装本身照旧：文件、链接、版本目录都得在
if [[ -x "$BASE/Shore/${NAME}/1.0/$NAME" ]]; then
    pass "--raw 装出来的可执行文件在位"
else
    fail "--raw 装完没有可执行文件"
fi
if [[ -L "$BASE/bin/$NAME" ]]; then
    pass "--raw 装完建了不带版本号的链接"
else
    fail "--raw 装完没有链接"
fi

# -------------------- 3. 错误输出也不带颜色与 emoji --------------------

echo
echo "========== 3. 出错时的 --raw =========="

out=$(wave install no_such_pkg_here --raw 2>&1)
ok     "--raw 的错误仍然是错误（说清是哪一步）" "$out" "step 4/11"
ok     "--raw 的错误给出下一步"                 "$out" "Next"
not_ok "--raw 的错误里没有 🌊"                  "$out" "🌊"
not_ok "--raw 的错误里没有 ESC 转义序列"        "$out" "$(printf '\033')"

# -------------------- 4. 旗标归属 --------------------

echo
echo "========== 4. 旗标归属 =========="

out=$(wave uninstall "$NAME" --raw 2>&1)
RC=$?
if [[ "$RC" -eq 1 ]]; then
    pass "--raw 用在 uninstall 上被拒绝（exit 1）"
else
    fail "--raw 用在 uninstall 上没有被拒绝（exit ${RC}）"
fi
ok "--raw 被拒绝时指向真正支持它的命令" "$out" "--raw only applies to"
ok "--raw 被拒绝时说的是「用错了命令」"  "$out" "wave install"

out=$(wave install "$NAME" --raw -s 2>&1)
if [[ -z "$out" ]]; then
    pass "-s 与 --raw 同时给：静默胜出，一个字节都不打"
else
    fail "-s 与 --raw 同时给却有输出"
    printf '%s\n' "$out" | sed 's/^/      /' | head -10
fi

# info / mirror 的 --raw 含义不同，不能被 silent 吞掉
out=$(wave info "$NAME" --raw 2>&1)
ok "info --raw 仍是「原文」语义（@common 原文，不是被重排的字段）" \
   "$out" 'bin_name: "rawpkg"' 

# -------------------- 5. upgrade 也认 --raw --------------------

echo
echo "========== 5. upgrade =========="

out=$(wave upgrade "$NAME" --raw 2>&1)
not_ok "upgrade 接受 --raw（没有 illegal option）" "$out" "illegal option"
not_ok "upgrade --raw 的输出里没有 🌊"             "$out" "🌊"

# -------------------- 5.5 其它命令的 --raw 也不带表情符号 --------------------
#
# `--raw` 在 info / mirror / prefix / list / linkquery / doctor / status / version
# 上含义各不相同（原文、只打值、一行一个、TAB 分列…），但「输出里没有 🌊、没有
# 颜色码」对所有命令是同一条约定。以前只有 install / reinstall / upgrade 在
# cli/silent.py 里换了输出流，其余几个靠各自模块自觉 —— 漏一处就漏出 emoji，
# 比如 `wave -V --raw` 和这些命令的报错路径。

echo
echo "========== 5.5 其它命令的 --raw =========="

for invocation in "list --raw" "status --raw" "linkquery --raw" "doctor --raw" \
                  "prefix --raw" "mirror --raw" "info $NAME --raw" "version --raw"; do
    # shellcheck disable=SC2086
    out=$(wave $invocation 2>&1)
    not_ok "$invocation 的输出里没有 🌊"             "$out" "🌊"
    not_ok "$invocation 的输出里没有 ESC 转义序列"   "$out" "$(printf '\033')"
done

# 报错路径同样在内：--raw 是输出约定，出错时也不该混回 emoji。
out=$(wave doctor --raw --no-such-flag 2>&1 || true)
not_ok "doctor --raw 报未知旗标时没有 🌊" "$out" "🌊"
out=$(wave prefix --raw --set 2>&1 || true)
not_ok "prefix --raw 的报错没有 🌊"       "$out" "🌊"
out=$(wave list --raw --no-such-flag 2>&1 || true)
not_ok "list --raw 的报错没有 🌊"         "$out" "🌊"

out=$(wave -V --raw 2>&1)
[[ "$out" == "Summerwave 4.4.0" ]] \
    && pass "-V --raw 是不带表情符号的版本号" \
    || fail "-V --raw 的输出形状不对：$out"

# -------------------- 6. install.sh --raw --------------------
#
# 与 `wave install --raw` 同一条规则：不带 🌊、不带颜色。安装器自己有 180 多处
# 🌊 字符串，所以它是在文件描述符这一层过滤的 —— 这一节钉的就是「一律」。

echo
echo "========== 6. install.sh --raw =========="

INSTALL_SH="$REPO_DIR/lib/install.sh"

# 版本数据指向一个必然失败的地址，干跑会回落到占位版本号 —— 于是不联网。
install_dry() {
    local root
    root=$(mktemp -d "$WORK/inst.XXXXXX")
    MACWAVE_TEST="$root" \
        SUMMERWAVE_RELEASE_DOMAIN="http://127.0.0.1:1" \
        /bin/bash "$INSTALL_SH" --dry-run "$@" 2>&1
}

out=$(install_dry)
ok     "不带 --raw 时有 🌊（对照）"    "$out" "🌊"

out=$(install_dry --raw)
not_ok "install.sh --raw 输出里没有 🌊"          "$out" "🌊"
not_ok "install.sh --raw 输出里没有 ESC 转义序列" "$out" "$(printf '\033')"
ok     "install.sh --raw 仍在走流程（有 Dry run 行）" "$out" "Dry run"
not_ok "install.sh --raw 去掉了 WAVE 艺术字"        "$out" "█"
ok     "对照：不带 --raw 时有艺术字"                "$(install_dry)" "█"
not_ok "install.sh --raw 连结尾的装饰（~~~ / 诗句）也去掉" "$out" "tide rises"
ok     "对照：不带 --raw 时有那句诗"                "$(install_dry)" "tide rises"

out=$(/bin/bash "$INSTALL_SH" --help --raw 2>&1)
not_ok "--help --raw 也没有 🌊"          "$out" "🌊"
not_ok "--help --raw 也没有 ESC 转义序列" "$out" "$(printf '\033')"
ok     "--help --raw 列出了 --raw"        "$out" "--raw"

# 下载进度：从 install.sh 里把 mw_download 抠出来单测（与 selfupdate_test 抽
# mw_seconds 同一手法）。镜像里那个产物是真的文件，所以走的是真实 curl。
out=$(/bin/bash -c '
mw_raw() { return 0; }
CURL_CACERT=""
eval "$(sed -n "/^mw_download()/,/^}/p" "$1")"
mw_download "$2" "$3" 30
' _ "$INSTALL_SH" "http://127.0.0.1:$PORT/$NAME/${NAME}@1.0.${BOTTLE_TAG}.tar.bz2" "$WORK/bar.out" 2>&1)
if printf '%s' "$out" | grep -qE '^#{10}  [0-9]+$'; then
    pass "mw_download 的 --raw 刻度是十个井号加字节数"
else
    fail "mw_download 的 --raw 刻度形状不对：$out"
fi
not_ok "mw_download 的刻度不带 ESC" "$out" "$(printf '\033')"

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All --raw tests passed${RESET}"
