#!/bin/bash

# deps_not_packages_test.bash
# 「依赖不是软件包」这件事，在三条批量路径上都必须成立。
#
# 0.1.0 起包与依赖布局同构（Shore/<名>/<版本>/），区别只剩收据 Note 里的
# `requested`。不过滤的后果不是「多干点活」，而是：
#
#   wave upgrade --all  会把 gettext / libcxx / zlib 当成软件包去升级，而它们
#                       不在包索引里 —— 一串「no package named 'icu'」
#   wave reinstall gettext
#                       pkginstaller 在「读包元数据」报 the expected field is
#                       missing（依赖的 _@common 只有 dep_name，没有 bin_name）
#
# 这个测试直接跑 Python 侧的真函数（不联网、不装东西），钉住三条：
#   1. installed_bin_names() 默认只有用户装的，加参能看到全部
#   2. 没有 Note 的老目录仍算「用户装的」（不能凭空消失）
#   3. reinstaller._is_dependency 认得 Note 的 requested

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "========== 0. 搭一个假的安装树 =========="
# MACWAVE_TEST 把整个 / 搬到测试根下，PAYLOAD 于是落在
# <根>/opt/macwave/Shore（macOS）或 <根>/home/linuxwave/.linuxwave/Shore（Linux）。
# 这里不猜平台，直接问 configpaths 要真实路径。
SHORE=$(cd "$REPO_DIR" && MACWAVE_TEST="$WORK/root" python3 - <<'PY'
import pathlib, sys
repo = pathlib.Path.cwd()
for part in ("scripts", "config", "lib", "net", "pkg", "surfboard", "cli"):
    sys.path.insert(0, str(repo / part))
import configpaths
print(configpaths.payload_root())
PY
)
if [[ -z "$SHORE" ]]; then
    fail "拿不到 payload_root()"
    exit 1
fi
echo "  Shore = $SHORE"

mk() {   # mk <名字> <版本> <requested|none>
    local name="$1" version="$2" requested="$3"
    mkdir -p "$SHORE/$name/$version"
    if [[ "$requested" != "none" ]]; then
        printf '{"schema":1,"name":"%s","version":"%s","arch":"arm64","requested":%s,"linked":true,"tree":false}\n' \
            "$name" "$version" "$requested" > "$SHORE/$name/$version/Note"
    fi
}

mk jq        1.8.2  true
mk fzf       0.75.0 true
mk gettext   0.21.0 false
mk libcxx    17.0.6 false
mk legacy    0.1.0  none      # 老安装：没有 Note

run() {
    ( cd "$REPO_DIR" && MACWAVE_TEST="$WORK/root" python3 - <<'PY'
import pathlib, sys
repo = pathlib.Path.cwd()
for part in ("scripts", "config", "lib", "net", "pkg", "surfboard", "cli"):
    sys.path.insert(0, str(repo / part))
import latest
import reinstaller

print("requested=" + ",".join(latest.installed_bin_names()))
print("all=" + ",".join(latest.installed_bin_names(only_requested=False)))
for name, version in (("gettext", "0.21.0"), ("jq", "1.8.2"), ("legacy", "0.1.0")):
    print(f"dep:{name}=" + ("yes" if reinstaller._is_dependency(name, version) else "no"))
PY
    )
}

OUT=$(run 2>&1)
RC=$?
if [[ "$RC" -ne 0 ]]; then
    fail "Python 侧调用失败：$(printf '%s' "$OUT" | tail -2)"
    echo "$OUT"
    exit 1
fi

echo "========== 1. 批量路径只看用户装过的 =========="
REQ=$(printf '%s\n' "$OUT" | sed -n 's/^requested=//p')
if [[ "$REQ" == "fzf,jq,legacy" ]]; then
    pass "installed_bin_names() 跳过依赖，保留没有 Note 的老目录（${REQ}）"
else
    fail "默认集合不对：期望 fzf,jq,legacy，实际 $REQ"
fi

ALL=$(printf '%s\n' "$OUT" | sed -n 's/^all=//p')
if [[ "$ALL" == "fzf,gettext,jq,legacy,libcxx" ]]; then
    pass "only_requested=False 仍能看到全部（${ALL}）"
else
    fail "全量集合不对：实际 $ALL"
fi

echo "========== 2. reinstall 分得清依赖与软件包 =========="
if printf '%s\n' "$OUT" | grep -qx "dep:gettext=yes"; then
    pass "gettext 被认成依赖（走 depsinstaller，不去要 bin_name）"
else
    fail "gettext 没被认成依赖"
fi

if printf '%s\n' "$OUT" | grep -qx "dep:jq=no"; then
    pass "jq 被认成软件包"
else
    fail "jq 被误判成依赖"
fi

if printf '%s\n' "$OUT" | grep -qx "dep:legacy=no"; then
    pass "没有 Note 的老目录按软件包处理"
else
    fail "没有 Note 的老目录被误判成依赖"
fi

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All dependency/package separation checks passed${RESET}"
