#!/bin/bash

# latest_test.bash
# `wave latest` 的回归：三种比较结果、未安装、包名打错、清单缺失、
# --all 的汇总、链接指向旧版本时的附注，以及参数校验。
#
# 全程离线：假索引起在 localhost，假安装目录用临时 HOME，
# 不碰真实安装、不发外网请求、不下载任何产物。

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.bash
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
WAVE_SRC="$REPO_DIR/lib/wave.py"

if [[ ! -f "$WAVE_SRC" ]]; then
    echo -e "${RED_BOLD}🌊 Error: wave.py not found at $WAVE_SRC${RESET}"
    exit 1
fi

FAILED=0
PASSED=0

pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }

# ok <描述> <输出> <应包含的片段>
ok() {
    if [[ "$2" == *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 — 输出里没有「$3」"
        printf '%s\n' "$2" | sed 's/^/      /'
    fi
}

# not_ok <描述> <输出> <不该出现的片段>
not_ok() {
    if [[ "$2" != *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 — 输出里不该出现「$3」"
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
TEST_ROOT="$WORK/root"

# 安装根写死成 /opt/macwave，MACWAVE_TEST 把它映射进测试根。
export MACWAVE_TEST="$TEST_ROOT"
BASE="$(sandbox_prefix "$TEST_ROOT")"
mkdir -p "$HOME_DIR" "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='4.1.0'\n" > "$BASE/var/config.sh"

ARCH=$(python3 -c 'import platform; m=platform.machine().lower(); print("arm64" if m in ("arm64","aarch64") else "amd64")')

# 装三个包：jq 旧（有新版）、bat 最新、tree 本地比索引新
for spec in "jq@1.7.1" "bat@0.26.1" "tree@2.2.1"; do
    mkdir -p "$BASE/Shore/${spec%@*}/${spec##*@}"
    : > "$BASE/Shore/${spec%@*}/${spec##*@}/${spec%@*}"
done
mkdir -p "$BASE/bin"
ln -s "../Shore/jq/1.7.1/jq"     "$BASE/bin/jq"
ln -s "../Shore/bat/0.26.1/bat"  "$BASE/bin/bat"
ln -s "../Shore/tree/2.2.1/tree" "$BASE/bin/tree"

# -------------------- 假索引 --------------------
#
# wget 故意写了名字、不给版本清单 —— 用来区分「索引里没这个名字」
# 和「有名字但没出清单」这两种完全不同的故障。

MIRROR="$WORK/mirror"
INDEX="$MIRROR"
mkdir -p "$INDEX"/{jq,bat,tree}
printf 'bat\njq\ntree\nwget\n' > "$INDEX/versions"
# 记录名带平台标签（`<版本>.<os>-<arch>`），这是镜像上 `versions` 的真实形状。
# 以前这里写成裸版本号 `jq@1.8.2`，于是 `lib/latest.py` 少了一道平台过滤也照样绿 ——
# 而真机上是 `26.06 → 26.06.linux-amd64 可更新` 这种假更新。
TAG="$(PYTHONPATH="$REPO_DIR/lib:$REPO_DIR/config:$REPO_DIR/pkg:$REPO_DIR/net:$REPO_DIR/surfboard" \
       python3 -c 'import platforminfo; print(platforminfo.bottle_tag())' 2>/dev/null)"
[[ -n "$TAG" ]] || { echo "🌊 Error: cannot determine the bottle tag" >&2; exit 1; }
printf 'jq@1.8.2.%s\njq@1.7.1.%s\njq@99.0.linux-amd64\njq@common\n' "$TAG" "$TAG" > "$INDEX/jq/versions"
printf 'bat@0.26.1.%s\nbat@common\n'  "$TAG" > "$INDEX/bat/versions"
printf 'tree@2.1.0.%s\ntree@common\n' "$TAG" > "$INDEX/tree/versions"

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

USER_SITE=$(python3 -c 'import site; print(site.getusersitepackages())')
[[ -d "$USER_SITE" ]] && export PYTHONPATH="$USER_SITE"

wave() {
    env -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN \
        HOME="$HOME_DIR" \
        MACWAVE_TEST="$TEST_ROOT" \
        SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
        python3 "$BASE/lib/wave.py" "$@"
}

# 诊断：CI 上出现过「索引读得到、已装包却一个都不认」，本地复现不出。
# 这里把关键路径打出来，失败时日志能直接看出差在哪一步。
echo "---------- 环境 ----------"
echo "HOME       = $HOME_DIR"
echo "BASE       = $BASE"
echo "ARCH       = $ARCH"
echo "索引端口   = $PORT"
echo -n "PREFIX 解析 = "
HOME="$HOME_DIR" SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
  python3 -c "
import os, sys
sys.path[:0] = ['$BASE/' + name for name in os.environ['MACWAVE_COMPONENT_NAMES'].split()]
from configpaths import load_prefix
print(load_prefix())
" 2>&1 | tail -1
echo -n "bin/ 内容     = "
ls "$BASE/bin" 2>/dev/null | tr '\n' ' '
echo
echo "--------------------------"
echo

echo "========== 1. 三种比较结果 =========="

if printf '%s' "$(wave latest jq)" | grep -q "99.0"; then
    fail "别的平台的版本被当成新版了（假更新）"
else
    pass "别的平台的版本不算新版（只认本机平台标签）"
fi

out=$(wave latest jq)
ok "有新版：给出当前版本"   "$out" "1.7.1"
ok "有新版：给出远端最新"   "$out" "1.8.2"
ok "有新版：状态一眼可见"   "$out" "update available"
ok "有新版：用 → 指向新版"  "$out" "→ 1.8.2"

out=$(wave latest bat)
ok "已最新：两个版本都给出"   "$out" "0.26.1"
ok "已最新：状态是 up to date" "$out" "up to date"

out=$(wave latest tree)
ok "本地更新：状态是 local is newer" "$out" "local is newer"
ok "本地更新：用 ← 指向索引里那份"  "$out" "← 2.1.0"

echo
echo "========== 2. 未安装 =========="

out=$(wave latest wget 2>&1)
ok "名字在索引里但没清单：指到镜像的清单" "$out" "no version list"

echo
echo "========== 3. 查不到时怎么说 =========="

out=$(wave latest treee 2>&1)
ok "拼错了就猜一个"        "$out" 'did you mean `tree`?'
not_ok "不把自己当建议"    "$out" 'did you mean `treee`'

if [[ -n "$out" ]]; then
    wave latest treee >/dev/null 2>&1
    if [[ $? -eq 1 ]]; then pass "查不到时退出码 1"; else fail "查不到时退出码应当为 1"; fi
fi

out=$(wave latest wget 2>&1)
not_ok "缺清单不是拼写问题，不乱猜" "$out" "did you mean"

echo
echo "========== 4. --all =========="

out=$(wave latest --all)
ok "--all 列出全部已装包"   "$out" "bat"
ok "--all 也包含 jq"        "$out" "jq"
ok "--all 汇总有更新的数量" "$out" "1 of 3 package(s) have an update"
ok "--all 指向下一步命令"   "$out" "wave upgrade <name>"

out=$(wave latest -a)
ok "-a 是 --all 的短形式" "$out" "1 of 3 package(s) have an update"

# 这个用例要一个「什么都没装」的根，必须与主沙箱分开：MACWAVE_TEST 是全局导出的，
# 沿用主沙箱的测试根就会读到主沙箱那棵树，三条包记录全被认成已安装。
EMPTY_BASE="$(sandbox_prefix "$WORK/empty/root")"
mkdir -p "$WORK/empty/home" "$EMPTY_BASE/var"
copy_components "$EMPTY_BASE/"
printf "MACWAVE_VERSION='4.1.0'\n" > "$EMPTY_BASE/var/config.sh"
out=$(env HOME="$WORK/empty/home" MACWAVE_TEST="$WORK/empty/root" \
      SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
      PYTHONPATH="$USER_SITE" python3 "$EMPTY_BASE/lib/wave.py" latest --all 2>&1)
ok "--all 在没装任何包时说清楚" "$out" "No packages installed yet"

echo
echo "========== 5. 链接指向旧版本时的附注 =========="

mkdir -p "$BASE/Shore/jq/1.8.2" && : > "$BASE/Shore/jq/1.8.2/jq"
out=$(env HOME="$HOME_DIR" SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
      PYTHONPATH="$USER_SITE" python3 "$BASE/lib/wave.py" latest jq 2>&1)
ok "已装新版：状态是 up to date" "$out" "up to date"
ok "但仍附注真正在跑的旧版本"     "$out" "(linked: 1.7.1)"
rm -rf "$BASE/Shore/jq/1.8.2"

echo
echo "========== 6. 参数校验 =========="

out=$(wave latest 2>&1)
ok "缺包名"                "$out" "Missing package name"
ok "缺包名时给出两种用法"  "$out" "wave latest --all"

out=$(wave latest jq@1.7.1 2>&1)
ok "拒绝带版本号并给出改法" "$out" "wave latest jq"

out=$(wave latest -z jq 2>&1)
ok "未知旗标点名是哪条命令" "$out" "illegal option -z for \`wave latest\`"

out=$(wave latest -a --max-time=bogus)
ok "--max-time 值非法时报错" "$out" "cannot parse --max-time"

echo
echo "========== 7. 帮助里能看到这条命令 =========="

out=$(wave --help)
ok "命令清单里有 latest"  "$out" "latest"
ok "说明写清了用途"        "$out" "newer version available"

out=$(wave latest --help)
ok "latest --help 有用法" "$out" "wave latest <package> | wave latest --all"
ok "latest --help 列出 -a" "$out" "-a, --all"

echo "========== 8. --json =========="

# 夹具里：jq 已装 1.7.1、索引 1.8.2（有新版）；bat 两边都是 0.26.1；
# tree 已装 2.2.1、索引 2.1.0（本地更新）。
doc=$(wave latest --all --json)
python3 -c "
import json,sys
rows = json.loads(sys.argv[1])
by = {r['name']: r for r in rows}
assert set(by) == {'jq', 'bat', 'tree'}, by
assert by['jq']['status'] == 'update-available', by['jq']
assert by['jq']['installed'] == '1.7.1' and by['jq']['latest'] == '1.8.2', by['jq']
assert by['bat']['status'] == 'up-to-date', by['bat']
assert by['tree']['status'] == 'local-is-newer', by['tree']
print('OK')
" "$doc" >/dev/null 2>&1 \
    && pass "--all --json 的三行状态与字段都对" \
    || fail "--all --json 结构不对：$doc"

echo "========== 9. outdated =========="

out=$(wave outdated)
ok "只列有新版的那个"     "$out" "jq"
if printf '%s' "$out" | grep -q "up to date"; then
    fail "outdated 把 up-to-date 的行也列出来了"
else
    pass "outdated 滤掉了已最新的行"
fi

doc=$(wave outdated --json)
python3 -c "
import json,sys
rows = json.loads(sys.argv[1])
assert [r['name'] for r in rows] == ['jq'], rows
assert rows[0]['status'] == 'update-available', rows[0]
print('OK')
" "$doc" >/dev/null 2>&1 \
    && pass "outdated --json 只有一条 update-available" \
    || fail "outdated --json 不对：$doc"

# 全部最新时要给明确的空数组，而不是沉默 —— GUI 靠它区分「没事」和「没跑」
printf 'jq@1.7.1.%s\n' "$TAG" > "$INDEX/jq/versions"
doc=$(wave outdated --json)
if [[ "$(printf '%s' "$doc" | tr -d '[:space:]')" == "[]" ]]; then
    pass "没有可更新的时候输出空数组"
else
    fail "没有可更新时输出不是 []：$doc"
fi
out=$(wave outdated)
ok "文字模式下也说清「都是最新」" "$out" "Everything is up to date"

out=$(wave outdated --help)
ok "outdated --help 有用法"      "$out" "wave outdated [--json] [--all]"
ok "outdated --help 说明状态取值" "$out" "update-available"

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All latest tests passed${RESET}"
