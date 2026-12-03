#!/bin/bash

# json_progress_test.sh
# `--json-progress`：安装过程必须是**纯 NDJSON**（一行一个 JSON 对象）。
#
# 钉住四件事：
#   1. stdout 上每一行都能被 json.loads 读回，且没有一行是给人看的文本；
#   2. 事件按 plan → step → progress → done 的次序出现（progress 的 total > 0，
#      且百分比落在 0–100）；
#   3. 失败时有 error 事件，退出码仍然非 0（事件不替代退出码）；
#   4. 只读命令（list）上给 --json-progress 会被拒绝，并且表明它属于哪几条命令。
#
# 全程离线：假索引 + 假镜像都起在 127.0.0.1 上，不碰真实安装。

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂。这里钉成英文。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
YELLOW='\033[33m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/components.sh"
WAVE_SRC="$REPO_DIR/lib/wave.py"

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/json_progress_test.XXXXXX")
HTTP_PID=""
cleanup() {
    [[ -n "$HTTP_PID" ]] && kill "$HTTP_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

# -------------------- 沙箱 --------------------

HOME_DIR="$WORK/home"
TEST_ROOT="$WORK/root"
mkdir -p "$HOME_DIR" "$TEST_ROOT"
export MACWAVE_TEST="$TEST_ROOT"
BASE="$(sandbox_base_dir "$TEST_ROOT")"
mkdir -p "$BASE/var" "$BASE/downloads/tmp" "$BASE/bin" "$BASE/Shore"
copy_components "$BASE/" >/dev/null
printf "MACWAVE_VERSION='4.99.0'\n" > "$BASE/var/config.sh"

ARCH=$(python3 -c 'import platform; m=platform.machine().lower(); print("arm64" if m in ("arm64","aarch64") else "amd64")')
case "$(uname -s)" in
    Darwin) BOTTLE_TAG="macos-$ARCH" ;;
    *)      BOTTLE_TAG="linux-$ARCH" ;;
esac

# -------------------- 假索引与假镜像 --------------------

MIRROR="$WORK/mirror"
INDEX="$MIRROR/index"
BOTTLE="$MIRROR/bottle"
mkdir -p "$INDEX/hello" "$BOTTLE/hello"

# 载荷：一个裸可执行文件（没有扩展名），与索引里的 file 字段同名。
PAYLOAD="$BOTTLE/hello/hello@1.0.$BOTTLE_TAG"
printf '#!/bin/sh\necho hello\n' > "$PAYLOAD"
chmod +x "$PAYLOAD"
SHA=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$PAYLOAD")

printf 'hello\n' > "$INDEX/versions"
printf '_hello@1.0.%s\n_hello@common\n' "$BOTTLE_TAG" > "$INDEX/hello/versions"
cat > "$INDEX/hello/_hello@common" <<'EOF'
kind: "pkg"
des: "Test package for --json-progress"
hom: "https://example.invalid/hello"
lic: "MIT"
aut: "tests"
bin_name: "hello"
EOF
cat > "$INDEX/hello/_hello@1.0.$BOTTLE_TAG" <<EOF
sha256: "$SHA"
file: "hello-darwin-arm64"
url: "https://example.invalid/hello"
min_os: "12.0"
EOF

