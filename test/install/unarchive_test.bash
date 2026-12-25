#!/bin/bash

# unarchive_test.bash
# 真正的解压入口：按扩展名分发，且 `.tar.zst` 在「Python 会 / 只有 tar 会」两种机器上都能解开。
#
# 为什么需要它：这个脚本是安装链路上唯一一处「格式判断」，而它以前没有任何测试 ——
# binary_payload_test.bash 用的是自己写的假解压脚本，只测调用方怎么挑文件。
# 结果是 ollama 的 Linux 产物（上游只发 .tar.zst）静默地永远打不出来（issue #14）。
#
# 钉住四件事：
#   1. 既有格式没被这次重构弄坏（tar.gz / tar.bz2 / zip / 裸 .xz）；
#   2. `.tar.zst` 与 `.tzst` 都能解，内容逐字节一致；
#   3. 用的是调用方给的 MW_PYTHON，而不是 PATH 上碰巧存在的 python3；
#   4. 认不出的扩展名必须明确失败，不能「什么都没解出来却返回 0」。

set -u
set +e

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
UNARCHIVE="$REPO_DIR/pkg/unarchive.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/unarchive_test.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0
pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }
skip() { echo "🌊 SKIP: $1"; }

[[ -f "$UNARCHIVE" ]] || { echo "找不到 $UNARCHIVE"; exit 1; }

