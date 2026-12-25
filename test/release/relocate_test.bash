#!/bin/bash

# relocate_test.bash
# Regression for `scripts/relocate_rpath.py` criteria: what reference counts as
# "already in place".
#
# Why a dedicated test: this criterion is both a **gate** (refuse to package on
# failure) and a **skip condition** (do not rewrite when it passes). Too broad and
# bad artifacts slip through silently -- e.g. the old bottle's
# `@loader_path/../../../deps/ncurses/ncurses@6.6/lib/...`: the prefix is
# @loader_path (looks "position independent"), but that deps/ tree no longer
# exists in 0.1.0, so at rebuild time it was treated as "in place" and users got
# "Library not loaded" after install.
#
# Offline: the criterion is pure path math, no real Mach-O needed; temporary
# directories pose "target present / target absent" trees and call the functions.

set -eEuo pipefail
set -x

# Pin the language: wave switches to Chinese from locale / system preference, so
# English assertions would drift with the developer's system language (all red on
# a Chinese Mac). The language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

TEST_DIR="/tmp/sw_relocate"
RESULTS="$TEST_DIR/results/relocate.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected $3, got $2)"; fi; }

PYTHON="${MACWAVE_PYTHON:-python3}"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# Pose a 0.1.0 runtime tree and a "4.x old tree" reference
mkdir -p "$WORK/root/Shore/htop/3.5.3/bin" "$WORK/root/Shore/ncurses/6.6/lib"
: > "$WORK/root/Shore/ncurses/6.6/lib/libncursesw.6.dylib"
HT=("$WORK/root/Shore/htop/3.5.3/bin/htop")

section "Position independence criteria"

OUTPUT="$("$PYTHON" - "$REPO_DIR" "${HT[0]}" <<'PYEOF'
import sys
repo, file_path = sys.argv[1], sys.argv[2]
sys.path.insert(0, f"{repo}/scripts")
import importlib.util
spec = importlib.util.spec_from_file_location("reloc", f"{repo}/scripts/relocate_rpath.py")
reloc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reloc)

cases = [
    # (reference, expected "already in place", description)
    ("@loader_path/../../../ncurses/6.6/lib/libncursesw.6.dylib", True,  "new layout, target exists"),
    ("@loader_path/../../../deps/ncurses/ncurses@6.6/lib/libncursesw.6.dylib", False,
                                                                          "old layout, target absent"),
    # Writing an extra Shore layer points wrong (this prefix is relative to the staging root, not absolute)
    ("@loader_path/../../../Shore/ncurses/6.6/lib/libncursesw.6.dylib", False,
                                                                          "extra Shore layer points wrong"),
    ("@loader_path/../lib/libmissing.dylib", False,                      "in-package target absent"),
    ("@executable_path/../lib/x.dylib", True,                            "runtime base, allowed at build time"),
    ("/usr/lib/libSystem.B.dylib", False,                                "system library is not 'in place' (caller skips separately)"),
]
for ref, expect, why in cases:
    got = reloc.is_position_independent(ref, file_path)
    print(f"{'OK' if got == expect else 'BAD'}\t{why}\t{got}")
PYEOF
)"

BAD="$(printf '%s\n' "$OUTPUT" | grep -c '^BAD' || true)"
check "all six criteria correct" "$BAD" "0"
printf '%s\n' "$OUTPUT" | grep '^BAD' | while IFS=$'\t' read -r _ why got; do
    echo "   FAIL: $why -> $got"
done || true

# Old references must be rewritten to the matching one: plan() emits a change action
mkdir -p "$WORK/root2/Shore/ncurses/6.6/lib"
: > "$WORK/root2/Shore/ncurses/6.6/lib/libncursesw.6.dylib"
echo ""
section "Symlinks (soname) also count as present in the tree"
# conda artifacts reference the soname libz.1.dylib while the real file is
# libz.1.2.13.dylib -- indexing only real filenames would mark every versioned
# dylib as a missing dependency.
mkdir -p "$WORK/soname/Shore/zlib/1.2.13/lib"
printf '\xcf\xfa\xed\xfe0000' > "$WORK/soname/Shore/zlib/1.2.13/lib/libz.1.2.13.dylib"
ln -s libz.1.2.13.dylib "$WORK/soname/Shore/zlib/1.2.13/lib/libz.1.dylib"

