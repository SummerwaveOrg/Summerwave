#!/bin/bash

# relocate_test.bash
# `scripts/relocate_rpath.py` 的判据回归：什么样的引用算「已经就位」。
#
# 为什么值得单独一条：这条判据同时是**闸门**（不通过就拒绝打包）和**跳过条件**
# （通过就不改写）。判宽了会静默放过坏产物 —— 旧瓶子里的
# `@loader_path/../../../deps/ncurses/ncurses@6.6/lib/…` 就是这种情况：
# 前缀是 @loader_path（看着「位置无关」），但那棵 deps/ 树在 0.1.0 里已经不存在，
# 重编时被当成「已经就位」放过，装完就是 Library not loaded。
#
# 离线：判据本身只做路径运算，不需要真的 Mach-O；这里用临时目录摆出「目标在 / 目标不在」
# 两种树，直接调那几个判断函数。

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.bash
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

FAILED=0
PASSED=0
pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1（期望 $3，实际 $2）"; fi; }

PYTHON="${MACWAVE_PYTHON:-python3}"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# 摆一棵 0.1.0 的运行时树，和一个「4.x 老树」的引用
mkdir -p "$WORK/root/Shore/htop/3.5.3/bin" "$WORK/root/Shore/ncurses/6.6/lib"
: > "$WORK/root/Shore/ncurses/6.6/lib/libncursesw.6.dylib"
HT=("$WORK/root/Shore/htop/3.5.3/bin/htop")

OUTPUT="$("$PYTHON" - "$REPO_DIR" "${HT[0]}" <<'PYEOF'
import sys
repo, file_path = sys.argv[1], sys.argv[2]
sys.path.insert(0, f"{repo}/scripts")
import importlib.util
spec = importlib.util.spec_from_file_location("reloc", f"{repo}/scripts/relocate_rpath.py")
reloc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reloc)

cases = [
    # (引用, 期望是否算「已就位」, 说明)
    ("@loader_path/../../../ncurses/6.6/lib/libncursesw.6.dylib", True,  "新布局、目标存在"),
    ("@loader_path/../../../deps/ncurses/ncurses@6.6/lib/libncursesw.6.dylib", False,
                                                                          "旧布局、目标不在"),
    # 多写一层 Shore 反而指错（这层前缀是相对 staging 根算的，不是绝对路径）
    ("@loader_path/../../../Shore/ncurses/6.6/lib/libncursesw.6.dylib", False,
                                                                          "多写一层 Shore 就指错了"),
    ("@loader_path/../lib/libmissing.dylib", False,                      "同包内目标不在"),
    ("@executable_path/../lib/x.dylib", True,                            "运行时才定的基准，构建时放行"),
    ("/usr/lib/libSystem.B.dylib", False,                                "系统库不算「已就位」（由调用方另行跳过）"),
]
for ref, expect, why in cases:
    got = reloc.is_position_independent(ref, file_path)
    print(f"{'OK' if got == expect else 'BAD'}\t{why}\t{got}")
PYEOF
)"

BAD="$(printf '%s\n' "$OUTPUT" | grep -c '^BAD' || true)"
check "6 条判据全对" "$BAD" "0"
printf '%s\n' "$OUTPUT" | grep '^BAD' | while IFS=$'\t' read -r _ why got; do
    echo "   ✗ $why → $got"
done

# 老引用必须被**改写**成能对上的那条：plan() 会给出一条 change 动作
mkdir -p "$WORK/root2/Shore/ncurses/6.6/lib"
: > "$WORK/root2/Shore/ncurses/6.6/lib/libncursesw.6.dylib"
echo ""
echo "========== 符号链接（soname）也算「树里有」 =========="
# conda 产物引用的是 soname libz.1.dylib，真实文件叫 libz.1.2.13.dylib ——
# 只按真实文件名建索引会把每个带版本号的 dylib 都判成缺依赖。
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
check "soname（符号链接名）进了索引" "$(printf '%s\n' "$INDEX_OUT" | grep '^soname:' | awk '{print $2}')" "True"
check "真实文件名也在索引里" "$(printf '%s\n' "$INDEX_OUT" | grep '^real:' | awk '{print $2}')" "True"

echo ""
echo "========== plan() 确实打算改写旧引用 =========="
grep -q 'if ref == current_id' "$REPO_DIR/scripts/relocate_rpath.py" \
    && pass "plan() 的改写分支还在" || fail "plan() 结构变了，这条测试要跟着改"
grep -q 'os.path.exists(target)' "$REPO_DIR/scripts/relocate_rpath.py" \
    && pass "判据里有存在性检查（不是只看前缀）" || fail "判据又退回「只看前缀」了"

