#!/bin/bash

# unarchive_test.bash
# The real extraction entry point: dispatches by extension, and `.tar.zst`
# extracts on both "Python can" and "only tar can" machines.
#
# Why it matters: this script is the only place on the install path that decides
# the format, and it had no tests before -- binary_payload_test.bash used its
# own fake extractor and only tested how the caller picks files. As a result
# ollama's Linux artifact (upstream only ships .tar.zst) silently never worked
# (issue #14).
#
# Pins four things:
#   - existing formats were not broken by the refactor (tar.gz / tar.bz2 / zip / bare .xz);
#   - `.tar.zst` and `.tzst` both extract, with byte-identical content;
#   - the caller-supplied MW_PYTHON is used, not whatever python3 is on PATH;
#   - an unknown extension fails loudly instead of returning 0 having extracted nothing.

# Pin the language so wave speaks English instead of following the developer locale.
set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8


TEST_DIR="/tmp/sw_unarchive_test"
RESULTS="$TEST_DIR/results/unarchive_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
skip() { log "SKIP: $1"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
UNARCHIVE="$REPO_DIR/pkg/unarchive.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/unarchive_test.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

if [[ ! -f "$UNARCHIVE" ]]; then
    log "FAIL: cannot find $UNARCHIVE"
    exit 1
fi

# Find a Python that can read/write zstd (3.14+). If none is available, try the
# zstd command; if neither exists, skip the zstd cases.
ZSTD_PYTHON=""
for candidate in "${PYTHON:-}" python3 /opt/macwave/python/*/bin/python3; do
    [[ -n "$candidate" ]] || continue
    command -v "$candidate" >/dev/null 2>&1 || continue
    if "$candidate" -c "from compression import zstd" >/dev/null 2>&1; then
        ZSTD_PYTHON="$candidate"
        break
    fi
done
ZSTD_CMD=$(command -v zstd 2>/dev/null || true)

# Build a small tree with fixed content.
STAGE="$WORK/stage"
mkdir -p "$STAGE/sub"
printf 'hello from unarchive\n' > "$STAGE/a.txt"
printf 'nested\n' > "$STAGE/sub/b.txt"
chmod 755 "$STAGE/a.txt"

extract() {  # extract <archive> <destination> [extra MW_PYTHON]
    local archive="$1" dest="$2" py="${3:-}"
    RC=0
    if [[ -n "$py" ]]; then
        MW_PYTHON="$py" bash "$UNARCHIVE" "$archive" "$dest" >"$WORK/out" 2>&1 || RC=$?
    else
        MW_PYTHON="${ZSTD_PYTHON:-python3}" bash "$UNARCHIVE" "$archive" "$dest" >"$WORK/out" 2>&1 || RC=$?
    fi
    OUT=$(cat "$WORK/out")
}

expect_tree() {  # expect_tree <description> <target directory>
    if [[ -f "$2/a.txt" && "$(cat "$2/a.txt")" == "hello from unarchive" \
       && -f "$2/sub/b.txt" && "$(cat "$2/sub/b.txt")" == "nested" ]]; then
        pass "$1"
    else
        fail "$1 (rc=$RC, out=$(printf '%.200s' "$OUT"))"
    fi
}

section "Existing formats are not broken"

tar -czf "$WORK/t.tar.gz" -C "$STAGE" .
extract "$WORK/t.tar.gz" "$WORK/x-gz"
expect_tree "tar.gz still extracts" "$WORK/x-gz"

tar -cjf "$WORK/t.tar.bz2" -C "$STAGE" .
extract "$WORK/t.tar.bz2" "$WORK/x-bz2"
expect_tree "tar.bz2 still extracts" "$WORK/x-bz2"

( cd "$STAGE" && zip -qr "$WORK/t.zip" . )
extract "$WORK/t.zip" "$WORK/x-zip"
expect_tree "zip still extracts" "$WORK/x-zip"

if [[ -n "$ZSTD_PYTHON" ]]; then
    "$ZSTD_PYTHON" - "$WORK/t.tar.gz" > "$WORK/t.xz" <<'PY'
import lzma, sys
sys.stdout.buffer.write(lzma.compress(open(sys.argv[1], 'rb').read()))
PY
    extract "$WORK/t.xz" "$WORK/x-xz"
    # Removing the extension of a bare .xz gives the extracted file name: t.xz -> t
    if [[ -s "$WORK/x-xz/t" ]]; then
        pass "bare .xz still extracts"
    else
        fail "bare .xz did not extract (rc=$RC, out=$(printf '%.200s' "$OUT"))"
    fi
else
    skip "bare .xz needs Python (lzma) and no usable interpreter is available"
fi

section ".tar.zst / .tzst"

make_zstd_tar() {  # make_zstd_tar <output file>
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
    expect_tree ".tar.zst extracts" "$WORK/x-zst"

    cp "$WORK/t.tar.zst" "$WORK/t.tzst"
    extract "$WORK/t.tzst" "$WORK/x-tzst"
    expect_tree ".tzst alias extracts" "$WORK/x-tzst"
else
    skip ".tar.zst needs a Python 3.14+ able to write zstd or a zstd command, and neither is available"
fi

section "The caller-supplied MW_PYTHON is used"

SHIM="$WORK/pyshim"
cat > "$SHIM" <<SHIMEOF
#!/bin/bash
# Record one hit before delegating to the real interpreter: proves unarchive.sh
# uses MW_PYTHON and not whatever python3 is on PATH.
echo "called" >> "$WORK/pyshim.log"
exec ${ZSTD_PYTHON:-python3} "\$@"
SHIMEOF
chmod +x "$SHIM"
: > "$WORK/pyshim.log"

if [[ -n "$ZSTD_PYTHON" ]] && [[ -f "$WORK/t.tar.zst" ]]; then
    extract "$WORK/t.tar.zst" "$WORK/x-shim" "$SHIM"
    if [[ -s "$WORK/pyshim.log" ]]; then
        pass "MW_PYTHON is used for extraction (no fallback to python3 on PATH)"
        expect_tree "the MW_PYTHON path extracts correct content too" "$WORK/x-shim"
    else
        fail "MW_PYTHON was not called (the script still uses bare python3)"
    fi
else
    skip "the MW_PYTHON check needs a zstd interpreter"
fi

section "An unknown extension must fail"

printf 'not an archive\n' > "$WORK/t.weird"
extract "$WORK/t.weird" "$WORK/x-weird"
if [[ "$RC" -ne 0 && "$OUT" == *"Unsupported archive format"* ]]; then
    pass "unknown extension: non-zero exit and an explanation"
else
    fail "unknown extension was not rejected (rc=$RC, out=$(printf '%.200s' "$OUT"))"
fi

section "Link guard: escaping links are refused before anything is written"

# Test both symlinks and hardlinks, not because "another format" but because:
#   - a symlink has a target path -- it can be judged afterwards too, but judging
#     before writing blocks the write-through itself;
#   - a hardlink has no target path (it is the same inode), so afterwards only
#     st_nlink can infer it -- it must be caught during extraction.

make_link_payload() {  # make_link_payload <output> <shape>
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
        pass "escaping symlink: refused during extraction"
    else
        fail "escaping symlink was not refused (rc=$RC, out=$(printf '%.160s' "$OUT"))"
    fi
    [[ ! -e "$WORK/y-esc/lib/x" ]] && pass "the refused link was not left on disk" \
        || fail "the refused link still landed on disk"

    make_link_payload "$WORK/sys.tar.zst" system_symlink
    extract "$WORK/sys.tar.zst" "$WORK/y-sys"
    if [[ "$RC" -eq 0 && -L "$WORK/y-sys/lib/ok" ]]; then
        pass "a link into /usr/lib is allowed (the exemption list applies)"
    else
        fail "a legitimate system link was wrongly refused (rc=$RC, out=$(printf '%.160s' "$OUT"))"
    fi

    make_link_payload "$WORK/hard-out.tar.zst" hardlink_outside
    extract "$WORK/hard-out.tar.zst" "$WORK/y-hard-out"
    if [[ "$RC" -ne 0 && ! -e "$WORK/y-hard-out/lib/h" ]]; then
        pass "absolute hardlink: refused during extraction and not written"
    else
        fail "absolute hardlink was not blocked (rc=$RC, out=$(printf '%.160s' "$OUT"))"
    fi

    make_link_payload "$WORK/hard-in.tar.zst" hardlink_inside
    extract "$WORK/hard-in.tar.zst" "$WORK/y-hard-in"
    if [[ "$RC" -eq 0 && -f "$WORK/y-hard-in/lib/h" ]]; then
        pass "an in-tree hardlink is allowed (do not reject normal packages)"
    else
        fail "an in-tree hardlink was wrongly refused (rc=$RC, out=$(printf '%.160s' "$OUT"))"
    fi
else
    skip "the link-guard cases need a zstd interpreter"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    log "FAIL: unarchive checks failed"
    exit 1
fi
log "All unarchive checks passed"
exit 0
