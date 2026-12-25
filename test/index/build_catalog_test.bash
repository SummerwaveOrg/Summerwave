#!/bin/bash

# build_catalog_test.bash
# `catalog.json` 生成器的离线回归。
#
# 为什么值得一条：这份文件是**客户端与图形界面唯一的索引入口**。它错了不会报错，
# 只会让 `wave info` 少一个字段、GUI 的 Browse 页少一个包、或者每次索引一变
# 客户端就要重下整份（不可复现 → ETag 失效）。
#
# 钉四件事：
#   1. 形状：包 / 版本 / meta / deps 数组都对；
#   2. 过滤：镜像里没有产物的版本不许列（列了就是「装到下载那步才 404」）；
#   3. 可复现：同一份索引两次生成逐字节相同（只差 generated_at 时也一样）；
#   4. --check：索引改了要能报出来，没改要安静通过。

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
GEN="$REPO_DIR/scripts/build_catalog.py"

FAILED=0
PASSED=0
pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1（期望 $3，实际 $2）"; fi; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

INDEX="$WORK/index"
MIRROR="$WORK/mirror"

# 两份包：foo 有两个平台、两个版本（其中一条镜像里没有产物），bar 只有元数据。
mkdir -p "$INDEX/foo" "$INDEX/bar" "$MIRROR/bottle/foo" "$MIRROR/deps/bar"
cat > "$INDEX/foo/_foo@common" <<'EOF'
kind: "pkg"
des: "Foo - a tool for testing"
hom: "https://example.invalid/foo"
lic: "MIT"
aut: "Nobody"
bin_name: "foo"
EOF
cat > "$INDEX/foo/_foo@1.0.macos-arm64" <<'EOF'
sha256: "1111111111111111111111111111111111111111111111111111111111111111"
file: "foo@1.0.macos-arm64.tar.bz2"
url: "https://example.invalid/foo-1.0.tar.gz"
min_os: "14.0"
relocated: "loader_path"
install: "tree"
EOF
cat > "$INDEX/foo/_foo@1.1.macos-arm64" <<'EOF'
sha256: "2222222222222222222222222222222222222222222222222222222222222222"
file: "foo@1.1.macos-arm64.tar.bz2"
url: "https://example.invalid/foo-1.1.tar.gz"
deps: "gmp@6.3.0"
      "openssl@3.6.5"
EOF
# 这条的记录在，但镜像里没有对应产物 —— 不许进 catalog
cat > "$INDEX/foo/_foo@1.2.macos-arm64" <<'EOF'
sha256: "3333333333333333333333333333333333333333333333333333333333333333"
file: "foo@1.2.macos-arm64.tar.bz2"
url: "https://example.invalid/foo-1.2.tar.gz"
EOF
cat > "$INDEX/bar/_bar@common" <<'EOF'
kind: "deps"
des: "Bar - a library"
hom: "https://example.invalid/bar"
lic: "BSD-2-Clause"
aut: "Nobody"
EOF
cat > "$INDEX/bar/_bar@1.0.macos-arm64" <<'EOF'
sha256: "4444444444444444444444444444444444444444444444444444444444444444"
file: "bar@1.0.macos-arm64.tar.bz2"
url: "https://example.invalid/bar-1.0.tar.gz"
EOF
: > "$MIRROR/bottle/foo/foo@1.0.macos-arm64.tar.bz2"
: > "$MIRROR/bottle/foo/foo@1.1.macos-arm64.tar.bz2"
: > "$MIRROR/deps/bar/bar@1.0.macos-arm64.tar.bz2"

echo "========== 1. 生成形状 =========="
OUT="$("$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" \
        --out "$WORK/catalog.json" --generated-at "2026-12-03T00:00:00Z" 2>&1)"
RC=$?
check "生成成功（exit 0）" "$RC" "0"
[[ -f "$WORK/catalog.json" ]] && pass "写出了 catalog.json" || fail "没有 catalog.json"
[[ -f "$WORK/catalog.sha256" ]] && pass "写出了 catalog.sha256" || fail "没有 catalog.sha256"

probe() {  # probe <表达式>
    "$PYTHON" - "$WORK/catalog.json" <<PYEOF
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
pkgs = doc["packages"]
$1
PYEOF
}

check "包数 = 2"            "$(probe 'print(len(pkgs))')" "2"
check "镜像里没有产物的版本被剔掉" "$(probe 'print(sorted(pkgs["foo"]["versions"]))')" "['1.0.macos-arm64', '1.1.macos-arm64']"
check "meta 带上描述"       "$(probe 'print(pkgs["foo"]["meta"]["des"])')" "Foo - a tool for testing"
check "deps 解析成数组"     "$(probe 'print(pkgs["foo"]["versions"]["1.1.macos-arm64"]["deps"])')" "['gmp@6.3.0', 'openssl@3.6.5']"
check "latest 取最高版本"    "$(probe 'print(pkgs["foo"]["latest"])')" "1.1"
check "kind 标出依赖"       "$(probe 'print(pkgs["bar"]["versions"]["1.0.macos-arm64"]["kind"])')" "deps"
check "记录字段原样保留"     "$(probe 'print(pkgs["foo"]["versions"]["1.0.macos-arm64"]["min_os"])')" "14.0"

echo "========== 2. 可复现 =========="
"$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" --out "$WORK/a.json" \
    --generated-at "2026-12-03T00:00:00Z" >/dev/null 2>&1
"$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" --out "$WORK/b.json" \
    --generated-at "2026-12-03T00:00:00Z" >/dev/null 2>&1
if cmp -s "$WORK/a.json" "$WORK/b.json"; then
    pass "两次生成逐字节相同"
else
    fail "两次生成不一致 —— ETag 会失效，客户端每次都要重下"
fi

echo "========== 3. --check =========="
CHECK_OUT="$("$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" \
             --out "$WORK/a.json" --check 2>&1)"
check "--check 对同一份索引返回 0" "$?" "0"
printf '%s' "$CHECK_OUT" | grep -q "up to date" && pass "--check 说 up to date" || fail "--check 没说 up to date：$CHECK_OUT"

cat > "$INDEX/foo/_foo@1.3.macos-arm64" <<'EOF'
sha256: "5555555555555555555555555555555555555555555555555555555555555555"
file: "foo@1.3.macos-arm64.tar.bz2"
url: "https://example.invalid/foo-1.3.tar.gz"
EOF
: > "$MIRROR/bottle/foo/foo@1.3.macos-arm64.tar.bz2"
CHECK_OUT="$("$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" \
             --out "$WORK/a.json" --check 2>&1)"
check "--check 对旧文件返回 1" "$?" "1"
printf '%s' "$CHECK_OUT" | grep -q "changed: foo" && pass "--check 指出哪个包变了" || fail "--check 没说清哪个包变了：$CHECK_OUT"

echo "========== 4. 不许写到一半被读到 =========="
# 生成走「临时文件 + rename」：目录里不该留下 .tmp
"$PYTHON" "$GEN" --infosource "$INDEX" --mirror "$MIRROR" --out "$WORK/c.json" >/dev/null 2>&1
leftover=$(find "$WORK" -name "*.tmp" | wc -l | tr -d ' ')
check "没有残留 .tmp" "$leftover" "0"

echo ""
echo "=========================================="
echo -e "🌊 Passed: ${GREEN}${PASSED}${RESET}"
echo -e "🌊 Failed: ${RED_BOLD}${FAILED}${RESET}"
echo "=========================================="
[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 catalog generator is consistent${RESET}"
