#!/bin/bash

# resume_test.bash
# 断点续传的可靠性：续传前先剪掉可疑的尾巴，索引里的 sha256 在下载阶段就校验。
#
# 为什么需要它：慢镜像上一次下不完，续传是唯一的出路；而续传拼出来的文件是一种
# 「本地看不出、只有整包下完算完 sha256 才发现」的坏法 —— 那时整个包已经白下，
# 用户还得再跑一遍。所以这里钉住三件事：
#
#   1. 磁盘上的尾巴可能是坏的：续传前先剪掉一小段再要 Range，最终文件必须与源一致，
#      并且只重下被剪掉的那一段（不是整包）；
#   2. 剪的动作不能吃掉「这一段之前都是好的」的字节：重试十次不该白扔十份回退量；
#   3. 索引 sha256 对不上时，在下载阶段就以非零退出，不用等到解压才炸。
#
# 全程离线：本地起一个支持 Range 的小服务器，不联网、不碰真实安装树。

# 语言：英文断言，钉住 locale
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u
set +e

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/resume_test.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0

pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }

OUT=$("$PYTHON" - "$REPO_DIR" "$WORK" <<'PY' 2>&1
import hashlib
import http.server
import io
import os
import sys
import threading
from pathlib import Path

repo, work = sys.argv[1], sys.argv[2]
sys.path[:0] = [repo + "/lib", repo + "/config", repo + "/cli", repo + "/net",
                repo + "/pkg", repo + "/surfboard"]

import pkginstaller

MB = 1024 * 1024
SIZE = 3 * MB
# 可复现的伪随机内容：改一个字节 sha256 就会变，所以「文件对不对」判得死。
payload = bytes((i * 7 + 11) % 251 for i in range(SIZE))
digest = hashlib.sha256(payload).hexdigest()

served = {"bytes": 0, "starts": []}
# >0 时下一次响应只发这么多字节就断连接（模拟慢镜像上被掐断的那一轮）。
drop = {"remaining": 0}


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        start = 0
        header = self.headers.get("Range")
        if header and header.startswith("bytes="):
            start = int(header[len("bytes="):].split("-")[0])
        served["starts"].append(start)
        body = payload[start:]
        if start:
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{SIZE - 1}/{SIZE}")
        else:
            self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Accept-Ranges", "bytes")
        self.end_headers()
        if drop["remaining"]:
            cut = min(drop["remaining"], len(body))
            drop["remaining"] = 0
            self.wfile.write(body[:cut])
            self.wfile.flush()
            served["bytes"] += cut
            self.close_connection = True
            return
        self.wfile.write(body)
        served["bytes"] += len(body)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
url = "http://127.0.0.1:%d/payload.tar.gz" % server.server_address[1]


class Timeout:
    request_timeout = 10


config = {"resume": True, "proxy": None, "limit_rate": 0, "timeout": Timeout(),
          "verbose": False, "transport": "requests"}

# 回退量从实现里读，别在这里写死：调参时这里不该跟着一起改。
OV = pkginstaller.RESUME_OVERLAP


def sha256_of(path):
    return pkginstaller.sha256_of_file(path)


# ---- 1. 磁盘上的尾巴是坏的：剪掉再续，结果必须与源一致，且只重下被剪的一段 ----
good = SIZE - MB                       # 正确前缀 2 MiB
path = Path(work) / "case1.partial"
corrupt = OV // 2                      # 落在会被剪掉的那一段里
with open(path, "wb") as handle:
    handle.write(payload[:good - corrupt] + b"\x00" * corrupt)
assert path.stat().st_size == good, "fixture 应写满 2 MiB"

pkginstaller.download_file(url, path, config, "", "demo", expected_sha=digest)
served_case1 = served["bytes"]
r1 = sha256_of(path) == digest
r3 = served_case1 == SIZE - (good - OV)   # 只重下剪掉的那一段

# ---- 2. 剪尾巴不能吃掉「已知是好的」那段 ----
# 一轮只新写了 100 KiB（不到回退量），floor 必须把它整个保住。
floor_path = Path(work) / "floor.bin"
with open(floor_path, "wb") as handle:
    handle.write(b"\x01" * (5 * MB))
floor = 5 * MB - 100 * 1024
trimmed = pkginstaller.trim_partial_tail(floor_path, floor=floor)
r2 = (trimmed == floor and floor_path.stat().st_size == floor)

# ---- 3. 索引 sha256 不符：下载阶段就失败，且说清楚是内容问题 ----
bad_path = Path(work) / "case3.partial"
captured = io.StringIO()
saved, sys.stdout = sys.stdout, captured
try:
    pkginstaller.download_file(url, bad_path, config, "", "demo",
                               expected_sha="0" * 64)
    code = 0
except SystemExit as error:
    code = error.code
finally:
    sys.stdout = saved
text = captured.getvalue()
r4 = code == 1 and "does not match the sha256 in the index" in text

# ---- 4. 这一轮被掐断：靠自动重试续上，最终文件仍必须与源一致 ----
drop_path = Path(work) / "case4.partial"
before = served["bytes"]
drop["remaining"] = 1536 * 1024        # 只给 1.5 MiB 就断
pkginstaller.download_file(url, drop_path, config, "", "demo-drop",
                           expected_sha=digest)
after = served["bytes"] - before
r5 = sha256_of(drop_path) == digest
# 断了以后应当从剪过的位置接着下，而不是整包重来：总量不超过一个包 + 一次剪掉的量
r6 = after <= SIZE + MB

server.shutdown()

print("SERVED=%d" % served_case1)
print("EXPECTED=%d" % (SIZE - (good - OV)))
print("RESUMED_TOTAL=%d" % after)
print("R1=%d" % r1)   # 续传后文件与源一致
print("R2=%d" % r2)   # floor 之下不剪
print("R3=%d" % r3)   # 只重下被剪掉的那一段
print("R4=%d" % r4)   # sha 不符在下载阶段失败
print("R5=%d" % r5)   # 中断后自动重试，最终文件与源一致
print("R6=%d" % r6)   # 中断后是接着下，不是整包重来
PY
)
RC=$?

echo "$OUT" | sed -n '1,60p'

RESULT="$OUT"
check() {  # check <键> <说明>
    if [[ "$RESULT" == *"$1=1"* ]]; then
        pass "$2"
    else
        fail "$2"
    fi
}

[[ "$RC" -eq 0 ]] && pass "测试驱动本身跑完了" || fail "测试驱动异常退出（rc=${RC}）"
check R1 "续传剪掉坏尾巴后，文件与源一致"
check R2 "只剪floor之上的字节，已确认好的前缀不被重复丢弃"
check R3 "只重下被剪掉的那一段，没有整包重下"
check R4 "索引 sha256 不符时下载阶段就失败（不用等到解压）"
check R5 "这一轮被掐断后自动续上，最终文件与源一致"
check R6 "中断后是接着下，不是整包重来"

echo
echo "----------------------------------------"
echo "PASSED=$PASSED FAILED=$FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    echo -e "${RED_BOLD}🌊 FAILED${RESET}"
    exit 1
fi
echo -e "${GREEN}🌊 ALL PASSED${RESET}"
exit 0
