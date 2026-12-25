#!/bin/bash

# errorcode_test.bash
# 失败分类码（lib/errorcode.py）的离线回归。
#
# 为什么值得一条：图形界面靠这些码分支（「网络问题，重试」vs「索引里没这个名字，
# 用户拼错了」vs「他自己在提示里拒绝了」）。码错了不会报错，只会让界面给出
# 一条毫不相干的建议 —— 那比没有码更难查。
#
# 钉三件事：
#   1. 形状：`--json-progress` 的 error 事件一定带 code（不是只带人话）；
#   2. 分类：网络 / 索引里没有 / 命令行写错 / 用户拒绝，四种各自给出正确的码；
#   3. 词表：码不重复、每个都有说明 —— 加码时忘了写说明就会红。

# 语言：英文断言，钉住 locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8
export MACWAVE_ALLOW_UNSIGNED=1

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
PYTHON="${MACWAVE_PYTHON:-python3}"

PASSED=0
FAILED=0
pass() { echo -e "  ${GREEN}✅ $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
HTTP_PID=""
cleanup() {
    [[ -n "$HTTP_PID" ]] && kill "$HTTP_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"
mkdir -p "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='9.9.9'\n" > "$BASE/var/config.sh"

# 一个只有包名清单、没有任何版本的赝品索引：
#   · 名字在里面、但没有版本 → 走「索引里没版本清单」
#   · 名字不在里面           → 走「索引里没这个包」，也就是 E_NOT_FOUND
INDEX="$WORK/index"
mkdir -p "$INDEX"
printf 'jq\n' > "$INDEX/versions"

PORT=$("$PYTHON" - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)
( cd "$INDEX" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
HTTP_PID=$!
for _ in $(seq 1 40); do
    curl -sf -o /dev/null "http://127.0.0.1:$PORT/versions" && break
    sleep 0.1
done

# 一个确定没人监听的端口，用来制造「网络连不上」
DEAD_PORT=$("$PYTHON" - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)

wave() {
    env HOME="$WORK/home" \
        MACWAVE_TEST="$ROOT" \
        MACWAVE_ALLOW_UNSIGNED=1 \
        SUMMERWAVE_API_DOMAIN="$1" \
        "$PYTHON" "$BASE/lib/wave.py" "${@:2}" </dev/null
}

# code_of <日志> —— 取最后一条 error 事件里的 code
code_of() {
    "$PYTHON" - "$1" <<'PY'
import json, sys
codes = []
for line in open(sys.argv[1], encoding="utf-8"):
    line = line.strip()
    if not line:
        continue
    try:
        event = json.loads(line)
    except ValueError:
        continue
    if event.get("event") == "error":
        codes.append(event.get("code") or "")
print(codes[-1] if codes else "")
PY
}

check_code() {
    local label="$1" expected="$2" log="$3"
    local got
    got="$(code_of "$log")"
    if [[ "$got" == "$expected" ]]; then
        pass "$label → $expected"
    else
        fail "${label}（期望 ${expected}，实际「${got}」）"
        tail -3 "$log" | sed 's/^/      /'
    fi
}

echo "========== 1. 索引里没有这个包 =========="

LOG="$WORK/not-found.ndjson"
wave "http://127.0.0.1:$PORT" install no_such_package_xyz --json-progress >"$LOG" 2>"$WORK/err1"
check_code "包名不存在" "E_NOT_FOUND" "$LOG"

echo "========== 2. 网络连不上 =========="

LOG="$WORK/network.ndjson"
wave "http://127.0.0.1:$DEAD_PORT" install jq --json-progress --max-time=3s >"$LOG" 2>"$WORK/err2"
check_code "镜像端口没人监听" "E_NETWORK" "$LOG"

echo "========== 3. 命令行写错 =========="

LOG="$WORK/usage.ndjson"
wave "http://127.0.0.1:$PORT" install jq --bogus-flag --json-progress >"$LOG" 2>"$WORK/err3"
check_code "未知旗标" "E_USAGE" "$LOG"

LOG="$WORK/usage2.ndjson"
wave "http://127.0.0.1:$PORT" catalog extra --json >"$LOG" 2>"$WORK/err4"
# catalog 的 --json 不吃 --json-progress，靠 progressjson 收不到事件；
# 这里改用 install 的另一种写法错误：@ 后面空着
LOG="$WORK/usage3.ndjson"
wave "http://127.0.0.1:$PORT" install 'jq@' --json-progress >"$LOG" 2>"$WORK/err5"
check_code "@ 后面忘了写版本号" "E_USAGE" "$LOG"

echo "========== 4. 用户在询问里拒绝 =========="

LOG="$WORK/declined.ndjson"
# --skip-ssl 在 --json-progress 下问不到人：没有 -y 就是拒绝
wave "http://127.0.0.1:$PORT" install jq --skip-ssl --json-progress >"$LOG" 2>"$WORK/err6"
check_code "--skip-ssl 无人可问" "E_DECLINED" "$LOG"

echo "========== 5. 词表自洽 =========="

RESULT=$("$PYTHON" - "$BASE" <<'PY'
import sys
from pathlib import Path

base = Path(sys.argv[1])
sys.path[:0] = [str(base / name) for name in
                ("lib", "config", "pkg", "net", "cli", "surfboard")]
import errorcode

codes = {name: getattr(errorcode, name) for name in dir(errorcode)
         if name.isupper() and isinstance(getattr(errorcode, name), str)}
values = list(codes.values())
problems = []
if len(values) != len(set(values)):
    problems.append("码有重复：%s" % sorted(values))
for name, value in codes.items():
    if not errorcode.DESCRIPTIONS.get(value):
        problems.append(f"{name}（{value}）没有说明")
    if not value.startswith("E_"):
        problems.append(f"{name} 的码 {value} 不以 E_ 开头")
print("; ".join(problems) if problems else "ok")
PY
)
[[ "$RESULT" == "ok" ]] && pass "码不重复、都有说明、都以 E_ 开头" || fail "$RESULT"

echo "========== 6. 人话输出不受影响 =========="

out=$(wave "http://127.0.0.1:$PORT" install no_such_package_xyz 2>&1)
case "$out" in
    *"no package named"*) pass "不带 --json-progress 时仍是人话" ;;
    *) fail "人话输出变了：${out:0:120}" ;;
esac

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All error code tests passed${RESET}"