INDEX_OUT="$("$PYTHON" - "$REPO_DIR" "$WORK/soname" <<'PYEOF'
import sys
repo, root = sys.argv[1], sys.argv[2]
import importlib.util
spec = importlib.util.spec_from_file_location("reloc", f"{repo}/scripts/relocate_rpath.py")
reloc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reloc)
index = reloc.build_index(root)
print("soname:", "libz.1.dylib" in index)
print('real:', 'libz.1.2.13.dylib' in index)
PYEOF
)"
check "soname (symlink name) enters the index" "$(printf '%s\n' "$INDEX_OUT" | grep '^soname:' | awk '{print $2}')" "True"
check "the real filename is in the index too" "$(printf '%s\n' "$INDEX_OUT" | grep '^real:' | awk '{print $2}')" "True"

echo ""
section "plan() really intends to rewrite old references"
grep -q 'if ref == current_id' "$REPO_DIR/scripts/relocate_rpath.py" \
    && pass "plan()'s rewrite branch is still there" || fail "plan() structure changed, this test must follow"
grep -q 'os.path.exists(target)' "$REPO_DIR/scripts/relocate_rpath.py" \
    && pass "the criterion includes an existence check (not just the prefix)" || fail "the criterion fell back to prefix-only again"

echo ""
section "Two misjudgements: duplicate dylibs and universal executables"

# 1. `otool -D` on a **universal executable without LC_ID_DYLIB** only prints the header
#    (`<path> (architecture <arch>):`); the old implementation took the second line ->
#    treated the filename as the id, so the plan got an extra -id rewrite and --check
#    rejected packaging on that fake id (ollama / llama-server / llama-quantize hit
#    exactly this).
# 2. For `@rpath/libmlx.dylib`-style duplicate references the old implementation
#    always reported ambiguous, but ollama's v3/v4 backends are supposed to find
#    their own copy.

if command -v clang >/dev/null 2>&1; then
    mkdir -p "$WORK/uni"
    printf 'int main(void){return 0;}\n' > "$WORK/uni/m.c"
    clang -arch arm64 -arch x86_64 -o "$WORK/uni/exe" "$WORK/uni/m.c" 2>/dev/null || true
    clang -arch arm64 -o "$WORK/uni/thin" "$WORK/uni/m.c" 2>/dev/null || true
    clang -arch arm64 -dynamiclib -install_name @rpath/libfoo.dylib \
        -o "$WORK/uni/libfoo.dylib" "$WORK/uni/m.c" 2>/dev/null || true

    ID_OUT="$("$PYTHON" - "$REPO_DIR" "$WORK/uni" <<'PYEOF'
import sys
repo, base = sys.argv[1], sys.argv[2]
import importlib.util
spec = importlib.util.spec_from_file_location("reloc", f"{repo}/scripts/relocate_rpath.py")
reloc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reloc)
print("universal_exe_id:", repr(reloc.dylib_id(f"{base}/exe")))
print("thin_exe_id:", repr(reloc.dylib_id(f"{base}/thin")))
print("dylib_id:", repr(reloc.dylib_id(f"{base}/libfoo.dylib")))
PYEOF
)"
    check "universal executable has no id" \
        "$(printf '%s\n' "$ID_OUT" | grep '^universal_exe_id:' | sed "s/^universal_exe_id: //")" "''"
    check "thin executable has no id either" \
        "$(printf '%s\n' "$ID_OUT" | grep '^thin_exe_id:' | sed "s/^thin_exe_id: //")" "''"
    check "dylib id is read as usual" \
        "$(printf '%s\n' "$ID_OUT" | grep '^dylib_id:' | grep -c '@rpath/libfoo.dylib' || true)" "1"

    # Two copies with the same name: the referencing file is in v3, so pick v3's copy
    mkdir -p "$WORK/dup/Shore/x/1.0/v3" "$WORK/dup/Shore/x/1.0/v4"
    cp "$WORK/uni/libfoo.dylib" "$WORK/dup/Shore/x/1.0/v3/libdup.dylib"
    cp "$WORK/uni/libfoo.dylib" "$WORK/dup/Shore/x/1.0/v4/libdup.dylib"
    cp "$WORK/uni/libfoo.dylib" "$WORK/dup/Shore/x/1.0/v3/libcaller.dylib"
    DUP_OUT="$("$PYTHON" - "$REPO_DIR" "$WORK/dup" <<'PYEOF'
