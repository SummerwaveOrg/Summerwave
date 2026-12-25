#!/bin/bash

# bottle_coverage_test.bash
# `scripts/bottle_coverage.py` 的离线回归：哪个包在哪个平台缺产物。
#
# 为什么值得一条：这份报告是「我们到底覆盖了几个平台」的唯一答案。它错起来很安静 ——
# 少报一个缺口，就有一个平台上的用户装不上；多报一个，维护者会去补一个本来就不该
# 存在的产物（上游只发 arm64 的包）。
#
# 钉四件事：
#   1. `no record` 与 `no payload` 要分开（后者更难查：装到下载那一步才 404）；
#   2. 只有 pkg 参与统计（依赖不是用户装的，不该算进覆盖）；
#   3. 测试夹具（test_*）不算缺口；
#   4. 索引里没有的记录、或版本对不上的产物，也都算缺口。

# 语言：英文断言，钉住 locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"
SCRIPT="$REPO_DIR/scripts/bottle_coverage.py"

FAILED=0
PASSED=0
pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

INDEX="$WORK/SeaLane"
mkdir -p "$INDEX"/{full,armonly,gappy,deps,test_001}

# full：四个平台都有记录也有产物
for platform in macos-arm64 macos-amd64 linux-arm64 linux-amd64; do
    echo "sha256: \"$(printf 'a%.0s' {1..64})\"" > "$INDEX/full/_full@1.0.${platform}"
done
echo 'kind: "pkg"' > "$INDEX/full/_full@common"

# armonly：只有 arm64（模拟上游只发 Apple Silicon）
echo "sha256: \"$(printf 'b%.0s' {1..64})\"" > "$INDEX/armonly/_armonly@2.0.macos-arm64"
echo 'kind: "pkg"' > "$INDEX/armonly/_armonly@common"

# gappy：两个平台有记录，但只有 arm64 的那个有产物
for platform in macos-arm64 macos-amd64; do
    echo "sha256: \"$(printf 'c%.0s' {1..64})\"" > "$INDEX/gappy/_gappy@3.0.${platform}"
done
echo 'kind: "pkg"' > "$INDEX/gappy/_gappy@common"

# deps：依赖不参与统计
for platform in macos-arm64 macos-amd64; do
    echo "sha256: \"$(printf 'd%.0s' {1..64})\"" > "$INDEX/deps/_deps@4.0.${platform}"
done
echo 'kind: "deps"' > "$INDEX/deps/_deps@common"

# test_001：夹具，缺产物不算缺口
echo "sha256: \"$(printf 'e%.0s' {1..64})\"" > "$INDEX/test_001/_test_001@1.0.0.macos-arm64"
echo 'kind: "pkg"' > "$INDEX/test_001/_test_001@common"

ASSETS="$WORK/assets.txt"
{
    echo "full|full@1.0.macos-arm64.tar.bz2,full@1.0.macos-amd64.tar.bz2,full@1.0.linux-arm64.tar.bz2,full@1.0.linux-amd64.tar.bz2"
    echo "armonly|armonly@2.0.macos-arm64.tar.bz2"
    echo "gappy|gappy@3.0.macos-arm64.tar.bz2"
    echo "deps|deps@4.0.macos-arm64.tar.bz2,deps@4.0.macos-amd64.tar.bz2"
} > "$ASSETS"

run() { "$PYTHON" "$SCRIPT" --infosource "$INDEX" --assets "$ASSETS" "$@" 2>&1; }

echo "========== 1. 汇总 =========="

out=$(run)
case "$out" in
    *"3 package(s) in the index"*) pass "只数 pkg（full/armonly/gappy，依赖与夹具不算）" ;;
    *) fail "包数不对：$out" ;;
esac
printf '%s' "$out" | grep -qE "macos-arm64 +3 / 3" && pass "arm64 全覆盖" \
    || fail "arm64 计数不对：$(printf '%s' "$out" | grep macos-arm64)"
printf '%s' "$out" | grep -qE "macos-amd64 +1 / 3" && pass "amd64 缺两个" \
    || fail "amd64 计数不对：$(printf '%s' "$out" | grep macos-amd64)"

echo "========== 2. 缺口分类 =========="

out=$(run --missing macos-amd64)
case "$out" in
    *"2 package(s) without a macos-amd64 bottle"*) pass "列出 amd64 的两个缺口" ;;
    *) fail "缺口数量不对：$out" ;;
esac
case "$out" in
    *"armonly"*"no record"*) pass "armonly：没有记录的算 no record" ;;
    *) fail "armonly 没被标成 no record：$out" ;;
esac
case "$out" in
    *"gappy"*"no payload"*) pass "gappy：有记录但没产物的算 no payload" ;;
    *) fail "gappy 没被标成 no payload：$out" ;;
esac
case "$out" in
    *deps*) fail "依赖不该出现在缺口列表里" ;;
    *) pass "依赖不参与统计" ;;
esac
case "$out" in
    *test_001*) fail "测试夹具不该被算成缺口" ;;
    *) pass "测试夹具被排除" ;;
esac

echo "========== 3. 其它参数 =========="

out=$(run --matrix)
case "$out" in
    *armonly*) pass "--matrix 只列有缺口的包" ;;
    *) fail "--matrix 没列出口：$out" ;;
esac
case "$out" in
    *"full "*) fail "--matrix 不该列出无缺口的包" ;;
    *) pass "无缺口的包不出现在 --matrix 里" ;;
esac

out=$(run --json)
"$PYTHON" -c "
import json, sys
doc = json.loads(sys.argv[1])
assert len(doc['missing']) == 6, doc['missing']   # armonly 3 + gappy 1 + full 0 + 夹具排除
reasons = {row['reason'] for row in doc['missing']}
assert reasons == {'no record', 'no payload'}, reasons
print('ok')
" "$out" >/dev/null 2>&1 && pass "--json 形状对（6 条缺口、两种原因）" || fail "--json 不对：$out"

out=$(run --missing nope)
case "$out" in
    *"unknown platform"*) pass "未知平台名字要报错" ;;
    *) fail "未知平台没报错：$out" ;;
esac

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All bottle coverage tests passed${RESET}"
