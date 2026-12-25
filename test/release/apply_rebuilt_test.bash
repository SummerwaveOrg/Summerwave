#!/bin/bash

# apply_rebuilt_test.bash
# `scripts/apply_rebuilt_records.py` 的离线回归：把重打后的 file / sha256 写回索引。
#
# 为什么值得单独一条：重打必然改字节，索引里的 sha256 立刻过期。「上传资产」与
# 「回填索引」错位的症状是用户下到字节校验不过、报「装到一半失败」，而索引本身
# 看起来完全正常 —— 这种不一致只能靠工具两边对账发现。
#
# 钉住四件事：
#   1. 默认只报告，一个字节都不写
#   2. file / sha256 / relocated 被更新，其它字段（含 deps、min_os）逐字保留
#   3. 安装形态按归档的实际形状决定：有 bin/ → tree；单文件 → 删掉 install 字段
#   4. 依赖记录不动 install（依赖安装器固定用 tree，那个字段没人读）
#
# 全程离线：造假的 SeaLane、假的 tsv、真的 tar.bz2。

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
APPLY="$REPO_DIR/scripts/apply_rebuilt_records.py"
PYTHON="${MACWAVE_PYTHON:-python3}"

# 产物标签与架构按本机取：索引记录名是 `<版本>.<os>-<arch>`，写死 macos-arm64
# 在 Linux runner 上会让工具有记录可找、测试找的却是另一份。
# shellcheck source=./testlib.sh
source "$REPO_DIR/scripts/testlib.sh"
TAG="$(host_bottle_tag)"
ARCH="$(host_arch)"

FAILED=0
PASSED=0
pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1（期望 $3，实际 $2）"; fi; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

INFO="$WORK/infosource"
PRE="$WORK/prebuilt"
mkdir -p "$INFO/tree-pkg" "$INFO/single" \
         "$INFO/zlib" "$PRE"

# 造三个归档：整树（有 bin/）、单文件（根目录就一个文件）、依赖整树
mkdir -p "$WORK/stage/bin"
printf '#!/bin/sh\nexit 0\n' > "$WORK/stage/bin/tree-pkg"
tar cjf "$PRE/tree-pkg@1.0.$TAG.tar.bz2" -C "$WORK/stage" bin
printf '#!/bin/sh\nexit 0\n' > "$WORK/onefile"
tar cjf "$PRE/single@2.0.$TAG.tar.bz2" -C "$WORK" onefile
mkdir -p "$WORK/dstage/lib"
printf 'x' > "$WORK/dstage/lib/libz.dylib"
tar cjf "$PRE/zlib@1.3.$TAG.tar.bz2" -C "$WORK/dstage" lib

# 记录：故意把 file/sha256 写成旧的，并带上必须被保留的其它字段
printf 'kind: "pkg"\nbin_name: "tree-pkg"\ndes: "tree"\n' > "$INFO/tree-pkg/_tree-pkg@common"
printf 'sha256: "%064d"\nfile: "old"\nurl: "https://x/y"\nmin_os: "15.0"\ndeps: "zlib@1.3"\n' 0 \
    > "$INFO/tree-pkg/_tree-pkg@1.0.$TAG"
printf 'sha256: "%064d"\nfile: "old"\ninstall: "tree"\n' 0 \
    > "$INFO/single/_single@2.0.$TAG"
printf 'sha256: "%064d"\nfile: "old"\n' 0 > "$INFO/zlib/_zlib@1.3.$TAG"

sha_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
TSV="$WORK/rows.tsv"
{
    printf 'kind\tname\tversion\tarch\tfile\tsha256\n'
    printf 'pkg\ttree-pkg\t1.0\t%s\ttree-pkg@1.0.%s.tar.bz2\t%s\n' "$ARCH" "$TAG" "$(sha_of "$PRE/tree-pkg@1.0.$TAG.tar.bz2")"
    printf 'pkg\tsingle\t2.0\t%s\tsingle@2.0.%s.tar.bz2\t%s\n' "$ARCH" "$TAG" "$(sha_of "$PRE/single@2.0.$TAG.tar.bz2")"
    printf 'deps\tzlib\t1.3\t%s\tzlib@1.3.%s.tar.bz2\t%s\n' "$ARCH" "$TAG" "$(sha_of "$PRE/zlib@1.3.$TAG.tar.bz2")"
} > "$TSV"

BEFORE="$(cd "$INFO" && find . -type f | sort | while read -r f; do printf '%s %s\n' "$f" "$(shasum -a 256 < "$f" | cut -d' ' -f1)"; done)"

echo "========== 1. 默认只报告 =========="
OUT="$("$PYTHON" "$APPLY" --tsv "$TSV" --prebuilt "$PRE" --infosource "$INFO" 2>&1)"; RC=$?
check "退出码 0" "$RC" "0"
AFTER="$(cd "$INFO" && find . -type f | sort | while read -r f; do printf '%s %s\n' "$f" "$(shasum -a 256 < "$f" | cut -d' ' -f1)"; done)"
check "一个字节都没写" "$AFTER" "$BEFORE"
[[ "$OUT" == *"would update 3"* ]] && pass "报告了 3 条待更新" || fail "计数不对：$OUT"

echo
echo "========== 2. --apply 写回，其它字段保留 =========="
"$PYTHON" "$APPLY" --tsv "$TSV" --prebuilt "$PRE" --infosource "$INFO" --apply > /dev/null 2>&1

