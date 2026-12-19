#!/bin/bash

# alias_test.sh
# 包别名（`aliases` 字段 / `ALIASES.toml` / `catalog.json` 的 `meta.aliases`）
# 的客户端端到端回归。
#
# 钉住这些行为：
#   1. 没有 catalog 快照时走索引根的 ALIASES.toml；有快照时走 meta.aliases；
#   2. `wave install <别名>` 装到规范包名下（Shore/<包名>/），链接也是规范名，
#      不会多出 `Shore/<别名>` 或 `bin/<别名>`；
#   3. 一个包多个别名、别名大小写不敏感、真实包名优先于别名；
#   4. `list` 显示安装名与别名（人类输出 / --json），`--raw` 保持真实安装名；
#   5. `info` / `search` / `latest` / `upgrade` / `reinstall` / `uninstall` /
#      `link` / `unlink` / `linkquery` 都能用别名；
#   6. 坏的 ALIASES.toml 只当「没有别名」，不让命令崩。
#
# 全程离线：本地 127.0.0.1 假索引 + 假产物，安装目录是 MACWAVE_TEST 临时根。

# 语言：英文断言，钉住 locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
PYTHON=${PYTHON:-python3}

case "$(uname -m)" in
    arm64|aarch64) ARCH=arm64 ;;
    *) ARCH=amd64 ;;
esac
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
PORT=$((20000 + RANDOM % 1000))
SERVER_PID=""
cleanup() {
    [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

MIRROR="$WORK/mirror"
ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"

mkdir -p "$MIRROR/infosource" "$MIRROR/bottle" "$BASE/var"
copy_components "$BASE/" >/dev/null
printf "MACWAVE_VERSION='4.5.0'\n" > "$BASE/var/config.sh"

# make_pkg <包名> <版本> [别名...]
make_pkg() {
    local name="$1" version="$2" dir
    shift 2
    local aliases=("$@")
    dir="$WORK/src-$name-$version"
    mkdir -p "$dir" "$MIRROR/bottle/$name" "$MIRROR/infosource/$name"
    printf '#!/bin/sh\necho "%s %s"\n' "$name" "$version" > "$dir/$name"
    chmod 755 "$dir/$name"
    tar cjf "$MIRROR/bottle/$name/$name@$version.$BOTTLE_TAG.tar.bz2" -C "$dir" "$name"

    local sha
    sha=$("$PYTHON" -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' \
        "$MIRROR/bottle/$name/$name@$version.$BOTTLE_TAG.tar.bz2")
    cat > "$MIRROR/infosource/$name/_$name@common" <<EOF
bin_name: "$name"
des: "alias probe $name"
hom: "https://example.invalid/$name"
lic: "MIT"
aut: "probe"
EOF
    if [ "${#aliases[@]}" -gt 0 ]; then
        local first=1
        for alias in "${aliases[@]}"; do
            if [ "$first" -eq 1 ]; then
                printf 'aliases: "%s"\n' "$alias" >> "$MIRROR/infosource/$name/_$name@common"
                first=0
            else
                printf '         "%s"\n' "$alias" >> "$MIRROR/infosource/$name/_$name@common"
            fi
        done
    fi
    cat > "$MIRROR/infosource/$name/_$name@$version.$BOTTLE_TAG" <<EOF
sha256: "$sha"
file: "${name}@$version.$BOTTLE_TAG.tar.bz2"
url: "http://127.0.0.1:$PORT/bottle/$name/$name%40$version.$BOTTLE_TAG.tar.bz2"
min_os: "12.0"
EOF
}

echo "========== 0. 造本地索引（别名 + 多版本 + 撞名） =========="
make_pkg rg 1.0 ripgrep rgi
make_pkg aria2c 1.0 aria2
make_pkg aria2c 2.0 aria2
make_pkg jq 1.0
# 这个包的别名故意和真实包名 jq 撞车：解析必须让真实包名优先
make_pkg other 1.0 jq

"$PYTHON" "$REPO_DIR/scripts/build_versions_index.py" \
    --infosource "$MIRROR/infosource" --mirror "$MIRROR" >/dev/null 2>&1

if [ -f "$MIRROR/infosource/ALIASES.toml" ] \
   && grep -q '^ripgrep = "rg"$' "$MIRROR/infosource/ALIASES.toml" \
   && grep -q '^aria2 = "aria2c"$' "$MIRROR/infosource/ALIASES.toml"; then
    pass "生成端把别名写进 ALIASES.toml"
else
    fail "ALIASES.toml 生成不对：$(cat "$MIRROR/infosource/ALIASES.toml" 2>&1)"
fi
if grep -q '^jq = "other"$' "$MIRROR/infosource/ALIASES.toml"; then
    fail "生成端不应该写出与真实包名撞车的别名 jq = other"
else
    pass "生成端跳过与真实包名撞车的别名"
fi

(cd "$MIRROR" && exec "$PYTHON" -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) &
SERVER_PID=$!
sleep 1
if curl -s -o /dev/null -w '%{http_code}' \
        "http://127.0.0.1:$PORT/infosource/ALIASES.toml" | grep -q 200; then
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
echo "========== 1. 无 catalog 快照：走 ALIASES.toml 安装 =========="
OUT=$(run_wave install aria2 2>&1); RC=$?
if [ "$RC" -eq 0 ]; then
    pass "wave install aria2 解析到 aria2c 并安装"
else
    fail "别名安装失败（rc=${RC}）：$(printf '%s' "$OUT" | tail -4)"
fi
if [ -d "$BASE/Shore/aria2c/2.0" ] && [ -L "$BASE/bin/aria2c" ]; then
    pass "装到规范目录 Shore/aria2c/2.0（最高版），链接是 bin/aria2c"
else
    fail "规范目录或链接不对：$(ls "$BASE/Shore" 2>&1)"
fi
if [ -e "$BASE/Shore/aria2" ] || [ -e "$BASE/bin/aria2" ]; then
    fail "别名不应该产生第二个目录或命令"
else
    pass "不生成 Shore/aria2 / bin/aria2（别名不是命令）"
fi

OUT=$(run_wave install "ripgrep@1.0" 2>&1); RC=$?
if [ "$RC" -eq 0 ] && [ -d "$BASE/Shore/rg/1.0" ]; then
    pass "别名 + @版本 写法可用（ripgrep@1.0 → rg@1.0）"
else
    fail "别名带版本失败（rc=${RC}）：$(printf '%s' "$OUT" | tail -4)"
fi
if [ -e "$BASE/bin/ripgrep" ] || [ -e "$BASE/bin/rgi" ]; then
    fail "别名不应该在 bin/ 下建命令链接"
else
    pass "多个别名也都不在 bin/ 下建链接"
fi

echo
echo "========== 2. list：显示别名，--raw 保持真实安装名 =========="
LIST_OUT=$(run_wave list 2>&1)
case "$LIST_OUT" in
    *"aria2c@2.0 (alias: aria2)"*) pass "list 显示单别名（alias: aria2）" ;;
    *) fail "list 缺单别名注解：$LIST_OUT" ;;
esac
case "$LIST_OUT" in
    *"rg@1.0 (aliases: rgi, ripgrep)"*) pass "list 显示多别名（aliases 按字母序）" ;;
    *) fail "list 缺多别名注解：$LIST_OUT" ;;
