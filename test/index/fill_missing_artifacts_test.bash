#!/bin/bash

# fill_missing_artifacts_test.bash
# `scripts/fill_missing_artifacts.py` 的离线回归：只有真正上传成功的产物才回填索引。
#
# 为什么值得钉：部分平台构建/上传失败时，旧实现会跳过整个上传步骤、却仍然把
# 已构建的 tsv 写回索引 —— 记录指向一个还没上传的 sha256。客户端装到下载那步 404，
# 而索引看起来完全正常。
#
# 全程离线：只测纯函数与 tsv 过滤，不打网络、不调 gh。

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"

FAILED=0
PASSED=0
pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1（期望 $3，实际 $2）"; fi; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

TSV="$WORK/rows.tsv"
cat > "$TSV" <<'EOF'
pkg	alpha	1.0	arm64	alpha@1.0.macos-arm64.tar.bz2	aaaa
pkg	beta	2.0	arm64	beta@2.0.macos-arm64.tar.bz2	bbbb
pkg	alpha	1.0	amd64	alpha@1.0.linux-amd64.tar.bz2	cccc
EOF

RESULT="$("$PYTHON" - "$REPO_DIR/scripts" "$TSV" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
import fill_missing_artifacts as f

tsv = Path(sys.argv[2])
uploaded = {"alpha@1.0.macos-arm64.tar.bz2", "alpha@1.0.linux-amd64.tar.bz2"}
rows, skipped = f.filter_uploaded_rows(tsv, uploaded)
kept = sorted(row.split("\t")[1] + ":" + row.split("\t")[3] for row in rows)
print(len(rows), skipped, ",".join(kept))
PY
)"

check "只保留已上传的行" "$RESULT" "2 1 alpha:amd64,alpha:arm64"

if [[ $FAILED -eq 0 ]]; then
    echo -e "${GREEN}🌊 fill_missing_artifacts_test: $PASSED passed${RESET}"
    exit 0
fi
echo -e "${RED_BOLD}🌊 fill_missing_artifacts_test: $FAILED failed${RESET}"
exit 1
