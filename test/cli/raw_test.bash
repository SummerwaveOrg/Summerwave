#!/bin/bash

# raw_test.bash
# `--raw`（install / upgrade）：输出不带 wave mark、不带 ANSI 颜色、进度条用井号刻度。
#
# 为什么单独一个测试：这个旗标的实现分在三处 ——
#   cli/silent.py       剥旗标、换输出流（剥 wave mark 与颜色码）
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

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"

TEST_DIR="/tmp/sw_raw"
RESULTS="$TEST_DIR/results/raw.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

FAILED=0
PASSED=0

pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

WAVE_MARK=$'\360\237\214\212'
HEAVY_MARK=$'\342\224\201\342\224\201'
BLOCK_MARK=$'\342\226\210'

ok() {
    if [[ "$2" == *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 -- output does not contain \"$3\""
        printf '%s\n' "$2" | sed 's/^/      /' | head -20
    fi
}

not_ok() {
    if [[ "$2" != *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 -- output should not contain \"$3\""
        printf '%s\n' "$2" | sed 's/^/      /' | head -20
    fi
}

# not_escape <description> <text>: the text must not contain an ESC byte
not_escape() {
    if printf '%s' "$2" | python3 -c 'import sys; sys.exit(1 if chr(27) in sys.stdin.read() else 0)'; then
        pass "$1"
    else
        fail "$1 -- output contains an ESC escape sequence"
    fi
}

# -------------------- sandbox --------------------

set +x
WORK=$(mktemp -d)
set -x
HTTP_PID=""
cleanup() {
    if [[ -n "$HTTP_PID" ]]; then
        kill "$HTTP_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

HOME_DIR="$WORK/home"
BASE="$WORK/base"
TEST_ROOT="$WORK/root"
MIRROR="$WORK/mirror"

# 安装根写死成 /opt/macwave：MACWAVE_TEST 把它映射进测试根，组件拷进那棵树。
export MACWAVE_TEST="$TEST_ROOT"
set +x
BASE="$(sandbox_prefix "$TEST_ROOT")"
set -x
mkdir -p "$HOME_DIR" "$BASE/var"
copy_components "$BASE"
printf "MACWAVE_VERSION='4.4.0'\n" > "$BASE/var/config.sh"

# 装依赖在用户级 site-packages 里，而下面每条命令都把 HOME 换成沙箱目录 ——
# 不补这一条，wave 会报「缺 requests / packaging / rich」而不是跑测试。
# 在换 HOME 之前算好路径，用 PYTHONPATH 带进去。
set +x
USER_SITE=$(python3 -c 'import site; print(site.getusersitepackages())')
set -x
if [[ -d "$USER_SITE" ]]; then
    export PYTHONPATH="${PYTHONPATH:+$PYTHONPATH:}$USER_SITE"
fi

set +x
ARCH="$(host_arch)"
BOTTLE_TAG="$(host_bottle_tag)"
set -x

# -------------------- fake index + fake artifact --------------------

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

set +x
SHA=$(shasum -a 256 "$MIRROR/$NAME/${NAME}@1.0.${BOTTLE_TAG}.tar.bz2" | awk '{print $1}')
set -x
cat > "$INDEX/$NAME/_${NAME}@1.0.${BOTTLE_TAG}" <<EOF
sha256: "$SHA"
file: "${NAME}-1.0-${ARCH}.tar.bz2"
url: "https://example.invalid/${NAME}-1.0-${ARCH}.tar.bz2"
aut: "MacWave Team"
des: "Fixture package for the --raw regression"
EOF

set +x
PORT=$(python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)
set -x
( cd "$MIRROR" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
HTTP_PID=$!

for _ in {1..40}; do
    if curl -sf -o /dev/null "http://127.0.0.1:$PORT/versions"; then break; fi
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

# -------------------- default output (control) --------------------

section "Default output (control)"

RC=0
set +x
out=$(wave install "$NAME" 2>&1) || RC=$?
set -x
if [[ "$RC" -eq 0 ]]; then
    pass "default install succeeded"
else
    fail "default install failed (exit ${RC})"
    printf '%s\n' "$out" | sed 's/^/      /' | head -20
fi
ok   "default output has the wave mark (what --raw removes)" "$out" "$WAVE_MARK"
not_ok "default output has no hash progress bar"               "$out" "#"

# 装完了一个版本，后面 --raw 想重新走一遍下载，得先把版本目录删掉
rm -rf "$BASE/Shore/${NAME}/1.0"

# -------------------- --raw: no emoji, no colour, hash progress bar --------------------

section "--raw"

RC=0
set +x
out=$(wave install "$NAME" --raw 2>&1) || RC=$?
set -x
if [[ "$RC" -eq 0 ]]; then
    pass "--raw install succeeded"
else
    fail "--raw install failed (exit ${RC})"
    printf '%s\n' "$out" | sed 's/^/      /' | head -20
fi

not_ok "output has no wave mark"                 "$out" "$WAVE_MARK"
not_escape "output has no ESC escape sequence"   "$out"
not_ok "output has no rich clear-line sequence"     "$out" "[2K"

# 井号进度条：至少一行形如 "rawpkg: ####....  40%"，并且最后到 100%
set +x
progress_lines=$(printf '%s\n' "$out" | grep -cE "^${NAME}: [#.]+ +[0-9]+%$") || true
set -x
if [[ "$progress_lines" -ge 2 ]]; then
    pass "progress bar is multiple hash-tick lines (${progress_lines} lines)"
else
    fail "hash progress bar line count is wrong (${progress_lines} lines)"
    printf '%s\n' "$out" | sed 's/^/      /' | head -20
fi
ok "progress bar reaches 100%" "$out" "#################### 100%"
not_ok "progress bar has no decoration beyond the percentage" "$out" "$HEAVY_MARK"

# 安装本身照旧：文件、链接、版本目录都得在
if [[ -x "$BASE/Shore/${NAME}/1.0/$NAME" ]]; then
    pass "--raw installed executable is in place"
else
    fail "--raw install produced no executable"
fi
if [[ -L "$BASE/bin/$NAME" ]]; then
    pass "--raw install created an unversioned link"
else
    fail "--raw install created no link"
fi

# -------------------- error output also has no colour or emoji --------------------

section "--raw on error"

set +x
out=$(wave install no_such_pkg_here --raw 2>&1) || true
set -x
ok     "--raw errors are still errors (say which step)" "$out" "step 4/11"
ok     "--raw errors give the next step"                 "$out" "Next"
not_ok "--raw errors have no wave mark"                  "$out" "$WAVE_MARK"
not_escape "--raw errors have no ESC escape sequence"    "$out"

# -------------------- flag ownership --------------------

section "Flag ownership"

RC=0
set +x
out=$(wave uninstall "$NAME" --raw 2>&1) || RC=$?
set -x
if [[ "$RC" -eq 1 ]]; then
    pass "--raw used on uninstall is rejected (exit 1)"
else
    fail "--raw used on uninstall was not rejected (exit ${RC})"
fi
ok "--raw rejection points at the commands that really support it" "$out" "--raw only applies to"
ok "--raw rejection says it is used on the wrong command"  "$out" "wave install"

set +x
out=$(wave install "$NAME" --raw -s 2>&1) || true
set -x
if [[ -z "$out" ]]; then
    pass "-s and --raw together: silent wins, not a single byte printed"
else
    fail "-s and --raw together produced output"
    printf '%s\n' "$out" | sed 's/^/      /' | head -10
fi

# info / mirror 的 --raw 含义不同，不能被 silent 吞掉
set +x
out=$(wave info "$NAME" --raw 2>&1) || true
set -x
ok "info --raw is still the 'literal text' meaning (raw @common, not reordered fields)" \
   "$out" 'bin_name: "rawpkg"'

# -------------------- upgrade also accepts --raw --------------------

section "upgrade"

set +x
out=$(wave upgrade "$NAME" --raw 2>&1) || true
set -x
not_ok "upgrade accepts --raw (no illegal option)" "$out" "illegal option"
not_ok "upgrade --raw output has no wave mark"             "$out" "$WAVE_MARK"

# -------------------- other commands' --raw has no emoji either --------------------
#
# `--raw` 在 info / mirror / prefix / list / linkquery / doctor / status / version
# 上含义各不相同（原文、只打值、一行一个、TAB 分列…），但「输出里没有 wave mark、没有
# 颜色码」对所有命令是同一条约定。以前只有 install / reinstall / upgrade 在
# cli/silent.py 里换了输出流，其余几个靠各自模块自觉 —— 漏一处就漏出 emoji，
# 比如 `wave -V --raw` 和这些命令的报错路径。

section "Other commands' --raw"

for invocation in "list --raw" "status --raw" "linkquery --raw" "doctor --raw" \
                  "prefix --raw" "mirror --raw" "info $NAME --raw" "version --raw"; do
    # shellcheck disable=SC2086
    set +x
    out=$(wave $invocation 2>&1) || true
    set -x
    not_ok "$invocation output has no wave mark"             "$out" "$WAVE_MARK"
    not_escape "$invocation output has no ESC escape sequence"   "$out"
done

# 报错路径同样在内：--raw 是输出约定，出错时也不该混回 emoji。
set +x
out=$(wave doctor --raw --no-such-flag 2>&1 || true) || true
set -x
not_ok "doctor --raw unknown flag error has no wave mark" "$out" "$WAVE_MARK"
set +x
out=$(wave prefix --raw --set 2>&1 || true) || true
set -x
not_ok "prefix --raw error has no wave mark"       "$out" "$WAVE_MARK"
set +x
out=$(wave list --raw --no-such-flag 2>&1 || true) || true
set -x
not_ok "list --raw error has no wave mark"         "$out" "$WAVE_MARK"

set +x
out=$(wave -V --raw 2>&1) || true
set -x
if [[ "$out" == "Summerwave 4.4.0" ]]; then
    pass "-V --raw is the version number without an emoji"
else
    fail "-V --raw output shape is wrong: $out"
fi

# -------------------- install.sh --raw --------------------
#
# 与 `wave install --raw` 同一条规则：不带 wave mark、不带颜色。安装器自己有 180 多处
# wave mark 字符串，所以它是在文件描述符这一层过滤的 —— 这一节钉的就是「一律」。

section "install.sh --raw"

INSTALL_SH="$REPO_DIR/lib/install.sh"

# 版本数据指向一个必然失败的地址，干跑会回落到占位版本号 —— 于是不联网。
install_dry() {
    local root
    set +x
    root=$(mktemp -d "$WORK/inst.XXXXXX")
    set -x
    MACWAVE_TEST="$root" \
        SUMMERWAVE_RELEASE_DOMAIN="http://127.0.0.1:1" \
        /bin/bash "$INSTALL_SH" --dry-run "$@" 2>&1
}

set +x
out=$(install_dry) || true
set -x
ok     "without --raw it has the wave mark (control)"    "$out" "$WAVE_MARK"

set +x
out=$(install_dry --raw) || true
set -x
not_ok "install.sh --raw output has no wave mark"          "$out" "$WAVE_MARK"
not_escape "install.sh --raw output has no ESC escape sequence" "$out"
ok     "install.sh --raw still runs the flow (has a Dry run line)" "$out" "Dry run"
not_ok "install.sh --raw removes the WAVE art"        "$out" "$BLOCK_MARK"
set +x
dry_plain=$(install_dry) || true
set -x
ok     "control: without --raw the art is present"                "$dry_plain" "$BLOCK_MARK"
not_ok "install.sh --raw also removes the ending decoration (~~~ / poem)" "$out" "tide rises"
ok     "control: without --raw that poem is present"                "$dry_plain" "tide rises"

set +x
out=$(/bin/bash "$INSTALL_SH" --help --raw 2>&1) || true
set -x
not_ok "--help --raw also has no wave mark"          "$out" "$WAVE_MARK"
not_escape "--help --raw also has no ESC escape sequence" "$out"
ok     "--help --raw lists --raw"        "$out" "--raw"

# 下载进度：从 install.sh 里把 mw_download 抠出来单测（与 selfupdate_test 抽
# mw_seconds 同一手法）。镜像里那个产物是真的文件，所以走的是真实 curl。
set +x
out=$(/bin/bash -c '
mw_raw() { return 0; }
CURL_CACERT=""
eval "$(sed -n "/^mw_download()/,/^}/p" "$1")"
mw_download "$2" "$3" 30
' _ "$INSTALL_SH" "http://127.0.0.1:$PORT/$NAME/${NAME}@1.0.${BOTTLE_TAG}.tar.bz2" "$WORK/bar.out" 2>&1) || true
set -x
if printf '%s' "$out" | grep -qE '^#{10}  [0-9]+$'; then
    pass "mw_download --raw ticks are ten hashes plus a byte count"
else
    fail "mw_download --raw tick shape is wrong: $out"
fi
not_escape "mw_download ticks carry no ESC" "$out"

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All --raw tests passed"