esac

RAW_OUT=$(run_wave list --raw 2>&1)
if printf '%s\n' "$RAW_OUT" | grep -q '^aria2c@2\.0$' \
   && printf '%s\n' "$RAW_OUT" | grep -q '^rg@1\.0$' \
   && ! printf '%s' "$RAW_OUT" | grep -q 'alias\|aria2@'; then
    pass "list --raw 只有真实安装名，不带别名"
else
    fail "list --raw 不对：$RAW_OUT"
fi

JSON_DOC=$(run_wave list --json 2>&1)
JSON_OK=$(OUT_JSON="$JSON_DOC" "$PYTHON" - <<'PY'
import json, os
doc = json.loads(os.environ["OUT_JSON"])
by = {p["name"]: p for p in doc["packages"]}
assert by["aria2c"]["aliases"] == ["aria2"], by["aria2c"]
assert by["rg"]["aliases"] == ["rgi", "ripgrep"], by["rg"]
print("ok")
PY
)
if [ "$JSON_OK" = "ok" ]; then
    pass "list --json 每个包带 aliases 数组"
else
    fail "list --json 的 aliases 不对：$JSON_DOC"
fi

echo
echo "========== 3. 真实包名优先、大小写不敏感 =========="
OUT=$(run_wave install jq 2>&1); RC=$?
if [ "$RC" -eq 0 ] && [ -d "$BASE/Shore/jq/1.0" ] && [ ! -d "$BASE/Shore/other" ]; then
    pass "真实包名 jq 优先于 other 的别名 jq"
else
    fail "撞名解析不对（rc=${RC}）：$(printf '%s' "$OUT" | tail -4)"
fi

# 手写一条与真实包名撞车的别名（模拟过期/手改的 ALIASES）：解析仍让真实包名优先
cp "$MIRROR/infosource/ALIASES.toml" "$WORK/ALIASES.taken"
printf 'jq = "other"\n' >> "$MIRROR/infosource/ALIASES.toml"
rm -f "$BASE/var/cache/index/aliases"
OUT=$(run_wave info jq --json 2>&1)
case "$OUT" in
    *'"name": "jq"'*) pass "手写撞车别名下真实包名仍然优先" ;;
    *) fail "手写撞车别名把真实包名带偏了：$OUT" ;;
esac
cp "$WORK/ALIASES.taken" "$MIRROR/infosource/ALIASES.toml"
rm -f "$BASE/var/cache/index/aliases"

OUT=$(run_wave info RIPGREP --json 2>&1)
case "$OUT" in
    *'"name": "rg"'*) pass "别名大小写不敏感（RIPGREP → rg）" ;;
    *) fail "大写别名没解析：$OUT" ;;
esac