import sys, os
repo, root = sys.argv[1], sys.argv[2]
import importlib.util
spec = importlib.util.spec_from_file_location("reloc", f"{repo}/scripts/relocate_rpath.py")
reloc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reloc)
index = reloc.build_index(root)
picked, err = reloc.pick_candidate(index["libdup.dylib"],
                                   os.path.join(root, "Shore/x/1.0/v3/libcaller.dylib"), root)
print("picked:", os.path.relpath(picked, root) if picked else "None")
print("error:", bool(err))
PYEOF
)"
    check "duplicate dylibs are decided by the referrer's directory" \
        "$(printf '%s\n' "$DUP_OUT" | grep '^picked:' | awk '{print $2}')" \
        "Shore/x/1.0/v3/libdup.dylib"
    check "no false ambiguity" "$(printf '%s\n' "$DUP_OUT" | grep '^error:' | awk '{print $2}')" "False"
    # ---------------- foreign LC_RPATH ----------------
    #
    # LC_RPATH is read by dyld and follows the same rules as LC_LOAD_DYLIB: only
    # @loader_path / @executable_path / @rpath and system locations are allowed.
    # Other absolute paths (install root, build-machine prefix) are normally dead
    # weight, but as soon as a reference is written as `@rpath/<name>`, dyld falls
    # back to it -- that is "installs fine, explodes at run time". Three things
    # pinned here:
    #   1. with an @loader_path fallback, the foreign RPATH is removed (re-signed in
    #      the same batch of changes);
    #   2. after removal, references still resolve (no new Library not loaded);
    #   3. when only the foreign RPATH resolves, refuse to package instead of
    #      silently removing it.
    mkdir -p "$WORK/rp/Shore/rp/1.0/lib"
    # Must **really link** libfoo: otherwise the artifact has no @rpath reference and
    # the case tests nothing. The $WORK/uni/libfoo.dylib above was built from
    # `int main`, exports nothing, and linking would fail, so build one with `foo()`.
    printf 'int foo(void){return 0;}\n' > "$WORK/rp/foo.c"
    clang -arch arm64 -dynamiclib -install_name @rpath/libfoo.dylib \
        -o "$WORK/rp/Shore/rp/1.0/lib/libfoo.dylib" "$WORK/rp/foo.c" 2>/dev/null || true
    printf 'int foo(void);\nint bar(void){return foo();}\n' > "$WORK/rp/m.c"
    clang -arch arm64 -dynamiclib -install_name @rpath/libbar.dylib \
        -Wl,-headerpad_max_install_names \
        -Wl,-rpath,"$WORK/rp/Shore/rp/1.0/lib" -Wl,-rpath,@loader_path/ \
        -L "$WORK/rp/Shore/rp/1.0/lib" -lfoo \
        -o "$WORK/rp/Shore/rp/1.0/lib/libbar.dylib" "$WORK/rp/m.c" 2>/dev/null || true
    "$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$WORK/rp" > /dev/null 2>&1 || true
    RP_LEFT="$(otool -l "$WORK/rp/Shore/rp/1.0/lib/libbar.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep 'path /' | wc -l | tr -d ' ' || true)"
    check "the absolute RPATH in the workspace is removed" "$RP_LEFT" "0"
    RP_KEPT="$(otool -l "$WORK/rp/Shore/rp/1.0/lib/libbar.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep -c '@loader_path/' || true)"
    check "the relative RPATH is kept" "$RP_KEPT" "1"
    # The reference itself is still @rpath/libfoo.dylib (it resolved from the start,
    # so it was not rewritten to @loader_path), so "can it still resolve" must ask
    # the script's own criterion -- after removing that foreign RPATH, only
    # @loader_path/ remains, and libfoo.dylib is in the same directory.
    RP_RESOLVES="$("$PYTHON" - "$REPO_DIR" "$WORK/rp/Shore/rp/1.0/lib/libbar.dylib" <<'PYEOF'
