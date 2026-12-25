#!/bin/bash

# stage_audit_test.bash
# Offline regression for the pre-upload audit (scripts/stage_audit.py).
#
# Why a dedicated test: the audit inspects **upstream artifacts**, not our own
# builds. We do not know what upstream baked into the binaries, so every kind of
# dirt needs its own assertion -- miss one and that dirt passes silently until it
# blows up on a user's machine ("install succeeds" is always healthy).
#
# Covers two kinds of rules:
#   ERROR (breaks) -- dangling symlinks, missing exec bit under bin/, unreplaced
#                     conda placeholders, Mach-O referencing a build-machine absolute path
#   WARN (dirty)   -- upstream metadata info/, .pyc, .la, .DS_Store, build-machine
#                     path strings, empty directories
# Plus smoke: "runs" and "dyld failure" must be distinguishable.
#
# Needs clang and otool (bundled with macOS). If either is missing the whole test
# is skipped, not failed.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8
export LC_ALL=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"
AUDIT="$REPO_DIR/scripts/stage_audit.py"

TEST_DIR="/tmp/sw_stage_audit"
RESULTS="$TEST_DIR/results/stage_audit.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected '$3', got '$2')"; fi; }

# Decode ASCII unicode-escape text into the real string, so this file stays ASCII
decode() {
    "$PYTHON" -c 'import sys; sys.stdout.write(bytes(sys.argv[1], "ascii").decode("unicode_escape"))' "$1"
}
contains() { if [[ "$2" == *"$(decode "$3")"* ]]; then pass "$1"; else fail "$1 (output does not contain the expected text)"; fi; }
absent() { if [[ "$2" != *"$(decode "$3")"* ]]; then pass "$1"; else fail "$1 (output must not contain the expected text)"; fi; }

if ! command -v clang >/dev/null 2>&1 || ! command -v otool >/dev/null 2>&1; then
    log "SKIP: clang and otool are required"
    section "Summary"
    log "Passed: 0"
    log "Failed: 0"
    exit 0
fi

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# Build a minimal but complete stage: Shore/<name>/<version>/bin/<name>
new_stage() {
    local stage="$1"
    mkdir -p "$stage/Shore/foo/1.0/bin"
    printf '#!/bin/sh\necho foo 1.0\n' > "$stage/Shore/foo/1.0/bin/foo"
    chmod +x "$stage/Shore/foo/1.0/bin/foo"
}

run_audit() {  # run_audit <stage-or-archive>; results in OUT / RC
    local rc=0
    if [[ -d "$1" ]]; then
        OUT="$("$PYTHON" "$AUDIT" --stage "$1" 2>&1)" || rc=$?
    else
        OUT="$("$PYTHON" "$AUDIT" --archive "$1" 2>&1)" || rc=$?
    fi
    RC=$rc
}

section "Clean tree"
S="$WORK/clean"; new_stage "$S"
run_audit "$S"
check "clean tree exit code 0" "$RC" "0"
contains "clean tree reports clean" "$OUT" "clean"
absent "clean tree has no ERROR" "$OUT" "ERROR"

echo ""
section "ERROR: dangling symlink"
S="$WORK/dangling"; new_stage "$S"
ln -s ../../../nowhere "$S/Shore/foo/1.0/bin/gone"
run_audit "$S"
check "dangling link exit code nonzero" "$RC" "1"
contains "catches the dangling link" "$OUT" '\u60ac\u7a7a\u7b26\u53f7\u94fe\u63a5'

echo ""
section "ERROR: missing exec bit under bin/"
S="$WORK/noexec"; new_stage "$S"
printf '#!/bin/sh\n' > "$S/Shore/foo/1.0/bin/nox"
chmod -x "$S/Shore/foo/1.0/bin/nox"
run_audit "$S"
check "missing exec bit exit code nonzero" "$RC" "1"
contains "catches the missing exec bit" "$OUT" 'bin/ \u4e0b\u6ca1\u6709\u6267\u884c\u4f4d'

echo ""
section "ERROR: unreplaced conda placeholder"
S="$WORK/placeholder"; new_stage "$S"
mkdir -p "$S/Shore/foo/1.0/lib/pkgconfig"
printf 'prefix=_h_env_placehold_xxxxxxxxxxxxxxxxxxxx\n' \
    > "$S/Shore/foo/1.0/lib/pkgconfig/foo.pc"
run_audit "$S"
check "placeholder residue exit code nonzero" "$RC" "1"
contains "catches the placeholder" "$OUT" 'conda \u5360\u4f4d\u7b26\u6ca1\u66ff\u6362'