echo
echo "========== 4. 坏的 ALIASES.toml 不崩 =========="
cp "$MIRROR/infosource/ALIASES.toml" "$WORK/ALIASES.bak"
printf 'this is [[[ not toml\n' > "$MIRROR/infosource/ALIASES.toml"
rm -f "$BASE/var/cache/index/aliases"
OUT=$(run_wave install ripgrep 2>&1); RC=$?
if [ "$RC" -ne 0 ] && printf '%s' "$OUT" | grep -q 'no package named'; then
    pass "坏 TOML 当作没有别名：报「索引里没有这个名字」而不是崩溃"
else
    fail "坏 TOML 的处理不对（rc=${RC}）：$(printf '%s' "$OUT" | tail -4)"
fi
if printf '%s' "$OUT" | grep -q 'TOMLDecodeError\|Traceback'; then
    fail "坏 TOML 漏出了解析异常：$OUT"
else
    pass "坏 TOML 不抛 traceback"
fi
cp "$WORK/ALIASES.bak" "$MIRROR/infosource/ALIASES.toml"
rm -f "$BASE/var/cache/index/aliases"

echo
echo "========== 5. 有 catalog 快照：走 meta.aliases =========="
"$PYTHON" "$REPO_DIR/scripts/build_catalog.py" \
    --infosource "$MIRROR/infosource" --mirror "$MIRROR" \
    --out "$MIRROR/infosource/catalog.json" >/dev/null 2>&1
if [ -f "$MIRROR/infosource/catalog.json" ]; then
    pass "生成了 catalog.json 快照"
else
    fail "没有生成 catalog.json"
fi

OUT=$(run_wave info ripgrep --json 2>&1)
case "$OUT" in
    *'"name": "rg"'*) pass "info --json 用快照别名解析到 rg" ;;
    *) fail "info --json 别名不对：$OUT" ;;
esac
case "$OUT" in
    *'"aliases"'*'"ripgrep"'*) pass "info --json 输出 aliases 字段" ;;
    *) fail "info --json 缺 aliases：$OUT" ;;
esac

OUT=$(run_wave info aria2 2>&1)
case "$OUT" in
    *"Name:               aria2c"*) pass "info 人读输出的 Name 是规范名" ;;
    *) fail "info 人读输出不对：$(printf '%s' "$OUT" | head -3)" ;;
esac
case "$OUT" in
    *"Aliases:            aria2"*) pass "info 人读输出列出别名" ;;
    *) fail "info 人读输出缺 Aliases：$(printf '%s' "$OUT" | head -6)" ;;
esac

OUT=$(run_wave search ripgrep 2>&1)
case "$OUT" in
    *"🌊 - rg (alias: ripgrep)"*) pass "search 按别名命中并标注" ;;
    *) fail "search 别名不对：$OUT" ;;
esac

OUT=$(run_wave latest ripgrep 2>&1)
case "$OUT" in
    *rg*) pass "latest 认别名" ;;
    *) fail "latest 别名不对：$OUT" ;;
esac

echo
echo "========== 6. 别名参与升级 / 重装 / 链接 / 卸载 =========="
run_wave uninstall aria2@2.0 >/dev/null 2>&1
OUT=$(run_wave upgrade aria2 2>&1); RC=$?
if [ "$RC" -eq 0 ] && [ -d "$BASE/Shore/aria2c/2.0" ]; then
    pass "upgrade 认别名（aria2 → aria2c 升到 2.0）"
else
    fail "upgrade 别名失败（rc=${RC}）：$(printf '%s' "$OUT" | tail -4)"
fi

OUT=$(run_wave reinstall aria2 2>&1); RC=$?
if [ "$RC" -eq 0 ]; then
    pass "reinstall 认别名"
else
    fail "reinstall 别名失败（rc=${RC}）：$(printf '%s' "$OUT" | tail -4)"
fi

run_wave unlink ripgrep >/dev/null 2>&1
OUT=$(run_wave link ripgrep 2>&1); RC=$?
if [ "$RC" -eq 0 ] && [ -L "$BASE/bin/rg" ]; then
    pass "link 认别名"
else
    fail "link 别名失败（rc=${RC}）：$(printf '%s' "$OUT" | tail -4)"
fi
OUT=$(run_wave linkquery ripgrep 2>&1)
case "$OUT" in
    *"rg => 1.0"*) pass "linkquery 认别名" ;;
    *) fail "linkquery 别名不对：$OUT" ;;
esac

OUT=$(run_wave uninstall aria2 -a 2>&1); RC=$?
if [ "$RC" -eq 0 ] && [ ! -d "$BASE/Shore/aria2c/2.0" ] && [ ! -d "$BASE/Shore/aria2c/1.0" ]; then
    pass "uninstall 认别名（-a 清掉全部版本）"
else
    fail "uninstall 别名失败（rc=${RC}）：$(printf '%s' "$OUT" | tail -4)"
fi

echo
echo "=========================================="
echo "🌊 Passed: $PASSED"
echo "🌊 Failed: $FAILED"
echo "=========================================="

if [ "$FAILED" -eq 0 ]; then
    echo "🌊 All alias checks passed"
    exit 0
else
    echo "🌊 alias checks failed"
    exit 1
fi