import sys
repo, path = sys.argv[1], sys.argv[2]
import importlib.util
spec = importlib.util.spec_from_file_location("reloc", f"{repo}/scripts/relocate_rpath.py")
reloc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reloc)
print("resolves:", reloc.rpath_resolves(path, "libfoo.dylib"))
print("refs:", ",".join(reloc.rpath_references(path)))
PYEOF
)"
    check "references still resolve after removing the foreign RPATH" \
        "$(printf '%s\n' "$RP_RESOLVES" | grep '^resolves:' | awk '{print $2}')" "True"
    check "reference is still @rpath/libfoo.dylib (no extra rewrite)" \
        "$(printf '%s\n' "$RP_RESOLVES" | grep '^refs:' | awk '{print $2}')" "@rpath/libfoo.dylib"

    # ---- 4a. The "post-install absolute path" is not foreign; rewrite to @loader_path ----
    #
    # Artifacts built from source (our swipl is one) bake `--prefix` into LC_RPATH:
    # `/opt/macwave/Shore/<name>/<version>/lib/...`. That is not build-machine
    # residue, it is the **correct runtime address** -- it just does not exist in
    # the stage, so it was once judged foreign and rejected. Now such references
    # are rewritten to @loader_path relative paths: equivalent at runtime, and
    # runnable inside the sandbox.
    mkdir -p "$WORK/rp2/Shore/rp2/1.0/lib" "$WORK/rp2/Shore/foo/1.0/lib"
    cp "$WORK/rp/Shore/rp/1.0/lib/libfoo.dylib" "$WORK/rp2/Shore/foo/1.0/lib/libfoo.dylib"
    printf 'int foo(void);\nint baz(void){return foo();}\n' > "$WORK/rp2/m.c"
    clang -arch arm64 -dynamiclib -install_name @rpath/libbaz.dylib \
        -Wl,-headerpad_max_install_names \
        -Wl,-rpath,/opt/macwave/Shore/foo/1.0/lib \
        -L "$WORK/rp2/Shore/foo/1.0/lib" -lfoo \
        -o "$WORK/rp2/Shore/rp2/1.0/lib/libbaz.dylib" "$WORK/rp2/m.c" 2>/dev/null || true
    RP2_RC=0
    RP2_OUT="$("$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$WORK/rp2" 2>&1)" || RP2_RC=$?
    check "post-install absolute RPATH does not refuse packaging" "$RP2_RC" "0"
    RP2_ABS="$(otool -l "$WORK/rp2/Shore/rp2/1.0/lib/libbaz.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep -c '/opt/macwave/' || true)"
    check "the absolute RPATH was rewritten (no /opt/macwave remains)" "$RP2_ABS" "0"
    RP2_REL="$(otool -l "$WORK/rp2/Shore/rp2/1.0/lib/libbaz.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep -c '@loader_path/' || true)"
    check "rewritten to an @loader_path relative path" "$RP2_REL" "1"

    # ---- 4b. A genuinely foreign RPATH: removing it breaks, so refuse packaging ----
    #
    # The criterion is "the path has no Shore/<name>/<version> segment, or the tree
    # does not contain it". A build-machine prefix fails both.
    mkdir -p "$WORK/rp3/Shore/rp3/1.0/lib"
    printf 'int foo(void);\nint qux(void){return foo();}\n' > "$WORK/rp3/m.c"
    clang -arch arm64 -dynamiclib -install_name @rpath/libqux.dylib \
        -Wl,-headerpad_max_install_names \
        -Wl,-rpath,/Users/runner/build/lib \
        -L "$WORK/rp2/Shore/foo/1.0/lib" -lfoo \
        -o "$WORK/rp3/Shore/rp3/1.0/lib/libqux.dylib" "$WORK/rp3/m.c" 2>/dev/null || true
    RP3_RC=0
    RP3_OUT="$("$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$WORK/rp3" 2>&1)" || RP3_RC=$?
    check "refuse packaging when only a foreign RPATH resolves" "$RP3_RC" "1"
    [[ "$RP3_OUT" == *"foreign LC_RPATH"* ]] \
        && pass "the refusal says it is a foreign RPATH" || fail "it did not explain why: $RP3_OUT"

    # ---- 4c. `@loader_path` without a trailing slash is also a resolvable RPATH ----
    #
    # Upstream ollama's CPU backend .so (libggml-cpu-*.so) writes `@loader_path`
    # (no trailing slash), next to the build machine's `/Users/runner/.../llama-server-local/bin`.
    # The old criterion only recognized `@loader_path/`, so it decided "removing the
    # foreign one leaves nobody to resolve -> refuse packaging".
    mkdir -p "$WORK/rp4/Shore/rp4/1.0/lib"
    cp "$WORK/rp/Shore/rp/1.0/lib/libfoo.dylib" "$WORK/rp4/Shore/rp4/1.0/lib/libfoo.dylib"
    printf 'int foo(void);\nint quux(void){return foo();}\n' > "$WORK/rp4/m.c"
    clang -arch arm64 -dynamiclib -install_name @rpath/libquux.dylib \
        -Wl,-headerpad_max_install_names \
        -Wl,-rpath,@loader_path -Wl,-rpath,/Users/runner/build/bin \
        -L "$WORK/rp4/Shore/rp4/1.0/lib" -lfoo \
        -o "$WORK/rp4/Shore/rp4/1.0/lib/libquux.dylib" "$WORK/rp4/m.c" 2>/dev/null || true
    RP4_RC=0
    RP4_OUT="$("$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$WORK/rp4" 2>&1)" || RP4_RC=$?
    check "bare @loader_path counts as resolvable, no packaging refuse" "$RP4_RC" "0"
    RP4_LEFT="$(otool -l "$WORK/rp4/Shore/rp4/1.0/lib/libquux.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep 'path /' | wc -l | tr -d ' ' || true)"
    check "the foreign RPATH is removed" "$RP4_LEFT" "0"
    RP4_KEPT="$(otool -l "$WORK/rp4/Shore/rp4/1.0/lib/libquux.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep -c 'path @loader_path ' || true)"
    check "the bare @loader_path is kept" "$RP4_KEPT" "1"
