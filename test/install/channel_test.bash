#!/bin/bash

# channel_test.bash
# 两条流的隔离：装的是 preview 就跟着**预发布 tag** 走，正式版永远看不到预发布；
# preview 流没有更新的构建时，正式版更新则以**全量**方式切过去。
#
# 为什么值得一条测试：这条逻辑只在「跟 preview 流的人」身上跑，而那是少数人。坏了的表现
# 两头都不好看 —— 要么正式版用户被 RC 卷进来（渠道串了），要么 RC 用户永远停在
# 那一版（构建号没参与比较）。两种都只在发版之后才被发现。
#
# 数据形状是 0.1.0 的：没有 Selfupdate 仓库、没有 latest.toml，候选版本就是发布
# 列表本身。镜像模式（非 GitHub）下路径约定为
#   <域名>/latest        正式渠道的最新发布
#   <域名>/list/<N>      最近 N 条发布，预览渠道在这里挑预发布
#
# 全程离线：起一个本地 http.server 当镜像，用 --dry-run 只读地跑一遍。
# 最后一条断言要的是「正式版客户端不请求发布列表」，这条只能从服务器日志里看出来。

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
source "$REPO_DIR/scripts/components.sh"

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

WORK="$(mktemp -d)"
cleanup() {
    [[ -n "${HTTP_PID:-}" ]] && kill "$HTTP_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

SITE="$WORK/srv"
HOME_DIR="$WORK/home"
TEST_ROOT="$WORK/root"
TREE="$(sandbox_prefix "$TEST_ROOT")"
mkdir -p "$SITE/list" "$HOME_DIR" "$TREE/var"
copy_components "$TREE"
printf "MACWAVE_VERSION='0.1.2'\nMACWAVE_BUILD='2026-11-28T0100Z'\nMACWAVE_CHANNEL='preview'\n" \
    > "$TREE/var/config.sh"

USER_SITE=$(python3 -c 'import site; print(site.getusersitepackages())' 2>/dev/null)
PYTHONPATH="$(component_paths)"
export PYTHONPATH
[[ -d "$USER_SITE" ]] && export PYTHONPATH="$PYTHONPATH:$USER_SITE"

PORT=$(python3 - <<'PY'
import socket

s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)
( cd "$SITE" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 > "$WORK/http.log" 2>&1 ) &
HTTP_PID=$!
for _ in $(seq 1 40); do
    curl -sf -o /dev/null "http://127.0.0.1:$PORT/latest" && break
    sleep 0.1
done

# 发布数据：三个参数分别是预发布 tag（"-" 表示没有）、正式 tag、以及
# 「正式 tag 要不要也出现在发布列表里」（默认出现，模拟真实镜像）。
# 列表里不出现正式版，是「预发布流收尾」那一幕：预览渠道在列表里找不到更新的
# 预发布，才回落到 /latest 去看正式版。
publish() {
    python3 - "$SITE" "$1" "$2" "${3:-yes}" <<'PY'
import json
import pathlib
import sys

site = pathlib.Path(sys.argv[1])
rc, stable, with_stable = sys.argv[2], sys.argv[3], sys.argv[4]
items = []
if rc != "-":
    items.append({"tag_name": rc, "prerelease": True, "draft": False, "body": ""})
if with_stable == "yes":
    items.append({"tag_name": stable, "prerelease": False, "draft": False, "body": ""})
(site / "list" / "30").write_text(json.dumps(items), encoding="utf-8")
(site / "latest").write_text(
    json.dumps({"tag_name": stable, "prerelease": False, "draft": False, "body": ""}),
    encoding="utf-8")
PY
}

# 本机装的是什么（渠道要一起写：版本号是发布时刻，推不出渠道）
installed() {
    printf "MACWAVE_VERSION='%s'\nMACWAVE_BUILD='%s'\nMACWAVE_CHANNEL='%s'\n" "$1" "$2" "${3:-preview}" \
        > "$TREE/var/config.sh"
}

wave() {
    env -u SUMMERWAVE_API_DOMAIN -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN \
        -u SUMMERWAVE_CORE_DOMAIN -u SUMMERWAVE_PYTHON_DOMAIN \
        HOME="$HOME_DIR" \
        MACWAVE_TEST="$TEST_ROOT" \
        SUMMERWAVE_RELEASE_DOMAIN="http://127.0.0.1:$PORT" \
        python3 "$TREE/lib/wave.py" selfupdate --dry-run 2>&1
}

RC_NEW="v0.2.0@2026-12-01T1200Z"
STABLE="v0.1.3@2026-11-29T1146Z"

echo "========== 1. preview 客户端只看预发布 =========="

installed "0.1.2" "2026-11-28T0100Z"
publish "$RC_NEW" "$STABLE"
OUT=$(wave)
if grep -q "Channel: preview" <<< "$OUT" && grep -q "0\.2\.0" <<< "$OUT"; then
    pass "preview 客户端跟的是发布列表里的预发布 tag"
else
    fail "preview 客户端没有挑到预发布：$OUT"
fi

echo "========== 2. 版本与构建号都相同 = 已是最新 =========="

installed "0.2.0" "2026-12-01T1200Z"
OUT=$(wave)
if grep -q "already up to date" <<< "$OUT"; then
    pass "同一个版本、同一个构建号 → 已是最新（不会被反复重装）"
else
    fail "同构建号时不该更新：$OUT"
fi

echo "========== 3. preview 收尾：全量切到正式版 =========="

# 列表里只有一条**比本机旧**的预发布，正式版却更新 —— 这正是「预发布线收尾」
# 的样子：预览流没有更新，出路是切到正式版，而且必须整棵树换掉。
installed "0.2.0" "2026-12-01T1200Z"
publish "v0.2.0@2026-11-30T1000Z" "v0.2.1@2026-12-02T0900Z" no
OUT=$(wave)
if grep -q "Moving to it as a full install" <<< "$OUT"; then
    pass "preview 没有更新版本、正式版更新 → 走全量切换"
else
    fail "preview 收尾时没有走全量切换：$OUT"
fi

echo "========== 4. 正式版客户端永远不看预发布 =========="

installed "0.1.3" "2026-11-29T1146Z" stable
publish "$RC_NEW" "$STABLE"
: > "$WORK/http.log"
OUT=$(wave)
if grep -q "already up to date" <<< "$OUT"; then
    pass "正式版客户端不受更新的 RC 影响"
else
    fail "正式版客户端被 RC 影响了：$OUT"
fi
if grep -q "/list/" "$WORK/http.log"; then
    fail "正式版客户端请求了发布列表（渠道隔离失效）：$(grep '/list/' "$WORK/http.log" | head -2)"
else
    pass "正式版客户端一次都没有请求发布列表"
fi

echo "========== 5. 发布列表拿不到时不炸 =========="

installed "0.2.0" "2026-12-01T1200Z"
publish "-" "v0.2.1@2026-12-02T0900Z"
rm -f "$SITE/list/30"          # 列表 404，只剩 /latest
OUT=$(wave)
if grep -q "Moving to it as a full install" <<< "$OUT" && grep -q "0\.2\.1" <<< "$OUT"; then
    pass "列表 404 时退到正式版，并仍按全量切换"
else
    fail "发布列表缺失时行为不对：$OUT"
fi

echo "========== 6. 本机版本是合成形式（真实安装写进 config.sh 的样子） =========="

# 真机从来不是 `MACWAVE_VERSION='0.1.2'` 这种裸版本号：install.sh / selfupdate.sh
# 写的是 `0.1.1@2026-11-29T0500Z`，构建号另存一份。探针给的却是「版本 + 构建号」
# 两个字段 —— 两边形状不同。2026-12-03 之前 newer_release 直接拿两边比，于是
# epoch 99 的本机版本永远大于 epoch 0 的探针版本，`wave selfupdate` 永远说
# 「已是最新」，落后几个版本也升不动。上面几条用例都用裸版本号，正好绕开了它。
installed "0.1.1@2026-11-29T0500Z" "2026-11-29T0500Z"
publish "$RC_NEW" "$STABLE"
OUT=$(wave)
if grep -q "already up to date" <<< "$OUT"; then
    fail "本机版本写成合成形式后，更新的预发布没被认出来：$OUT"
else
    pass "合成形式的版本号也认得出版本更新"
fi

installed "0.1.3@2026-11-29T1146Z" "2026-11-29T1146Z" stable
OUT=$(wave)
if grep -q "already up to date" <<< "$OUT"; then
    pass "同一版（合成形式）仍然判「已是最新」"
else
    fail "同一版被当成新版了：$OUT"
fi

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="
[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 Channel isolation is intact${RESET}"