echo ""
echo "========== 同名 dylib 与 universal 可执行文件的两处误判 =========="

# 1. `otool -D` 对**没有 LC_ID_DYLIB 的 universal 可执行文件**只打头部
#    （`<路径> (architecture <arch>):`），旧实现取第二行 → 把文件名当成 id，
#    于是计划里多出一条 -id 改写，--check 又按这个假 id 拒绝打包
#    （ollama / llama-server / llama-quantize 就是这么卡住的）。
# 2. `@rpath/libmlx.dylib` 这类「同名多份」的引用，旧实现一律报 ambiguous，
#    但 ollama 的 v3/v4 两个后端本来就该各找各的。

if command -v clang >/dev/null 2>&1; then
    mkdir -p "$WORK/uni"
    printf 'int main(void){return 0;}\n' > "$WORK/uni/m.c"
    clang -arch arm64 -arch x86_64 -o "$WORK/uni/exe" "$WORK/uni/m.c" 2>/dev/null
    clang -arch arm64 -o "$WORK/uni/thin" "$WORK/uni/m.c" 2>/dev/null
    clang -arch arm64 -dynamiclib -install_name @rpath/libfoo.dylib \
        -o "$WORK/uni/libfoo.dylib" "$WORK/uni/m.c" 2>/dev/null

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
    check "universal 可执行文件没有 id" \
        "$(printf '%s\n' "$ID_OUT" | grep '^universal_exe_id:' | sed "s/^universal_exe_id: //")" "''"
    check "thin 可执行文件也没有 id" \
        "$(printf '%s\n' "$ID_OUT" | grep '^thin_exe_id:' | sed "s/^thin_exe_id: //")" "''"
    check "dylib 的 id 照常读出" \
        "$(printf '%s\n' "$ID_OUT" | grep '^dylib_id:' | grep -c '@rpath/libfoo.dylib')" "1"

    # 同名两份：引用者在 v3 目录里，应该挑 v3 的那份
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
    check "同名 dylib 按引用者所在目录裁决" \
        "$(printf '%s\n' "$DUP_OUT" | grep '^picked:' | awk '{print $2}')" \
        "Shore/x/1.0/v3/libdup.dylib"
    check "没有误报歧义" "$(printf '%s\n' "$DUP_OUT" | grep '^error:' | awk '{print $2}')" "False"
    # ---------------- 外来的 LC_RPATH ----------------
    #
    # LC_RPATH 是 dyld 读的值，规矩与 LC_LOAD_DYLIB 一样：只许 @loader_path /
    # @executable_path / @rpath 与系统位置。其余绝对路径（安装根、构建机前缀）
    # 平时是死重量，但只要引用写成 `@rpath/<名>`，dyld 就会退回到它 —— 那时
    # 就是「装得上、跑起来才炸」。这里钉三件事：
    #   1. 有 @loader_path 兜底时，外来 RPATH 被删掉（同一批改动里重签）；
    #   2. 删完引用仍然能解析（不制造新的 Library not loaded）；
    #   3. 只有外来 RPATH 能解析时，拒绝出包而不是静默删掉。
    mkdir -p "$WORK/rp/Shore/rp/1.0/lib"
    # 必须**真的链上** libfoo：不然产物里没有任何 @rpath 引用，这条用例查了个空。
    # 上面那份 $WORK/uni/libfoo.dylib 是 `int main` 编的、不导出任何符号，
    # 链接会失败，所以这里现编一份带 `foo()` 的。
    printf 'int foo(void){return 0;}\n' > "$WORK/rp/foo.c"
    clang -arch arm64 -dynamiclib -install_name @rpath/libfoo.dylib \
        -o "$WORK/rp/Shore/rp/1.0/lib/libfoo.dylib" "$WORK/rp/foo.c" 2>/dev/null
    printf 'int foo(void);\nint bar(void){return foo();}\n' > "$WORK/rp/m.c"
    clang -arch arm64 -dynamiclib -install_name @rpath/libbar.dylib \
        -Wl,-headerpad_max_install_names \
        -Wl,-rpath,"$WORK/rp/Shore/rp/1.0/lib" -Wl,-rpath,@loader_path/ \
        -L "$WORK/rp/Shore/rp/1.0/lib" -lfoo \
        -o "$WORK/rp/Shore/rp/1.0/lib/libbar.dylib" "$WORK/rp/m.c" 2>/dev/null
    "$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$WORK/rp" > /dev/null 2>&1
    RP_LEFT="$(otool -l "$WORK/rp/Shore/rp/1.0/lib/libbar.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep 'path /' | wc -l | tr -d ' ')"
    check "工作区里的绝对 RPATH 被删掉" "$RP_LEFT" "0"
    RP_KEPT="$(otool -l "$WORK/rp/Shore/rp/1.0/lib/libbar.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep -c '@loader_path/')"
    check "相对 RPATH 留着" "$RP_KEPT" "1"
    # 引用本身仍是 @rpath/libfoo.dylib（它当初就能解析，所以没被改写成 @loader_path），
    # 所以"还能不能解析"必须问脚本自己的判据 —— 删掉那条外来 RPATH 之后，
    # 只剩 @loader_path/ 这一条，而 libfoo.dylib 就在同一目录里。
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
    check "删掉外来 RPATH 后引用仍能解析" \
        "$(printf '%s\n' "$RP_RESOLVES" | grep '^resolves:' | awk '{print $2}')" "True"
    check "引用仍是 @rpath/libfoo.dylib（没被多余改写）" \
        "$(printf '%s\n' "$RP_RESOLVES" | grep '^refs:' | awk '{print $2}')" "@rpath/libfoo.dylib"

    # ---- 4a. 「装完之后的绝对路径」不当外来处理，改写成 @loader_path ----
    #
    # 源码编的产物（我们的 swipl 就是这样）会把 `--prefix` 写进 LC_RPATH：
    # `/opt/macwave/Shore/<名>/<版本>/lib/...`。那不是构建机残留，而是**正确的
    # 运行地址** —— 只是它在 stage 里不存在，于是曾被判成外来、进而拒包。
    # 现在这类引用应当改写成 @loader_path 相对路径：运行时等价，沙箱里也能跑。
    mkdir -p "$WORK/rp2/Shore/rp2/1.0/lib" "$WORK/rp2/Shore/foo/1.0/lib"
    cp "$WORK/rp/Shore/rp/1.0/lib/libfoo.dylib" "$WORK/rp2/Shore/foo/1.0/lib/libfoo.dylib"
    printf 'int foo(void);\nint baz(void){return foo();}\n' > "$WORK/rp2/m.c"
    clang -arch arm64 -dynamiclib -install_name @rpath/libbaz.dylib \
        -Wl,-headerpad_max_install_names \
        -Wl,-rpath,/opt/macwave/Shore/foo/1.0/lib \
        -L "$WORK/rp2/Shore/foo/1.0/lib" -lfoo \
        -o "$WORK/rp2/Shore/rp2/1.0/lib/libbaz.dylib" "$WORK/rp2/m.c" 2>/dev/null
    RP2_OUT="$("$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$WORK/rp2" 2>&1)"; RP2_RC=$?
    check "装完之后的绝对 RPATH 不拒包" "$RP2_RC" "0"
    RP2_ABS="$(otool -l "$WORK/rp2/Shore/rp2/1.0/lib/libbaz.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep -c '/opt/macwave/')"
    check "那条绝对 RPATH 已被改写（不再出现 /opt/macwave）" "$RP2_ABS" "0"
    RP2_REL="$(otool -l "$WORK/rp2/Shore/rp2/1.0/lib/libbaz.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep -c '@loader_path/')"
    check "改写成了 @loader_path 相对路径" "$RP2_REL" "1"

    # ---- 4b. 真正的外来 RPATH：删掉就炸，必须拒绝出包 ----
    #
    # 判据是「路径里没有 Shore/<名>/<版本> 这一段，或者树里根本没有它」。
    # 这里用构建机前缀，两种判据都不成立。
    mkdir -p "$WORK/rp3/Shore/rp3/1.0/lib"
    printf 'int foo(void);\nint qux(void){return foo();}\n' > "$WORK/rp3/m.c"
    clang -arch arm64 -dynamiclib -install_name @rpath/libqux.dylib \
        -Wl,-headerpad_max_install_names \
        -Wl,-rpath,/Users/runner/build/lib \
        -L "$WORK/rp2/Shore/foo/1.0/lib" -lfoo \
        -o "$WORK/rp3/Shore/rp3/1.0/lib/libqux.dylib" "$WORK/rp3/m.c" 2>/dev/null
    RP3_OUT="$("$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$WORK/rp3" 2>&1)"; RP3_RC=$?
    check "只剩外来 RPATH 可解析时拒绝出包" "$RP3_RC" "1"
    [[ "$RP3_OUT" == *"foreign LC_RPATH"* ]] \
        && pass "拒绝时说清了是外来 RPATH" || fail "没说清原因：$RP3_OUT"

    # ---- 4c. 不带斜杠的 `@loader_path` 也是一条能解析的 RPATH ----
    #
    # 上游 ollama 的 CPU 后端 .so（libggml-cpu-*.so）写的是 `@loader_path`（没有尾斜杠），
    # 旁边还挂着构建机的 `/Users/runner/…/llama-server-local/bin`。旧判据只认
    # `@loader_path/`，于是认定「删掉外来那条就没人能解析 → 拒绝出包」。
    mkdir -p "$WORK/rp4/Shore/rp4/1.0/lib"
    cp "$WORK/rp/Shore/rp/1.0/lib/libfoo.dylib" "$WORK/rp4/Shore/rp4/1.0/lib/libfoo.dylib"
    printf 'int foo(void);\nint quux(void){return foo();}\n' > "$WORK/rp4/m.c"
    clang -arch arm64 -dynamiclib -install_name @rpath/libquux.dylib \
        -Wl,-headerpad_max_install_names \
        -Wl,-rpath,@loader_path -Wl,-rpath,/Users/runner/build/bin \
        -L "$WORK/rp4/Shore/rp4/1.0/lib" -lfoo \
        -o "$WORK/rp4/Shore/rp4/1.0/lib/libquux.dylib" "$WORK/rp4/m.c" 2>/dev/null
    RP4_OUT="$("$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$WORK/rp4" 2>&1)"; RP4_RC=$?
    check "裸 @loader_path 算能解析，不拒包" "$RP4_RC" "0"
    RP4_LEFT="$(otool -l "$WORK/rp4/Shore/rp4/1.0/lib/libquux.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep 'path /' | wc -l | tr -d ' ')"
    check "那条外来 RPATH 被删掉" "$RP4_LEFT" "0"
    RP4_KEPT="$(otool -l "$WORK/rp4/Shore/rp4/1.0/lib/libquux.dylib" 2>/dev/null \
        | grep -A2 LC_RPATH | grep -c 'path @loader_path ')"
    check "裸 @loader_path 留着" "$RP4_KEPT" "1"