else
    log "SKIP: no clang, skipping compile-based assertions"
fi

# ---- 5. ELF: RUNPATH rewritten as $ORIGIN relative paths in the staging tree ----
#
# On Linux DT_NEEDED only has library names, and the search path is each file's own
# RUNPATH (not inherited along the load chain), so every non-system dependency's
# directory must be added. A minimal scene is built with patchelf.
if command -v patchelf >/dev/null 2>&1 && [ -x /bin/true ]; then
    ELF_W="$WORK/elf"
    mkdir -p "$ELF_W/Shore/app/1.0/bin" "$ELF_W/Shore/foo/1.0/lib"
    cp /bin/true "$ELF_W/Shore/app/1.0/bin/app"
    patchelf --add-needed libfoo.so.1 "$ELF_W/Shore/app/1.0/bin/app"

    ELF_RC=0
    ELF_OUT="$("$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$ELF_W" 2>&1)" || ELF_RC=$?
    check "refuse packaging when a dependency is absent from the staging tree" "$ELF_RC" "1"
    [[ "$ELF_OUT" == *"not provided by staging tree: libfoo.so.1"* ]] \
        && pass "the refusal names the missing library" || fail "it did not say which library: $ELF_OUT"

    cp /bin/true "$ELF_W/Shore/foo/1.0/lib/libfoo.so.1"
    ELF_RC=0
    ELF_OUT="$("$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$ELF_W" 2>&1)" || ELF_RC=$?
    check "relocation works once the provider is present" "$ELF_RC" "0"
    ELF_RPATH="$(patchelf --print-rpath "$ELF_W/Shore/app/1.0/bin/app")"
    check "RUNPATH points at the dependency's lib directory" "$ELF_RPATH" '$ORIGIN/../../../foo/1.0/lib'
    ELF_KIND="$(readelf -d "$ELF_W/Shore/app/1.0/bin/app" 2>/dev/null | grep -c '(RUNPATH)' || true)"
    check "written as DT_RUNPATH (not the old DT_RPATH)" "$ELF_KIND" "1"
else
    log "SKIP: no patchelf, skipping ELF assertions"
fi

echo ""
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ $FAILED -eq 0 ]] || exit 1