PORT=$(python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)
( cd "$MIRROR" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
HTTP_PID=$!
for _ in $(seq 1 40); do
    curl -sf -o /dev/null "http://127.0.0.1:$PORT/index/versions" && break
    sleep 0.1
done

wave() {
    env -u SUMMERWAVE_DEPS_DOMAIN \
        HOME="$HOME_DIR" \
        MACWAVE_TEST="$TEST_ROOT" \
        SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT/index" \
        SUMMERWAVE_BOTTLE_DOMAIN="http://127.0.0.1:$PORT/bottle" \
        python3 "$BASE/lib/wave.py" "$@"
}

# -------------------- 1. 成功路径 --------------------

echo "========== 1. 成功安装：stdout 只有 NDJSON =========="

EVENTS="$WORK/events.ndjson"
ERRLOG="$WORK/stderr.txt"
if wave install hello --json-progress >"$EVENTS" 2>"$ERRLOG"; then
    pass "install --json-progress 退出码 0"
else
    fail "install --json-progress 失败；stderr 前 400 字：$(head -c 400 "$ERRLOG")"
fi

if [ -s "$EVENTS" ]; then
    pass "stdout 上有事件"
else
    fail "stdout 一个字节都没有"
fi

problems=$(python3 - "$EVENTS" <<'PY'
import json, sys

lines = [line for line in open(sys.argv[1], encoding="utf-8").read().splitlines() if line.strip()]
problems = []
events = []
for number, line in enumerate(lines, 1):
    try:
        event = json.loads(line)
    except json.JSONDecodeError as error:
        problems.append(f"第 {number} 行不是 JSON（{error}）：{line[:80]}")
        continue
    if not isinstance(event, dict) or "event" not in event:
        problems.append(f"第 {number} 行没有 event 字段：{line[:80]}")
        continue
    events.append(event)

kinds = [event["event"] for event in events]
if not events:
    problems.append("没有任何事件")
else:
    if kinds[0] != "plan":
        problems.append(f"第一条事件应当是 plan，实际是 {kinds[0]}")
    if "plan" in kinds and "steps" not in events[0]:
        problems.append("plan 事件没有 steps")
    for wanted in ("step", "progress", "done"):
        if wanted not in kinds:
            problems.append(f"缺少 {wanted} 事件（实际：{kinds}）")

progress = [event for event in events if event["event"] == "progress"]
if progress:
    if not all(event.get("total") for event in progress):
        problems.append("progress 事件的 total 为空 —— GUI 画不了进度")
    bad = [event for event in progress
           if not isinstance(event.get("percent"), int) or not 0 <= event["percent"] <= 100]
    if bad:
        problems.append(f"percent 越界或不是整数：{bad[:2]}")
else:
    problems.append("没有 progress 事件")

done = [event for event in events if event["event"] == "done"]
if done:
    if done[-1].get("package") != "hello" or done[-1].get("version") != "1.0":
        problems.append(f"done 事件内容不对：{done[-1]}")
else:
    problems.append("没有 done 事件")

if "error" in kinds:
    problems.append(f"成功安装却发了 error 事件：{[e for e in events if e['event'] == 'error'][:1]}")

print("; ".join(problems))
PY
)
if [ -z "$problems" ]; then
    pass "事件流结构正确（plan/step/progress/done，无 error）"
else
    fail "$problems"
fi

if grep -q '🌊' "$EVENTS"; then
    fail "stdout 里混进了人读的输出（含 🌊）"
else
    pass "人读的输出没有混进 stdout"
fi

if [ -x "$BASE/bin/hello" ]; then
    pass "包确实装上了（bin/hello 可执行）"
else
    fail "包没有装上（bin/hello 不存在或不可执行）"
fi

# -------------------- 2. 失败路径 --------------------

echo
echo "========== 2. 失败：error 事件 + 非 0 退出码 =========="

FAIL_LOG="$WORK/fail.ndjson"
FAIL_ERR="$WORK/fail.stderr"
wave install no_such_package_xyz --json-progress >"$FAIL_LOG" 2>"$FAIL_ERR"
RC=$?
if [ "$RC" -ne 0 ]; then
    pass "失败时退出码非 0（${RC}）"
else
    fail "失败时退出码竟然是 0"
fi

problems=$(python3 - "$FAIL_LOG" <<'PY'
import json, sys

lines = [line for line in open(sys.argv[1], encoding="utf-8").read().splitlines() if line.strip()]
problems = []
errors = []
for number, line in enumerate(lines, 1):
    try:
        event = json.loads(line)
    except json.JSONDecodeError as error:
        problems.append(f"第 {number} 行不是 JSON（{error}）：{line[:80]}")
        continue
    if event.get("event") == "error":
        errors.append(event)

if not errors:
    problems.append("没有 error 事件")
elif not errors[-1].get("message"):
    problems.append("error 事件没有 message")
elif not errors[-1].get("code"):
    problems.append("error 事件没有 code（界面只能去匹配文案）")
print("; ".join(problems))
PY
)
if [ -z "$problems" ]; then
    pass "失败时发出 error 事件，且带 message 与 code"
else
    fail "$problems"
fi

# -------------------- 3. 只读命令拒绝该旗标 --------------------

echo
echo "========== 3. list 不接受 --json-progress =========="

out=$(wave list --json-progress 2>&1)
rc=$?
if [ "$rc" -ne 0 ]; then
    pass "wave list --json-progress 被拒绝"
else
    fail "wave list --json-progress 竟然成功了：$out"
fi
case "$out" in
    *"only applies to"*) pass "提示说明它属于哪几条命令" ;;
    *) fail "提示没有说明适用范围：$out" ;;
esac

# -------------------- 4. 帮助里列出了旗标 --------------------

echo
echo "========== 4. 帮助 =========="

help_out=$(wave install --help 2>&1)
case "$help_out" in
    *"--json-progress"*) pass "install --help 列出了 --json-progress" ;;
    *) fail "install --help 没有列出 --json-progress" ;;
esac

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="
[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All --json-progress checks passed${RESET}"