echo ""
section "ERROR: Mach-O references a build-machine absolute path"
S="$WORK/machoref"; new_stage "$S"
mkdir -p "$S/Shore/foo/1.0/lib"
clang -dynamiclib -o "$S/Shore/foo/1.0/lib/libbad.dylib" -x c - <<'EOF' 2>/dev/null || true
int probe(void) { return 1; }
EOF
install_name_tool -id /opt/anaconda3/lib/libbad.dylib "$S/Shore/foo/1.0/lib/libbad.dylib" 2>/dev/null || true
run_audit "$S"
check "absolute path reference exit code nonzero" "$RC" "1"
contains "catches the Mach-O build-machine path" "$OUT" 'Mach-O \u5f15\u7528\u6784\u5efa\u673a\u7edd\u5bf9\u8def\u5f84'

echo ""
section "WARN: upstream metadata and caches (warn only, does not block)"
S="$WORK/junk"; new_stage "$S"
mkdir -p "$S/Shore/foo/1.0/info" "$S/Shore/foo/1.0/lib/__pycache__"
printf '{}' > "$S/Shore/foo/1.0/info/index.json"
printf 'x' > "$S/Shore/foo/1.0/lib/x.la"
printf 'x' > "$S/Shore/foo/1.0/lib/__pycache__/a.cpython-314.pyc"
printf 'x' > "$S/Shore/foo/1.0/.DS_Store"
run_audit "$S"
check "WARN-only exit code 0" "$RC" "0"
contains "reports info/" "$OUT" 'conda \u5143\u6570\u636e info/'
contains "reports .la" "$OUT" "libtool .la"
contains "reports .DS_Store" "$OUT" 'Finder \u5783\u573e'
contains "reports bytecode cache" "$OUT" '\u5b57\u8282\u7801\u7f13\u5b58'
absent "__pycache__ does not report each pyc individually" "$OUT" "a.cpython-314.pyc"

echo ""
section "WARN: empty directories and build-machine path strings"
S="$WORK/paths"; new_stage "$S"
mkdir -p "$S/Shore/foo/1.0/emptydir" "$S/Shore/foo/1.0/lib/pkgconfig"
printf 'prefix=/opt/anaconda3/conda-bld/foo_1/work\n' \
    > "$S/Shore/foo/1.0/lib/pkgconfig/foo.pc"
run_audit "$S"
check "build-machine path is only WARN (exit code 0)" "$RC" "0"
contains "reports empty directory" "$OUT" '\u7a7a\u76ee\u5f55'
contains "reports build-machine path" "$OUT" '\u6784\u5efa\u673a\u8def\u5f84'

echo ""
section "Archive mode and directory mode agree"
S="$WORK/arc"; new_stage "$S"
mkdir -p "$S/Shore/foo/1.0/info"
printf '{}' > "$S/Shore/foo/1.0/info/index.json"
ln -s ../../../nowhere "$S/Shore/foo/1.0/bin/gone"
( cd "$S" && tar -cjf "$WORK/bad.tar.bz2" . ) 2>/dev/null || true
run_audit "$WORK/bad.tar.bz2"
check "catches the dangling link in an archive too" "$RC" "1"
contains "archive reports the dangling link" "$OUT" '\u60ac\u7a7a\u7b26\u53f7\u94fe\u63a5'
contains "archive reports info/" "$OUT" 'conda \u5143\u6570\u636e info/'

echo ""
section "ERROR: _RELOCATED marker still in the artifact"
# Real incident: trollrestore installed and then ran `@loader_path: command not found` --
# what got installed was this 13-byte text line. repack() must exclude it; if it
# cannot, the audit must go red at this step.
S="$WORK/marker"; new_stage "$S"
printf '@loader_path\n' > "$S/_RELOCATED"
( cd "$S" && tar -cjf "$WORK/marker.tar.bz2" . ) 2>/dev/null || true
run_audit "$WORK/marker.tar.bz2"
check "_RELOCATED in an archive exit code nonzero" "$RC" "1"
contains "catches the repack marker" "$OUT" '\u91cd\u6253\u5305\u6807\u8bb0'
run_audit "$S"
check "the same marker in a staging tree is not a defect (it is an intermediate)" "$RC" "0"

echo ""
section "Chained symlinks are not dangling (conda libzstd has three layers)"
S="$WORK/chain"; new_stage "$S"
mkdir -p "$S/Shore/foo/1.0/lib"
printf 'x' > "$S/Shore/foo/1.0/lib/libfoo.1.5.7.dylib"
ln -s libfoo.1.5.7.dylib "$S/Shore/foo/1.0/lib/libfoo.1.dylib"
ln -s libfoo.1.dylib "$S/Shore/foo/1.0/lib/libfoo.dylib"
run_audit "$S"
check "chained links are not misjudged dangling (exit code 0)" "$RC" "0"
absent "no dangling symlink error" "$OUT" '\u60ac\u7a7a\u7b26\u53f7\u94fe\u63a5'
ln -s libloop.dylib "$S/Shore/foo/1.0/lib/libloop.dylib"
run_audit "$S"
check "a self-referential loop is still caught" "$RC" "1"
contains "reports the loop" "$OUT" '\u7b26\u53f7\u94fe\u63a5\u6210\u73af'

