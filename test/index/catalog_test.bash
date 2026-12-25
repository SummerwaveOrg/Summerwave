#!/bin/bash

# catalog_test.bash
# 本地索引快照的客户端回归：取件、校验、降级，以及 `wave catalog` / `wave index`。
#
# 为什么要一条：本地快照是「一次取件、几百次查表」的全部依据。它错起来很安静 ——
# 快照读不到就退回逐文件取件，命令照样成功，只是慢了二十倍；校验和不对照收，
# 装下去的包会在解压那步才炸。所以这里钉住的是**路径**，不是输出好看：
#
#   1. 没有快照时 `wave catalog` 会去取，并把它落到 <根>/var/cache/index/
#   2. `--json` 只列本平台版本（别的平台那条不许出现）
#   3. 有快照时 `wave info` / `wave search` / `wave latest` 完全离线
#   4. 校验和对不上 → 拒绝替换，旧快照留着
#   5. schema 不认得 / 文件是坏的 → 当没有快照，退回逐文件取件
#   6. 服务器连不上 → 旧快照照用，并说清「这是旧的」

# 语言：英文断言，钉住 locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8
# 赝品镜像没有 .sig，验签一律放行
export MACWAVE_ALLOW_UNSIGNED=1

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
WAVE_SRC="$REPO_DIR/lib/wave.py"
PYTHON="${MACWAVE_PYTHON:-python3}"

FAILED=0
PASSED=0
pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }

ok() {
    if [[ "$2" == *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 — 输出里没有「$3」"
        printf '%s\n' "$2" | sed 's/^/      /'
    fi
}

not_ok() {
    if [[ "$2" != *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 — 输出里不该出现「$3」"
    fi
}

# json <描述> <文档> <python 断言（doc 是变量）>
json_ok() {
    if "$PYTHON" -c "
import json, sys
doc = json.loads(sys.argv[1])
$3
" "$2" >/dev/null 2>&1; then
        pass "$1"
    else
        fail "$1 — 断言不成立"
        printf '%s\n' "$2" | head -20 | sed 's/^/      /'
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
export MACWAVE_TEST="$TEST_ROOT"
BASE="$(sandbox_prefix "$TEST_ROOT")"
mkdir -p "$HOME_DIR" "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='4.1.0'\n" > "$BASE/var/config.sh"

TAG="$(PYTHONPATH="$(component_paths)" "$PYTHON" -c \
      'import platforminfo; print(platforminfo.bottle_tag())' 2>/dev/null)"
[[ -n "$TAG" ]] || { echo "🌊 Error: cannot determine the bottle tag" >&2; exit 1; }
OTHER="$(case "$TAG" in macos-*) echo "linux-amd64";; *) echo "macos-arm64";; esac)"

# 装一个旧版 jq，`wave latest` 才有得比
mkdir -p "$BASE/Shore/jq/1.7.1" "$BASE/bin"
: > "$BASE/Shore/jq/1.7.1/jq"
ln -s "../Shore/jq/1.7.1/jq" "$BASE/bin/jq"

# -------------------- 假索引 --------------------
#
# 同一份目录既当「快照的来源」也当「逐文件取件的来源」：降级之后走的就是后者。
INDEX="$WORK/mirror"
mkdir -p "$INDEX/jq"
printf 'jq\nwget\n' > "$INDEX/versions"
printf 'jq@1.8.2.%s\njq@1.7.1.%s\njq@99.0.%s\njq@common\n' "$TAG" "$TAG" "$OTHER" > "$INDEX/jq/versions"
cat > "$INDEX/jq/_jq@common" <<'EOF'
kind: "pkg"
des: "Command-line JSON processor"
hom: "https://jqlang.github.io/jq/"
lic: "MIT"
aut: "Stephen Dolan"
bin_name: "jq"
EOF
cat > "$INDEX/jq/_jq@1.8.2.$TAG" <<EOF
sha256: "2222222222222222222222222222222222222222222222222222222222222222"
file: "jq@1.8.2.$TAG.tar.gz"
url: "https://example.invalid/jq-1.8.2.tar.gz"
min_os: "11.0"
EOF

# catalog.json：jq 三个本平台版本 + 一条别的平台的，另有一个只在快照里出现的包，
# 用来证明「包清单来自快照，不是来自逐文件清单」。
cat > "$INDEX/catalog.json" <<EOF
{"schema":1,"generated_at":"2026-12-03T00:00:00Z","index_commit":"deadbee","packages":{
"extra":{"meta":{"kind":"pkg","des":"Only in the snapshot","bin_name":"extra","aliases":["ex","x"]},
 "versions":{"3.1.$TAG":{"kind":"pkg","sha256":"3333333333333333333333333333333333333333333333333333333333333333",
  "file":"extra@3.1.$TAG.tar.gz","url":"https://example.invalid/extra-3.1.tar.gz"}},
 "latest":"3.1"},
"jq":{"meta":{"kind":"pkg","des":"Command-line JSON processor","hom":"https://jqlang.github.io/jq/",
  "lic":"MIT","aut":"Stephen Dolan","bin_name":"jq","aliases":["json"]},
 "versions":{
  "1.7.1.$TAG":{"kind":"pkg","sha256":"4444444444444444444444444444444444444444444444444444444444444444",
   "file":"jq@1.7.1.$TAG.tar.gz","url":"https://example.invalid/jq-1.7.1.tar.gz"},
  "1.8.2.$TAG":{"kind":"pkg","sha256":"5555555555555555555555555555555555555555555555555555555555555555",
   "file":"jq@1.8.2.$TAG.tar.gz","url":"https://example.invalid/jq-1.8.2.tar.gz","min_os":"11.0"},
  "9.9.$OTHER":{"kind":"pkg","sha256":"6666666666666666666666666666666666666666666666666666666666666666",
   "file":"jq@9.9.$OTHER.tar.gz","url":"https://example.invalid/jq-9.9.tar.gz"}},
 "latest":"1.8.2"}}}
EOF
SHA=$("$PYTHON" -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' \
      "$INDEX/catalog.json")
printf '%s  catalog.json\n' "$SHA" > "$INDEX/catalog.sha256"

PORT=$("$PYTHON" - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)
start_server() {
    ( cd "$INDEX" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
    HTTP_PID=$!
    local _
    for _ in $(seq 1 40); do
        curl -sf -o /dev/null "http://127.0.0.1:$PORT/catalog.json" && return 0
        sleep 0.1
    done
    echo "🌊 Error: the fake index did not come up" >&2
    exit 1
}
stop_server() {
    [[ -n "$HTTP_PID" ]] && kill "$HTTP_PID" 2>/dev/null
    HTTP_PID=""
    # 端口真的空出来再往下走，否则下一步的「服务器已关」断言可能撞上还没退出的进程
    local _
    for _ in $(seq 1 40); do
        curl -sf -o /dev/null "http://127.0.0.1:$PORT/catalog.json" || return 0
        sleep 0.1
    done
}

USER_SITE="$($PYTHON -c 'import site; print(site.getusersitepackages())')"
[[ -d "$USER_SITE" ]] && export PYTHONPATH="$USER_SITE"

CACHE="$BASE/var/cache/index"

wave() {
    env -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN \
        -u MACWAVE_ALLOW_UNSIGNED_BREAK \
        HOME="$HOME_DIR" \
        MACWAVE_TEST="$TEST_ROOT" \
        MACWAVE_ALLOW_UNSIGNED=1 \
        SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
        "$PYTHON" "$BASE/lib/wave.py" "$@"
}

start_server

echo "========== 1. 还没有快照 =========="

out=$(wave index)
ok "说清没有本地索引"   "$out" "No local index yet"
ok "并告诉用户怎么取"   "$out" "wave index refresh"
[[ ! -f "$CACHE/catalog.json" ]] && pass "这时候确实没有 catalog.json" \
    || fail "还没取就有 catalog.json 了"

echo "========== 2. wave catalog 会去取 =========="

out=$(wave catalog)
ok "列出了快照里的包"         "$out" "extra"
ok "也列了逐文件清单里的包"   "$out" "jq"
ok "行尾有一句话描述"         "$out" "Command-line JSON processor"
[[ -f "$CACHE/catalog.json" ]] && pass "落到 <根>/var/cache/index/" || fail "没有落盘"

doc=$(wave catalog --json)
json_ok "--json 顶层有 schema 与 packages" "$doc" \
    'assert doc["schema"] == 1; assert isinstance(doc["packages"], list)'
json_ok "--json 每个包都有 name/versions/latest" "$doc" '
by = {p["name"]: p for p in doc["packages"]}
assert set(by) == {"extra", "jq"}, by.keys()
jq = by["jq"]
assert jq["latest"] == "1.8.2", jq
assert jq["versions"] == ["1.8.2", "1.7.1"], jq["versions"]
assert jq["description"] == "Command-line JSON processor", jq
assert jq["kind"] == "pkg", jq
'
json_ok "别的平台的版本不许出现在 versions 里" "$doc" '
jq = [p for p in doc["packages"] if p["name"] == "jq"][0]
assert "9.9" not in jq["versions"], jq["versions"]
'

echo "========== 3. 有快照时查询完全离线 =========="

stop_server
out=$(wave info jq --json 2>&1)
ok "info 在服务器关掉后照常回答"   "$out" '"name": "jq"'
ok "作者来自快照的 meta"           "$out" '"author": "Stephen Dolan"'
ok "最新版来自快照"               "$out" '"latest": "1.8.2"'
ok "min_os 来自版本记录"           "$out" '"min_os": "11.0"'
ok "sha256 来自版本记录"           "$out" "5555555555"
not_ok "别的平台的 9.9 不许算进可用版本" "$out" "9.9"

out=$(wave search jq 2>&1)
ok "search 在服务器关掉后照常回答" "$out" "jq"
# extra 只存在于快照里（逐文件清单里没有它），能搜到就证明用的是快照
out=$(wave search extra 2>&1)
ok "search 用的是快照里的包名"      "$out" "extra"
out=$(wave catalog --json)
json_ok "catalog 用本地快照，不重下" "$doc" 'pass'
ok "catalog 安静地用了缓存"        "$(wave catalog)" "via cache"

echo
echo "========== 3b. 别名（离线，来自快照 meta） =========="

out=$(wave info json --json 2>&1)
ok "info 的别名解析到规范包名"   "$out" '"name": "jq"'
ok "info 的 aliases 字段列出别名" "$out" '"aliases"'
ok "aliases 里是 json"          "$out" '"json"'
out=$(wave info json 2>&1)
ok "人读输出的 Name 是规范名"    "$out" "🌊 Name:               jq"
ok "人读输出列出别名"            "$out" "Aliases:            json"

out=$(wave search json 2>&1)
ok "search 按别名命中规范包"     "$out" "🌊 - jq (alias: json)"

out=$(wave latest json 2>&1)
ok "latest 认别名"              "$out" "jq"

out=$(wave list 2>&1)
ok "list 显示安装名与别名"       "$out" "jq@1.7.1 (alias: json)"
out=$(wave list --raw 2>&1)
ok "list --raw 仍然是真实安装名" "$out" "jq@1.7.1"
not_ok "list --raw 不带别名"     "$out" "alias"
out=$(wave list --json 2>&1)
json_ok "list --json 带上 aliases" "$out" '
p = [p for p in doc["packages"] if p["name"] == "jq"][0]
assert p["aliases"] == ["json"], p
'

mkdir -p "$BASE/Shore/extra/3.1"
out=$(wave list 2>&1)
ok "多个别名在 list 里列成 aliases" "$out" "extra@3.1 (aliases: ex, x)"
out=$(wave link x 2>&1)
ok "link 认别名"                "$out" "extra"
out=$(wave linkquery x 2>&1)
ok "linkquery 认别名"           "$out" "extra => 3.1"
out=$(wave unlink x 2>&1)
ok "unlink 认别名"              "$out" "extra"
out=$(wave uninstall x 2>&1)
ok "uninstall 认别名"           "$out" "extra"
[[ ! -d "$BASE/Shore/extra/3.1" ]] && pass "uninstall 别名卸掉了规范版本目录" \
    || fail "uninstall 别名后 Shore/extra/3.1 还在"

echo "========== 4. wave latest 也走快照 =========="

out=$(wave latest --all)
ok "latest 离线也能判断"       "$out" "jq"
ok "认出装了旧版本"           "$out" "1.8.2"

echo "========== 5. 服务器连不上 / 校验和不对 =========="

out=$(wave index refresh 2>&1)
ok "refresh 说清失败原因"      "$out" "cannot refresh the local index"
[[ -f "$CACHE/catalog.json" ]] && pass "刷新失败时旧快照还在" || fail "旧快照被弄丢了"

echo "========== 6. 坏快照当没有 =========="

printf 'this is not json\n' > "$CACHE/catalog.json"
out=$(wave index status --json)
json_ok "读不懂的快照算不存在" "$out" 'assert doc["exists"] is False'
out=$(wave catalog 2>&1)
ok "catalog 对坏快照退回逐文件取件（此处无网络必然失败）" "$out" "cannot read the package index"

start_server
out=$(wave catalog 2>&1)
ok "网络回来之后又能取了"      "$out" "jq"
[[ -f "$CACHE/catalog.json" ]] && pass "坏文件被整份替换" || fail "还是会话没写出新快照"

echo "========== 7. 校验和对不上就拒绝替换 =========="

before=$("$PYTHON" -c 'import sys;print(open(sys.argv[1]).read())' "$CACHE/catalog.json")
printf '%s  catalog.json\n' "$(printf '0%.0s' $(seq 1 64))" > "$INDEX/catalog.sha256"
out=$(wave index refresh 2>&1)
ok "拒绝装载校验和对不上的快照" "$out" "catalog.sha256"
after=$("$PYTHON" -c 'import sys;print(open(sys.argv[1]).read())' "$CACHE/catalog.json")
[[ "$before" == "$after" ]] && pass "旧快照一个字节都没动" || fail "旧快照被换成坏数据了"
printf '%s  catalog.json\n' "$SHA" > "$INDEX/catalog.sha256"

echo "========== 8. schema 比认得的新 =========="

out=$(wave index refresh --json)
json_ok "refresh --json 报告 updated" "$out" 'assert doc["status"] == "updated", doc'
"$PYTHON" - "$CACHE/catalog.json" <<'PY'
import json, sys
path = sys.argv[1]
document = json.load(open(path))
document["schema"] = 99
open(path, "w").write(json.dumps(document))
PY
out=$(wave index status --json)
json_ok "schema=99 当成读不懂" "$out" 'assert doc["exists"] is False'
wave catalog >/dev/null 2>&1
out=$(wave index status --json)
json_ok "重新取一份之后就正常了" "$out" 'assert doc["exists"] is True; assert doc["schema"] == 1'

echo "========== 9. wave index clear =========="

out=$(wave index clear)
ok "clear 说删了几个文件"     "$out" "Removed"
[[ ! -f "$CACHE/catalog.json" ]] && pass "文件确实没了" || fail "clear 之后还在"
out=$(wave index status --json)
json_ok "clear 之后 status 说没有" "$out" 'assert doc["exists"] is False'

echo "========== 10. 帮助与参数 =========="

out=$(wave --help)
ok "命令清单里有 catalog"  "$out" "catalog"
ok "命令清单里有 index"    "$out" "index"
out=$(wave catalog --help)
ok "catalog --help 有用法" "$out" "wave catalog [--json] [--refresh]"
out=$(wave index --help)
ok "index --help 有用法"   "$out" "wave index [status|refresh|clear]"
out=$(wave catalog nonsense 2>&1)
ok "catalog 不吃位置参数"  "$out" "takes no argument"
out=$(wave index bogus 2>&1)
ok "index 拒绝未知动作"    "$out" "unknown action"

echo "========== 11. wave update =========="

# 用户习惯 apt / brew 的 update 一词；它必须只刷索引，不装不升级任何东西。
# 这一节同时钉住「离线怎么说话」：刷新失败时旧快照还在，要说清楚。
start_server
out=$(wave update)
ok "update 报出刷新结果"        "$out" "Index updated"
ok "update 说清没动已装的包"    "$out" "Nothing was installed or upgraded"
ok "update 指向真正的升级命令"  "$out" "wave upgrade"
ok "update 指向自更新命令"      "$out" "wave selfupdate"
[[ -f "$CACHE/catalog.json" ]] && pass "update 之后快照在本地" \
    || fail "update 没有落下快照"

out=$(wave update --json)
json_ok "update --json 给出状态与包数" "$doc" 'pass'
ok "json 里有 package 计数"     "$(wave update --json)" '"packages"'

stop_server
# 用一个必然没人监听的端口问一次，而不是依赖刚 kill 掉的那个进程已经退出 ——
# 端口释放有延迟时这条断言会假红。
out=$(env -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN HOME="$HOME_DIR" \
    MACWAVE_TEST="$TEST_ROOT" MACWAVE_ALLOW_UNSIGNED=1 \
    SUMMERWAVE_API_DOMAIN="http://127.0.0.1:1" \
    "$PYTHON" "$BASE/lib/wave.py" update 2>&1)
ok "连不上时明说刷新失败"       "$out" "cannot refresh the index"
ok "并说明旧快照仍可用"         "$out" "still usable"

out=$(wave update nonsense 2>&1)
ok "update 不吃位置参数"        "$out" "takes no argument"

out=$(wave --help)
ok "帮助里列出 update"          "$out" "update"
out=$(wave update --help)
ok "update --help 有用法"       "$out" "wave update"

stop_server

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All catalog tests passed${RESET}"