# 找一个能读写 zstd 的 Python（3.14+）。找不到就试 zstd 命令，都找不到则跳过 zstd 案例。
ZSTD_PYTHON=""
for candidate in "${PYTHON:-}" python3 /opt/macwave/python/*/bin/python3; do
    [[ -n "$candidate" ]] || continue
    command -v "$candidate" >/dev/null 2>&1 || continue
    if "$candidate" -c "from compression import zstd" >/dev/null 2>&1; then
        ZSTD_PYTHON="$candidate"
        break
    fi
done
ZSTD_CMD=$(command -v zstd 2>/dev/null)

# 造一棵内容固定的小树
STAGE="$WORK/stage"
mkdir -p "$STAGE/sub"
printf 'hello from unarchive\n' > "$STAGE/a.txt"
printf 'nested\n' > "$STAGE/sub/b.txt"
chmod 755 "$STAGE/a.txt"

extract() {  # extract <压缩包> <目标目录> [额外的 MW_PYTHON]
    local archive="$1" dest="$2" py="${3:-}"
    if [[ -n "$py" ]]; then
        MW_PYTHON="$py" bash "$UNARCHIVE" "$archive" "$dest" >"$WORK/out" 2>&1
    else
        MW_PYTHON="${ZSTD_PYTHON:-python3}" bash "$UNARCHIVE" "$archive" "$dest" >"$WORK/out" 2>&1
    fi
    RC=$?
    OUT=$(cat "$WORK/out")
}

expect_tree() {  # expect_tree <目标目录> <说明>
    if [[ -f "$2/a.txt" && "$(cat "$2/a.txt")" == "hello from unarchive" \
       && -f "$2/sub/b.txt" && "$(cat "$2/sub/b.txt")" == "nested" ]]; then
        pass "$1"
    else
        fail "$1（rc=$RC, out=$(printf '%.200s' "$OUT")）"
    fi
}

echo "========== 1. 既有格式没被弄坏 =========="

tar -czf "$WORK/t.tar.gz" -C "$STAGE" .
extract "$WORK/t.tar.gz" "$WORK/x-gz"
expect_tree "tar.gz 仍然能解" "$WORK/x-gz"

tar -cjf "$WORK/t.tar.bz2" -C "$STAGE" .
extract "$WORK/t.tar.bz2" "$WORK/x-bz2"
expect_tree "tar.bz2 仍然能解" "$WORK/x-bz2"

( cd "$STAGE" && zip -qr "$WORK/t.zip" . )
extract "$WORK/t.zip" "$WORK/x-zip"
expect_tree "zip 仍然能解" "$WORK/x-zip"

if [[ -n "$ZSTD_PYTHON" ]]; then
    "$ZSTD_PYTHON" - "$WORK/t.tar.gz" > "$WORK/t.xz" <<'PY'
import lzma, sys
sys.stdout.buffer.write(lzma.compress(open(sys.argv[1], 'rb').read()))
PY
    extract "$WORK/t.xz" "$WORK/x-xz"
    # 裸 .xz 去掉后缀就是解出来的文件名：t.xz → t
    if [[ -s "$WORK/x-xz/t" ]]; then
        pass "裸 .xz 仍然能解"
    else
        fail "裸 .xz 解不出来（rc=$RC, out=$(printf '%.200s' "$OUT")）"
    fi
else
    skip "裸 .xz 需要 Python（lzma），本机没有可用解释器"
fi

echo
echo "========== 2. .tar.zst / .tzst =========="

make_zstd_tar() {  # make_zstd_tar <输出文件>
    if [[ -n "$ZSTD_PYTHON" ]]; then
        tar -cf "$WORK/plain.tar" -C "$STAGE" .
        "$ZSTD_PYTHON" - "$WORK/plain.tar" > "$1" <<'PY'
import sys
from compression import zstd
sys.stdout.buffer.write(zstd.compress(open(sys.argv[1], 'rb').read()))
PY
        return $?
    fi
    if [[ -n "$ZSTD_CMD" ]]; then
        tar -cf - -C "$STAGE" . | "$ZSTD_CMD" -q -o "$1"
        return $?
    fi
    return 1
}

if make_zstd_tar "$WORK/t.tar.zst"; then
    extract "$WORK/t.tar.zst" "$WORK/x-zst"
    expect_tree ".tar.zst 能解" "$WORK/x-zst"

    cp "$WORK/t.tar.zst" "$WORK/t.tzst"
    extract "$WORK/t.tzst" "$WORK/x-tzst"
    expect_tree ".tzst 别名能解" "$WORK/x-tzst"
else
    skip ".tar.zst 需要能写 zstd 的 Python 3.14+ 或 zstd 命令，本机都没有"
fi

echo
echo "========== 3. 用的是调用方给的 MW_PYTHON =========="

SHIM="$WORK/pyshim"
cat > "$SHIM" <<SHIMEOF
#!/bin/bash
# 记一笔再转给真解释器：证明 unarchive.sh 用的是 MW_PYTHON，不是 PATH 上的 python3
echo "called" >> "$WORK/pyshim.log"
exec ${ZSTD_PYTHON:-python3} "\$@"
SHIMEOF
chmod +x "$SHIM"
: > "$WORK/pyshim.log"

if [[ -n "$ZSTD_PYTHON" ]] && [[ -f "$WORK/t.tar.zst" ]]; then
    extract "$WORK/t.tar.zst" "$WORK/x-shim" "$SHIM"
    if [[ -s "$WORK/pyshim.log" ]]; then
        pass "MW_PYTHON 被用来解压（没有绕回 PATH 上的 python3）"
        expect_tree "MW_PYTHON 那条路解出来的内容也对" "$WORK/x-shim"
    else
        fail "MW_PYTHON 没有被调用（脚本还在用裸 python3）"
    fi
else
    skip "MW_PYTHON 检查需要 zstd 解释器"
fi

echo
echo "========== 4. 认不出的扩展名必须失败 =========="

printf 'not an archive\n' > "$WORK/t.weird"
extract "$WORK/t.weird" "$WORK/x-weird"
if [[ "$RC" -ne 0 && "$OUT" == *"Unsupported archive format"* ]]; then
    pass "未知扩展名：非零退出并说明原因"
else
    fail "未知扩展名没有被拒绝（rc=$RC, out=$(printf '%.200s' "$OUT")）"
fi

echo
echo "========== 5. 链接守卫：越界的在落盘前就拒 =========="

# 软链接与硬链接都要测，但不是因为「多一种格式」：
#   · symlink 有目标路径 —— 事后也能判，落盘前判是为了挡「写穿」；
#   · hardlink 没有目标路径（就是同一个 inode），事后只能靠 st_nlink 反推，
#     所以必须在解压时拦。

make_link_payload() {  # make_link_payload <输出> <形状>
    "$ZSTD_PYTHON" - "$1" "$2" <<'PY'
import io, sys, tarfile
from compression import zstd

out, shape = sys.argv[1], sys.argv[2]
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w") as tar:
    if shape == "escape_symlink":
        m = tarfile.TarInfo("lib/x"); m.type = tarfile.SYMTYPE
        m.linkname = "/etc/hosts"; tar.addfile(m)
    elif shape == "system_symlink":
        m = tarfile.TarInfo("lib/ok"); m.type = tarfile.SYMTYPE
        m.linkname = "/usr/lib/libSystem.B.dylib"; tar.addfile(m)
    elif shape == "hardlink_outside":
        m = tarfile.TarInfo("lib/a"); data = b"payload"; m.size = len(data)
        tar.addfile(m, io.BytesIO(data))
        h = tarfile.TarInfo("lib/h"); h.type = tarfile.LNKTYPE
        h.linkname = "/etc/hosts"; tar.addfile(h)
    elif shape == "hardlink_inside":
        m = tarfile.TarInfo("lib/a"); data = b"payload"; m.size = len(data)
        tar.addfile(m, io.BytesIO(data))
        h = tarfile.TarInfo("lib/h"); h.type = tarfile.LNKTYPE
        h.linkname = "lib/a"; tar.addfile(h)
open(out, "wb").write(zstd.compress(buf.getvalue()))
PY
}

if [[ -n "$ZSTD_PYTHON" ]]; then
    make_link_payload "$WORK/esc.tar.zst" escape_symlink
    extract "$WORK/esc.tar.zst" "$WORK/y-esc"
    if [[ "$RC" -ne 0 ]]; then
        pass "越界符号链接：解压期直接拒绝"
    else
        fail "越界符号链接没被拒绝（rc=$RC, out=$(printf '%.160s' "$OUT")）"
    fi
    [[ ! -e "$WORK/y-esc/lib/x" ]] && pass "拒绝后没有把那条链接留在盘上" \
        || fail "拒绝后链接仍然落地"

    make_link_payload "$WORK/sys.tar.zst" system_symlink
    extract "$WORK/sys.tar.zst" "$WORK/y-sys"
    if [[ "$RC" -eq 0 && -L "$WORK/y-sys/lib/ok" ]]; then
        pass "指向 /usr/lib 的链接照常放行（豁免清单生效）"
    else
        fail "合法系统链接被误拒（rc=$RC, out=$(printf '%.160s' "$OUT")）"
    fi

    make_link_payload "$WORK/hard-out.tar.zst" hardlink_outside
    extract "$WORK/hard-out.tar.zst" "$WORK/y-hard-out"
    if [[ "$RC" -ne 0 && ! -e "$WORK/y-hard-out/lib/h" ]]; then
        pass "绝对硬链接：解压期拒绝，且没有落地"
    else
        fail "绝对硬链接没被拦（rc=$RC, out=$(printf '%.160s' "$OUT")）"
    fi

    make_link_payload "$WORK/hard-in.tar.zst" hardlink_inside
    extract "$WORK/hard-in.tar.zst" "$WORK/y-hard-in"
    if [[ "$RC" -eq 0 && -f "$WORK/y-hard-in/lib/h" ]]; then
        pass "树内硬链接照常放行（不能把正常的包一起拒了）"
    else
        fail "树内硬链接被误拒（rc=$RC, out=$(printf '%.160s' "$OUT")）"
    fi
else
    skip "链接守卫用例需要 zstd 解释器"
fi

echo
echo "----------------------------------------"
echo "PASSED=$PASSED FAILED=$FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    echo -e "${RED_BOLD}🌊 FAILED${RESET}"
    exit 1
fi
echo -e "${GREEN}🌊 ALL PASSED${RESET}"
exit 0
