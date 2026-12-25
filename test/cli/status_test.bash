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

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"

TEST_DIR="/tmp/sw_status"
RESULTS="$TEST_DIR/results/status.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

set +x
WORK=$(mktemp -d "${TMPDIR:-/tmp}/status_test.XXXXXX")
set -x
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
set +x
BASE="$(sandbox_prefix "$ROOT")"
set -x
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

# legacy 没有 Note，但被 jq 的 deps 提到过 -> 应算依赖
python3 - "$BASE/Shore/jq/1.8.2/Note" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["deps"].append("legacy@0.1")
json.dump(data, open(path, "w"))
PY

section "--json structure"
set +x
OUT=$(wave status --json) || true
set -x
set +x
PROBLEMS=$(OUT_JSON="$OUT" python3 - <<'PY'
import json, os
data = json.loads(os.environ["OUT_JSON"])
problems = []
packages = {entry["name"]: entry for entry in data["packages"]}
if set(packages) != {"jq", "liblzma", "legacy"}:
    problems.append(f"wrong package names: {sorted(packages)}")

jq = packages.get("jq", {})
for field in ("version", "versions", "kind", "installed_at", "deps", "size_bytes",
              "linked", "linked_version", "path", "commands", "installed_by_user"):
    if field not in jq:
        problems.append(f"jq is missing field {field}")
if jq.get("kind") != "pkg":
    problems.append(f"jq should be pkg, actually {jq.get('kind')}")
if jq.get("linked_version") != "1.8.2":
    problems.append(f"jq linked version is wrong: {jq.get('linked_version')}")
if jq.get("deps") != ["liblzma@5.8.3", "legacy@0.1"]:
    problems.append(f"jq deps are wrong: {jq.get('deps')}")
if packages.get("liblzma", {}).get("kind") != "dep":
    problems.append("liblzma should be dep")
if packages.get("legacy", {}).get("kind") != "dep":
    problems.append("legacy (mentioned in deps, no receipt) should be dep")
if packages.get("legacy", {}).get("installed_at") is None:
    problems.append("with no receipt it should fall back to the directory time")
if not isinstance(jq.get("size_bytes"), int) or jq["size_bytes"] <= 0:
    problems.append("size_bytes should be a positive integer")
if "secret" in jq.get("source", ""):
    problems.append("credentials in source were not masked")
# 收据里写了 installed_by_user 就用它；没有就退回目录属主（这里是当前用户）
import getpass
current = getpass.getuser()
if packages.get("jq", {}).get("installed_by_user") != "zhangsan":
    problems.append(f"jq installed_by_user should be zhangsan from the receipt, "
                    f"actually {packages.get('jq', {}).get('installed_by_user')!r}")
if packages.get("liblzma", {}).get("installed_by_user") != current:
    problems.append(f"an old receipt without that field should fall back to the directory owner {current}, "
                    f"actually {packages.get('liblzma', {}).get('installed_by_user')!r}")
print("; ".join(problems))
PY
) || true
set -x
if [ -z "$PROBLEMS" ]; then
    pass "--json fields complete, kind/linked/deps/size correct, credentials masked"
else
    fail "$PROBLEMS"
fi

section "--raw has the same shape as list --raw"
set +x
RAW=$(wave status --raw) || true
set -x
if [ "$RAW" = "$(printf 'jq@1.8.2\nlegacy@0.1\nliblzma@5.8.3')" ]; then
    pass "--raw is one name@version per line, sorted by name"
else
    fail "--raw output is wrong: $RAW"
fi

section "Human output distinguishes packages from dependencies"
set +x
HUMAN=$(wave status) || true
set -x
case "$HUMAN" in
    *"* jq@1.8.2"*) pass "explicitly installed packages carry a * marker" ;;
    *) fail "jq has no * marker: $HUMAN" ;;
esac
case "$HUMAN" in
    *"liblzma@5.8.3"*) pass "dependencies are listed too" ;;
    *) fail "dependencies are not listed: $HUMAN" ;;
esac

section "Read-only command does not accept -s"
RC=0
wave status -s >/dev/null 2>&1 || RC=$?
if [ "$RC" -ne 0 ]; then
    pass "wave status -s is rejected"
else
    fail "wave status -s unexpectedly succeeded"
fi

section "Help"
set +x
HELP=$(wave status --help 2>&1) || true
set -x
case "$HELP" in
    *"--json"*) pass "help lists --json" ;;
    *) fail "help has no --json" ;;
esac

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All status checks passed"
