#!/bin/bash

# status_test.bash
# `wave status` —— 本地安装清单（不发任何请求）。
#
# 钉住六件事：
#   1. --json 可解析，字段齐全（name / versions / kind / installed_at / deps / size_bytes…）；
#   2. 收据里 requested=true 的是 pkg，只有被依赖带进来的是 dep；
#   3. 没有收据的旧条目：出现在别人 deps 里的算 dep，其余算 pkg；
#   4. dependents 可以由图客户端从 deps 反推（这里断言 deps 原样给出）；
#   5. 收据里的下载地址**必须打码**（里面可能有镜像凭据）；
#   6. --raw 与 list --raw 同形，且不发请求、退出码 0。

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/status_test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var" "$BASE/bin" "$BASE/Shore"
copy_components "$BASE/" >/dev/null
printf "MACWAVE_VERSION='0.1.4'\n" > "$BASE/var/config.sh"
export MACWAVE_TEST="$ROOT"

wave() { python3 "$BASE/lib/wave.py" "$@"; }

# --- 造一棵安装树：jq（用户装的，带一个依赖）+ liblzma（依赖）+ legacy（无收据）
mkdir -p "$BASE/Shore/jq/1.8.2" "$BASE/Shore/liblzma/5.8.3" "$BASE/Shore/legacy/0.1"
printf '#!/bin/sh\n' > "$BASE/Shore/jq/1.8.2/jq"; chmod +x "$BASE/Shore/jq/1.8.2/jq"
ln -s "../Shore/jq/1.8.2/jq" "$BASE/bin/jq"

cat > "$BASE/Shore/jq/1.8.2/Note" <<'JSON'
{"schema":1,"name":"jq","version":"1.8.2","arch":"arm64","requested":true,
 "linked":true,"tree":false,"deps":["liblzma@5.8.3"],"commands":["jq"],
 "bottle":{"file":"jq@1.8.2.macos-arm64.tar.bz2","sha256":"abc",
           "url":"https://someone:secret@mirror.example/jq.tar.bz2","install":"binary"},
 "installed_at":"2026-12-01T10:00:00Z","installed_by":"0.1.4",
 "installed_by_user":"zhangsan"}
JSON

cat > "$BASE/Shore/liblzma/5.8.3/Note" <<'JSON'
{"schema":1,"name":"liblzma","version":"5.8.3","arch":"arm64","requested":false,
 "linked":false,"tree":false,"deps":[],"commands":[],
 "bottle":{"file":"liblzma.tar.bz2","sha256":"def","url":"","install":"binary"},
 "installed_at":"2026-12-01T10:00:10Z","installed_by":"0.1.4"}
JSON

# legacy 没有 Note，但被 jq 的 deps 提到过 → 应算依赖
python3 - "$BASE/Shore/jq/1.8.2/Note" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["deps"].append("legacy@0.1")
json.dump(data, open(path, "w"))
PY

echo "========== 1. --json 结构 =========="
OUT=$(wave status --json)
PROBLEMS=$(OUT_JSON="$OUT" python3 - <<'PY'
import json, os
data = json.loads(os.environ["OUT_JSON"])
problems = []
packages = {entry["name"]: entry for entry in data["packages"]}
if set(packages) != {"jq", "liblzma", "legacy"}:
    problems.append(f"包名不对：{sorted(packages)}")

jq = packages.get("jq", {})
for field in ("version", "versions", "kind", "installed_at", "deps", "size_bytes",
              "linked", "linked_version", "path", "commands", "installed_by_user"):
    if field not in jq:
        problems.append(f"jq 缺字段 {field}")
if jq.get("kind") != "pkg":
    problems.append(f"jq 应当是 pkg，实际 {jq.get('kind')}")
if jq.get("linked_version") != "1.8.2":
    problems.append(f"jq 的链接版本不对：{jq.get('linked_version')}")
if jq.get("deps") != ["liblzma@5.8.3", "legacy@0.1"]:
    problems.append(f"jq 的 deps 不对：{jq.get('deps')}")
if packages.get("liblzma", {}).get("kind") != "dep":
    problems.append("liblzma 应当是 dep")
if packages.get("legacy", {}).get("kind") != "dep":
    problems.append("legacy（被 deps 提到、没有收据）应当是 dep")
if packages.get("legacy", {}).get("installed_at") is None:
    problems.append("没有收据时应当用目录时间兜底")
if not isinstance(jq.get("size_bytes"), int) or jq["size_bytes"] <= 0:
    problems.append("size_bytes 应当是正整数")
if "secret" in jq.get("source", ""):
    problems.append("source 里的凭据没有打码")
# 收据里写了 installed_by_user 就用它；没有就退回目录属主（这里是当前用户）
import getpass
current = getpass.getuser()
if packages.get("jq", {}).get("installed_by_user") != "zhangsan":
    problems.append(f"jq 的 installed_by_user 应当是收据里的 zhangsan，"
                    f"实际 {packages.get('jq', {}).get('installed_by_user')!r}")
if packages.get("liblzma", {}).get("installed_by_user") != current:
    problems.append(f"没有该字段的旧收据应退回目录属主 {current}，"
                    f"实际 {packages.get('liblzma', {}).get('installed_by_user')!r}")
print("; ".join(problems))
PY
)
if [ -z "$PROBLEMS" ]; then
    pass "--json 字段齐全、kind/linked/deps/size 正确、凭据已打码"
else
    fail "$PROBLEMS"
fi

echo
echo "========== 2. --raw 与 list --raw 同形 =========="
RAW=$(wave status --raw)
if [ "$RAW" = "$(printf 'jq@1.8.2\nlegacy@0.1\nliblzma@5.8.3')" ]; then
    pass "--raw 一行一个 name@version，按名字排序"
else
    fail "--raw 输出不对：$RAW"
fi

echo
echo "========== 3. 人读输出区分软件包与依赖 =========="
HUMAN=$(wave status)
case "$HUMAN" in
    *"* jq@1.8.2"*) pass "用户显式装的带 * 标记" ;;
    *) fail "jq 没有 * 标记：$HUMAN" ;;
esac
case "$HUMAN" in
    *"liblzma@5.8.3"*) pass "依赖也被列出" ;;
    *) fail "依赖没有列出：$HUMAN" ;;
esac

echo
echo "========== 4. 只读命令不接 -s =========="
wave status -s >/dev/null 2>&1
if [ "$?" -ne 0 ]; then
    pass "wave status -s 被拒绝"
else
    fail "wave status -s 竟然成功了"
fi

echo
echo "========== 5. 帮助 =========="
case "$(wave status --help 2>&1)" in
    *"--json"*) pass "帮助里列出 --json" ;;
    *) fail "帮助里没有 --json" ;;
esac

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="
[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All status checks passed${RESET}"