REC="$INFO/tree-pkg/_tree-pkg@1.0.$TAG"
check "file 换成新产物名" "$(grep -c "^file: \"tree-pkg@1.0.$TAG.tar.bz2\"" "$REC")" "1"
check "sha256 换成真实值" \
    "$(grep -c "^sha256: \"$(sha_of "$PRE/tree-pkg@1.0.$TAG.tar.bz2")\"" "$REC")" "1"
check "补上 relocated" "$(grep -c '^relocated: "loader_path"' "$REC")" "1"
check "min_os 原样保留" "$(grep -c '^min_os: "15.0"' "$REC")" "1"
check "deps 边原样保留" "$(grep -c '^deps: "zlib@1.3"' "$REC")" "1"
check "url 原样保留" "$(grep -c '^url: "https://x/y"' "$REC")" "1"

echo
echo "========== 3. 安装形态按归档形状决定 =========="
check "有 bin/ 的包 → install: tree" "$(grep -c '^install: "tree"' "$REC")" "1"
SINGLE="$INFO/single/_single@2.0.$TAG"
check "单文件包 → 删掉 install 字段" "$(grep -c '^install:' "$SINGLE")" "0"
DEP="$INFO/zlib/_zlib@1.3.$TAG"
check "依赖记录不加 install 字段" "$(grep -c '^install:' "$DEP")" "0"
check "依赖记录的 sha256 仍然被更新" \
    "$(grep -c "^sha256: \"$(sha_of "$PRE/zlib@1.3.$TAG.tar.bz2")\"" "$DEP")" "1"

echo
echo "========== 4. 幂等 + 对账 =========="
OUT="$("$PYTHON" "$APPLY" --tsv "$TSV" --prebuilt "$PRE" --infosource "$INFO" --apply 2>&1)"
[[ "$OUT" == *"already current 3"* ]] && pass "再跑一次全部是「已是最新」" || fail "不幂等：$OUT"

# sha 对不上必须报出来（上传/回填错位的典型症状）
printf 'kind\tname\tversion\tarch\tfile\tsha256\npkg\ttree-pkg\t1.0\t%s\ttree-pkg@1.0.%s.tar.bz2\t%s\n' \
    "$ARCH" "$TAG" "$(printf 'b%.0s' {1..64})" > "$WORK/bad.tsv"
OUT="$("$PYTHON" "$APPLY" --tsv "$WORK/bad.tsv" --prebuilt "$PRE" --infosource "$INFO" 2>&1)"; RC=$?
check "sha 不符时退出码 1" "$RC" "1"
[[ "$OUT" == *"does not match the tsv"* ]] && pass "点明了 sha256 不符" || fail "没说清原因：$OUT"

echo
echo "========== 5. 同一架构的两个平台：两条记录都要更新 =========="
# 产物名是 `<名>@<版本>.<os>-<arch>.tar.bz2`：同一架构有 macos 与 linux 两份。
# 以前 rows 的键是 (kind, name, version, arch)，缺了 os —— 两份互相覆盖，
# 后写的那条赢，另一半记录永远不更新（更糟时会拿错平台的 file/sha256 去改记录）。
DUO="$WORK/duo"
mkdir -p "$DUO/infosource/duopkg" "$DUO/prebuilt"
for t in macos linux; do
    printf '#!/bin/sh\nexit 0\n' > "$WORK/duo-$t"
    tar cjf "$DUO/prebuilt/duopkg@2.0.$t-$ARCH.tar.bz2" -C "$WORK" "duo-$t"
    printf 'sha256: "%064d"\nfile: "old"\n' 0 \
        > "$DUO/infosource/duopkg/_duopkg@2.0.$t-$ARCH"
done
printf 'kind: "pkg"\nbin_name: "duopkg"\n' > "$DUO/infosource/duopkg/_duopkg@common"
{
    printf 'kind\tname\tversion\tarch\tfile\tsha256\n'
    for t in macos linux; do
        printf 'pkg\tduopkg\t2.0\t%s\tduopkg@2.0.%s-%s.tar.bz2\t%s\n' \
            "$ARCH" "$t" "$ARCH" \
            "$(sha_of "$DUO/prebuilt/duopkg@2.0.$t-$ARCH.tar.bz2")"
    done
} > "$DUO/rows.tsv"
"$PYTHON" "$APPLY" --tsv "$DUO/rows.tsv" --prebuilt "$DUO/prebuilt" --infosource "$DUO/infosource" --apply > /dev/null 2>&1
for t in macos linux; do
    rec="$DUO/infosource/duopkg/_duopkg@2.0.$t-$ARCH"
    check "$t 记录写的是自己那个平台的产物名" \
        "$(grep -c "^file: \"duopkg@2.0.$t-$ARCH.tar.bz2\"" "$rec")" "1"
    check "$t 记录的 sha256 是自己那份的" \
        "$(grep -c "^sha256: \"$(sha_of "$DUO/prebuilt/duopkg@2.0.$t-$ARCH.tar.bz2")\"" "$rec")" "1"
done

echo ""
echo "=========================================="
echo "🌊 Passed: $PASSED"
echo -e "🌊 Failed: ${RED_BOLD}$FAILED${RESET}"
echo "=========================================="
[[ $FAILED -eq 0 ]] || exit 1