echo ""
section "Paths through directory symlinks are not dangling (icu 79.1 has lib/icu/current)"
S="$WORK/dirsym"; new_stage "$S"
mkdir -p "$S/Shore/icu/79.1/lib/icu/79.1"
printf 'x' > "$S/Shore/icu/79.1/lib/icu/79.1/pkgdata.inc"
ln -s 79.1 "$S/Shore/icu/79.1/lib/icu/current"
ln -s current/pkgdata.inc "$S/Shore/icu/79.1/lib/icu/pkgdata.inc"
run_audit "$S"
check "directory symlinks are not misjudged dangling (exit code 0)" "$RC" "0"
absent "no dangling symlink error" "$OUT" '\u60ac\u7a7a\u7b26\u53f7\u94fe\u63a5'

echo ""
section "Smoke: classification logic (ok / dyld-error / timeout)"
S="$WORK/smoke"; new_stage "$S"
clang -o "$S/Shore/foo/1.0/bin/real" -x c - <<'EOF' 2>/dev/null || true
#include <stdio.h>
int main(void) { printf("real 1.0\n"); return 0; }
EOF
# A real dyld failure cannot be reproduced reliably here: referencing a missing
# dylib hangs amfid evaluation (waiting on a system service in the sandbox),
# showing up as a timeout instead of an error. So this tests the **classifier**:
# output containing a dyld marker must be classified dyld-error, not ok.
printf '#!/bin/sh\necho "dyld: Library not loaded: /opt/anaconda3/lib/libnope.dylib" >&2\nexit 134\n' \
    > "$S/Shore/foo/1.0/bin/broken"
chmod +x "$S/Shore/foo/1.0/bin/broken"
printf '#!/bin/sh\nsleep 30\n' > "$S/Shore/foo/1.0/bin/slow"
chmod +x "$S/Shore/foo/1.0/bin/slow"
OUT="$("$PYTHON" - "$S" "$AUDIT" <<'PYEOF'
import json, sys
sys.path.insert(0, sys.argv[2].rsplit("/", 1)[0])
import stage_audit
print(json.dumps(stage_audit.smoke(sys.argv[1], timeout=1), ensure_ascii=False))
PYEOF
)"
contains "smoke catches the dyld failure" "$OUT" '"status": "dyld-error"'
contains "smoke passes the runnable one" "$OUT" '"status": "ok"'
contains "smoke classifies the hung one as timeout" "$OUT" '"status": "timeout"'

# Help text containing "Uni**code signature** byte sequence" must not be treated as
# a signature failure: the short marker `code signature` matched this normal text,
# so ICU's genbrk became dyld-error and the whole cmake package failed
# (2026-12-03).
printf '#!/bin/sh\necho "If the rule file does not have a Unicode signature byte sequence"\nexit 1\n' \
    > "$S/Shore/foo/1.0/bin/helpful"
chmod +x "$S/Shore/foo/1.0/bin/helpful"
OUT2="$("$PYTHON" - "$S" "$AUDIT" <<'PYEOF'
import json, sys
sys.path.insert(0, sys.argv[2].rsplit("/", 1)[0])
import stage_audit
rows = {r["path"]: r["status"] for r in stage_audit.smoke(sys.argv[1], timeout=1)}
print(json.dumps(rows, ensure_ascii=False))
PYEOF
)"
contains "Unicode signature in help text is not a signature failure" \
    "$OUT2" '"Shore/foo/1.0/bin/helpful": "ok"'

section "Single-file artifacts (no bin/) are smoke tested too"
S="$WORK/single"; mkdir -p "$S/Shore/bar/2.0"
clang -o "$S/Shore/bar/2.0/bar" -x c - <<'EOF' 2>/dev/null || true
#include <stdio.h>
int main(void) { printf("bar 2.0\n"); return 0; }
EOF
OUT="$(cd "$S" && "$PYTHON" "$AUDIT" --stage "$S" --smoke --json 2>&1)"
contains "executables at the version directory root are run too" "$OUT" 'Shore/bar/2.0/bar'
contains "single-file artifact smoke passes" "$OUT" '"status": "ok"'