else
    echo "🌊 SKIP: 没有 clang，跳过编译类断言"
fi

# ---- 5. ELF：RUNPATH 按 staging 树里的 $ORIGIN 相对路径重写 ----
#
# Linux 侧 DT_NEEDED 只有库名，搜索路径是每个文件自己的 RUNPATH（不沿加载链继承），
# 所以每个非系统的依赖都得把它所在的目录补进去。这里用 patchelf 造一个最小场景。
if command -v patchelf >/dev/null 2>&1 && [ -x /bin/true ]; then
    ELF_W="$WORK/elf"
    mkdir -p "$ELF_W/Shore/app/1.0/bin" "$ELF_W/Shore/foo/1.0/lib"
    cp /bin/true "$ELF_W/Shore/app/1.0/bin/app"
    patchelf --add-needed libfoo.so.1 "$ELF_W/Shore/app/1.0/bin/app"

    ELF_OUT="$("$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$ELF_W" 2>&1)"; ELF_RC=$?
    check "依赖不在 staging 树里就拒绝出包" "$ELF_RC" "1"
    [[ "$ELF_OUT" == *"not provided by staging tree: libfoo.so.1"* ]] \
        && pass "拒绝时点名了缺的库" || fail "没说清缺哪个库：$ELF_OUT"

    cp /bin/true "$ELF_W/Shore/foo/1.0/lib/libfoo.so.1"
    ELF_OUT="$("$PYTHON" "$REPO_DIR/scripts/relocate_rpath.py" "$ELF_W" 2>&1)"; ELF_RC=$?
    check "补上提供者后能重定位" "$ELF_RC" "0"
    ELF_RPATH="$(patchelf --print-rpath "$ELF_W/Shore/app/1.0/bin/app")"
    check "RUNPATH 指到依赖的 lib 目录" "$ELF_RPATH" '$ORIGIN/../../../foo/1.0/lib'
    ELF_KIND="$(readelf -d "$ELF_W/Shore/app/1.0/bin/app" 2>/dev/null | grep -c '(RUNPATH)')"
    check "写成 DT_RUNPATH（不是老的 DT_RPATH）" "$ELF_KIND" "1"
else
    echo "🌊 SKIP: 没有 patchelf，跳过 ELF 断言"
fi

echo ""
echo "=========================================="
echo "🌊 Passed: $PASSED"
echo -e "🌊 Failed: ${RED_BOLD}$FAILED${RESET}"
echo "=========================================="
[[ $FAILED -eq 0 ]] || exit 1