echo ""
section "Smoke skips scripts whose shebang points at the build machine (c_rehash case)"
S="$WORK/script"; new_stage "$S"
# conda's perl script shebang points at perl in the build machine croot -- that
# interpreter does not exist on the user's machine and must not trip "artifact
# cannot start" and abort the whole repack
printf '#!%s\n' "$WORK/no-such-perl/bin/perl" > "$S/Shore/foo/1.0/bin/c_rehash"
chmod +x "$S/Shore/foo/1.0/bin/c_rehash"
printf '#!/bin/sh\necho good 1.0\n' > "$S/Shore/foo/1.0/bin/good"
chmod +x "$S/Shore/foo/1.0/bin/good"
OUT="$("$PYTHON" - "$S" "$AUDIT" <<'PYEOF'
import json, sys
sys.path.insert(0, sys.argv[2].rsplit("/", 1)[0])
import stage_audit
print(json.dumps(stage_audit.smoke(sys.argv[1], timeout=1), ensure_ascii=False))
PYEOF
)"
contains "scripts with a build-machine interpreter are skipped" "$OUT" '"status": "skipped-script"'
absent "skipped scripts are not disguised as exec-failed" "$OUT" '"status": "exec-failed"'
contains "scripts whose interpreter exists are smoke tested as usual" "$OUT" '"status": "ok"'

echo ""
section "Universal (fat) binaries: architecture header lines are not dependencies"
# otool -L prints a "<full path> (architecture <arch>):" header line for each slice
# of a fat binary; dependency lines are tab-indented. The old code only dropped the
# first line, so the second slice's header was treated as a dependency pointing at
# a build-machine absolute path -- universal artifacts like ninja / ccache /
# fastfetch were all rejected by the gate despite having no absolute references.
OUT="$("$PYTHON" - "$REPO_DIR/scripts" <<'PYEOF'
import sys
sys.path.insert(0, sys.argv[1])
import stage_audit
fat = (
    "/var/folders/x/stage/Shore/ninja/1.13.2/ninja (architecture x86_64):\n"
    "\t/usr/lib/libc++.1.dylib (compatibility version 1.0.0, current version 1600.157.0)\n"
    "/var/folders/x/stage/Shore/ninja/1.13.2/ninja (architecture arm64):\n"
    "\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1336.61.1)\n"
)
refs = stage_audit._macho_dependencies(fat)
print("|".join(refs))
print("flagged:", any(stage_audit._is_build_path_ref(r) for r in refs))
bad = (
    "/tmp/stage/lib/libfoo.dylib:\n"
    "\t/opt/build/deps/lib/libbuilt.dylib (compatibility version 1.0.0, current version 1.0.0)\n"
)
print("bad flagged:", any(stage_audit._is_build_path_ref(r) for r in stage_audit._macho_dependencies(bad)))
PYEOF
)"
contains "fat binaries only read tab-indented dependency lines" "$OUT" '/usr/lib/libc++.1.dylib|/usr/lib/libSystem.B.dylib'
contains "fat binaries are not misjudged as build-machine references" "$OUT" 'flagged: False'
contains "a real build-machine absolute path is still blocked" "$OUT" 'bad flagged: True'

echo ""
section "Classification of Apple-bundled third-party libraries"
RC=0
OUT="$("$PYTHON" - "$REPO_DIR/scripts" <<'PYEOF'
import sys
sys.path.insert(0, sys.argv[1])
import stage_audit
checks = [
    ("/usr/lib/libz.1.dylib", "zlib"),
    ("/usr/lib/libiconv.2.dylib", "libiconv"),
    ("/usr/lib/libcurl.4.dylib", "libcurl"),
    ("/usr/lib/libexpat.1.dylib", "libexpat"),
    ("/usr/lib/libncurses.5.4.dylib", "ncurses"),
]
for ref, package in checks:
    got = stage_audit.system_library_replacement(ref)
    print(f"{ref} -> {got}")
    assert got == package, (ref, got, package)
assert stage_audit.is_system_abi_ref("/usr/lib/libSystem.B.dylib")
assert stage_audit.is_system_abi_ref("/usr/lib/libc++.1.dylib")
assert not stage_audit.is_system_abi_ref("/usr/lib/libz.1.dylib")
assert not stage_audit.system_library_replacement("/usr/lib/libSystem.B.dylib")
print("policy: ok")
PYEOF
)" || RC=$?
contains "libz maps to SeaLane zlib" "$OUT" '/usr/lib/libz.1.dylib -> zlib'
contains "libiconv maps to SeaLane libiconv" "$OUT" '/usr/lib/libiconv.2.dylib -> libiconv'
contains "libcurl maps to SeaLane libcurl" "$OUT" '/usr/lib/libcurl.4.dylib -> libcurl'
contains "system ABI is not misjudged" "$OUT" 'policy: ok'

echo ""
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ $FAILED -eq 0 ]] || exit 1
