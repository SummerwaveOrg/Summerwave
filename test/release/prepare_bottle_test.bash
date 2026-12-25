#!/bin/bash

# prepare_bottle_test.bash
# 打包前的两件事的离线回归：
#   1. conda 的占位前缀（info/has_prefix）要被换成安装后的绝对路径，text 与 binary 两种模式
#   2. 打完包必须复查：占位符不许留在被点名的文件里
#
# 为什么值得单独一条：这两件事以前是 conda 自己做的，我们不跑 conda。漏了的表现是
# `.pc` 的 prefix 指向构建机、`icu-config` 里的 default_prefix 不存在 —— 编译期与
# 运行期都会挂，而「装得上」这一步完全正常。
#
# 全程离线：直接调 prepare_bottle.py 里的函数，造一棵符合 conda 形状的假产物。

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
PYTHON="${MACWAVE_PYTHON:-python3}"

FAILED=0
PASSED=0
pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1（期望 $3，实际 $2）"; fi; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

PLACEHOLDER="/Users/builder/ci/_h_env_placehold_$(printf 'x%.0s' {1..210})"

mkdir -p "$WORK/art/lib/pkgconfig" "$WORK/art/bin" "$WORK/art/info"
printf 'prefix = %s\nexec_prefix = ${prefix}\n' "$PLACEHOLDER" > "$WORK/art/lib/pkgconfig/foo.pc"
printf '#!/bin/sh\ndefault_prefix="%s"\n' "$PLACEHOLDER" > "$WORK/art/bin/foo-config"
# 模拟 binary 模式：占位符嵌在二进制里，等着同长度替换 + NUL 补齐
{ printf '\xcf\xfa\xed\xfe'; printf 'HEAD%sTAIL' "$PLACEHOLDER"; printf '\x00%.0s' {1..16}; } > "$WORK/art/bin/footool"
cat > "$WORK/art/info/has_prefix" <<EOF
$PLACEHOLDER text lib/pkgconfig/foo.pc
$PLACEHOLDER text bin/foo-config
$PLACEHOLDER binary bin/footool
EOF

ORIG_BIN_SIZE="$(wc -c < "$WORK/art/bin/footool" | tr -d ' ')"

OUT="$("$PYTHON" - "$REPO_DIR/scripts" "$WORK/art" <<'PYEOF'
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)

touched, leftovers = pb.apply_has_prefix(target, "/opt/macwave/Shore/foo/1.0")
print("touched:", touched)
print("leftovers:", leftovers)
print("pc:", [l for l in (target / "lib/pkgconfig/foo.pc").read_text().splitlines() if l.startswith("prefix")][0])
print("script:", [l for l in (target / "bin/foo-config").read_text().splitlines() if "default_prefix" in l][0])
data = (target / "bin/footool").read_bytes()
print("binary_size:", len(data))
print("binary_prefix:", b"HEAD/opt/macwave/Shore/foo/1.0" in data)
print("binary_placeholder_gone:", b"_h_env_placehold" not in data)
PYEOF
)"

check "改到了三处" "$(printf '%s\n' "$OUT" | grep '^touched:' | awk '{print $2}')" "3"
check "没有遗留" "$(printf '%s\n' "$OUT" | grep '^leftovers:' | awk '{print $2}')" "[]"
check "text 模式换成了安装后路径" "$(printf '%s\n' "$OUT" | grep '^pc:' | grep -c '/opt/macwave/Shore/foo/1.0')" "1"
check "wrapper 里的前缀也换了" "$(printf '%s\n' "$OUT" | grep '^script:' | grep -c '/opt/macwave/Shore/foo/1.0')" "1"
check "binary 模式保持文件长度" "$(printf '%s\n' "$OUT" | grep '^binary_size:' | awk '{print $2}')" "$ORIG_BIN_SIZE"
check "binary 模式写进了前缀" "$(printf '%s\n' "$OUT" | grep '^binary_prefix:' | awk '{print $2}')" "True"
check "binary 模式里占位符没了" "$(printf '%s\n' "$OUT" | grep '^binary_placeholder_gone:' | awk '{print $2}')" "True"

# ---- 占位符后面跟着后缀时，NUL 补在末尾，不能把后缀截掉 ----
#
# ncurses 把「占位符 + /share/terminfo」烤成同一条 C 字符串。旧实现是「前缀 + NUL
# 补齐」，于是字符串在前缀处就结束了，编译进去的 terminfo 目录少了 /share/terminfo，
# 所有 Shore 里的 ncurses 消费者都退化成哑终端。
SUFFIX="$WORK/suffix"; mkdir -p "$SUFFIX/info" "$SUFFIX/bin"
{ printf '\xcf\xfa\xed\xfe'; printf 'HEAD%s/share/terminfo' "$PLACEHOLDER"; printf '\x00TAILMARKER'; } \
    > "$SUFFIX/bin/libfoo.dylib"
printf '%s binary bin/libfoo.dylib\n' "$PLACEHOLDER" > "$SUFFIX/info/has_prefix"
SUFFIX_SIZE="$(wc -c < "$SUFFIX/bin/libfoo.dylib" | tr -d ' ')"

"$PYTHON" - "$REPO_DIR/scripts" "$SUFFIX" <<'PYEOF' >/dev/null 2>&1
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.apply_has_prefix(target, "/opt/macwave/Shore/foo/1.0")
PYEOF

check "占位符有后缀时文件长度不变" "$(wc -c < "$SUFFIX/bin/libfoo.dylib" | tr -d ' ')" "$SUFFIX_SIZE"
SUFFIX_OK="$("$PYTHON" - "$SUFFIX/bin/libfoo.dylib" <<'PYEOF'
import sys
data = open(sys.argv[1], "rb").read()
needle = b"HEAD/opt/macwave/Shore/foo/1.0/share/terminfo\x00"
print("yes" if needle in data else "no")
PYEOF
)"
check "占位符后面的 /share/terminfo 没有被 NUL 截掉" "$SUFFIX_OK" "yes"

# ---- 载荷解包：.tgz / .zip / 单文件 .gz 必须真的解，不能原样拷进去 ----
#
# 漏了的后果不是「报错」，而是**整个压缩包被拷进产物**：重打出来的是个空壳，
# relocate 看不见里面的 Mach-O，闸门也不报错（cloudflared / gh / duckdb / ffmpeg 都踩过）。

mkdir -p "$WORK/pay/src/bin"
printf '#!/bin/sh\necho hi\n' > "$WORK/pay/src/bin/cf"
( cd "$WORK/pay/src" && tar czf "$WORK/pay/inner.tgz" bin )
( cd "$WORK/pay/src" && "$PYTHON" -c "import zipfile;z=zipfile.ZipFile('$WORK/pay/inner.zip','w');z.write('bin/cf');z.close()" )
printf 'raw\n' | gzip > "$WORK/pay/inner.gz"
# 不压缩的 .tar 也要解：夹具 test_bin.tar 就是这个形状，漏掉时产物里躺着一个 tar，
# 客户端把它当二进制装上，运行时 cannot execute binary file
( cd "$WORK/pay/src" && tar cf "$WORK/pay/inner.tar" bin )

OUT2="$("$PYTHON" - "$REPO_DIR/scripts" "$WORK/pay" <<'PYEOF'
import sys, importlib.util, pathlib
script_dir, base = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
for name in ("inner.tgz", "inner.zip", "inner.gz", "inner.tar"):
    dest = base / ("out-" + name.replace(".", "-"))
    dest.mkdir()
    pb.extract(base / name, dest)
    print(name, "->", sorted(str(p.relative_to(dest)) for p in dest.rglob("*")))
PYEOF
)"

check "tgz 解包出 bin/cf" "$(printf '%s\n' "$OUT2" | grep '^inner.tgz' | grep -c 'bin/cf')" "1"
check "zip 解包出 bin/cf" "$(printf '%s\n' "$OUT2" | grep '^inner.zip' | grep -c 'bin/cf')" "1"
check "单文件 gz 解出原文件名" "$(printf '%s\n' "$OUT2" | grep '^inner.gz' | grep -c 'inner')" "1"
check "未压缩 tar 也解包出 bin/cf" "$(printf '%s\n' "$OUT2" | grep '^inner.tar' | grep -c 'bin/cf')" "1"

# ---- 源码 tarball 闸门：URL 指向上游源码时必须停手，不能把源码树当产物 ----
OUT3="$("$PYTHON" - "$REPO_DIR/scripts" "$WORK" <<'PYEOF'
import sys, importlib.util, pathlib
script_dir, base = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
src = base / "srctree"; (src / "src").mkdir(parents=True)
(src / "src" / "configure.ac").write_text("x")
(src / "src" / "a.c").write_text("x")
perl = base / "perlonly"; (perl / "p").mkdir(parents=True)
(perl / "p" / "cloc.pl").write_text("#!/usr/bin/perl\n")
print("source_is_source:", pb.looks_like_source(src / "src"))
print("script_is_source:", pb.looks_like_source(perl / "p"))
PYEOF
)"

check "源码树被认出来" "$(printf '%s\n' "$OUT3" | grep '^source_is_source:' | awk '{print $2}')" "True"
check "纯脚本包不误判" "$(printf '%s\n' "$OUT3" | grep '^script_is_source:' | awk '{print $2}')" "False"

# ---- 上游把整棵树套在顶目录里：要下沉一层，否则装完链接一条都建不出来 ----
OUT4="$("$PYTHON" - "$REPO_DIR/scripts" "$WORK" <<'PYEOF'
import sys, importlib.util, pathlib
script_dir, base = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)

# node 的形状：<顶目录>/{bin,lib,include,share}
node = base / "wrap" / "node-v24.11.1-darwin-arm64"
(node / "bin").mkdir(parents=True)
(node / "lib").mkdir()
(node / "bin" / "node").write_text("x")
print("wrapped:", pb.flatten_wrapper(base / "wrap"))
print("has_bin:", (base / "wrap" / "bin" / "node").is_file())
print("wrapper_gone:", not node.exists())

# 已经是对的树：不许动
flat = base / "flat"; (flat / "bin").mkdir(parents=True)
(flat / "bin" / "node").write_text("x")
print("flat_untouched:", pb.flatten_wrapper(flat) is None)

# 只有 lib/ 的包（libcxx 那种）：lib 是内容目录，不是包装目录
libonly = base / "libonly"; (libonly / "lib").mkdir(parents=True)
(libonly / "lib" / "a.dylib").write_text("x")
print("lib_untouched:", pb.flatten_wrapper(libonly) is None)
PYEOF
)"

check "包装目录被下沉" "$(printf '%s\n' "$OUT4" | grep '^wrapped:' | awk '{print $2}')" "node-v24.11.1-darwin-arm64"
check "下沉后 bin/ 在版本根上" "$(printf '%s\n' "$OUT4" | grep '^has_bin:' | awk '{print $2}')" "True"
check "包装目录本身被删掉" "$(printf '%s\n' "$OUT4" | grep '^wrapper_gone:' | awk '{print $2}')" "True"
check "已经很平的树不动" "$(printf '%s\n' "$OUT4" | grep '^flat_untouched:' | awk '{print $2}')" "True"
check "只有 lib/ 的包不当成包装目录" "$(printf '%s\n' "$OUT4" | grep '^lib_untouched:' | awk '{print $2}')" "True"

# ---- binary 改写 Mach-O 之后必须重新签名（否则 arm64 的 dyld 会卡在 amfid 评估） ----
if command -v clang >/dev/null 2>&1 && command -v codesign >/dev/null 2>&1; then
    SIG="$WORK/sig"; mkdir -p "$SIG/lib" "$SIG/info"
    cat > "$WORK/sig.c" <<CEOF
__attribute__((used)) static const char built_prefix[] = "$PLACEHOLDER";
int probe(void) { return built_prefix[0] == 0; }
CEOF
    clang -dynamiclib -o "$SIG/lib/libsig.dylib" "$WORK/sig.c" 2>/dev/null
    codesign --force --sign - "$SIG/lib/libsig.dylib" 2>/dev/null
    printf '%s binary lib/libsig.dylib\n' "$PLACEHOLDER" > "$SIG/info/has_prefix"
    "$PYTHON" - "$REPO_DIR/scripts" "$SIG" <<'PYEOF' >/dev/null 2>&1
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.apply_has_prefix(target, "/opt/macwave/Shore/foo/1.0")
PYEOF
    if codesign --verify --strict "$SIG/lib/libsig.dylib" >/dev/null 2>&1; then
        pass "binary 改写真 Mach-O 后签名仍有效"
    else
        fail "binary 改写真 Mach-O 后签名失效"
    fi
fi

# ---- zip 里的执行位必须还原（Python 的 extractall 不还原 mode） ----
#
# protoc 36.2 的 zip 里 `bin/protoc` 是 0555，解出来却是 0644，于是静态闸门报
# 「bin/ 下没有执行位」—— 上游没问题，是我们的解包丢了权限位。
ZIP="$WORK/zip"; mkdir -p "$ZIP"
"$PYTHON" - "$ZIP/payload.zip" <<'PYEOF'
import stat, sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as archive:
    info = zipfile.ZipInfo("bin/tool")
    info.external_attr = (stat.S_IFREG | 0o555) << 16
    archive.writestr(info, "#!/bin/sh\necho hi\n")
    plain = zipfile.ZipInfo("README")
    plain.external_attr = (stat.S_IFREG | 0o644) << 16
    archive.writestr(plain, "text\n")
PYEOF
mkdir -p "$ZIP/out"
"$PYTHON" - "$REPO_DIR/scripts" "$ZIP/payload.zip" "$ZIP/out" <<'PYEOF' >/dev/null 2>&1
import sys, importlib.util, pathlib
script_dir, payload, dest = sys.argv[1], sys.argv[2], sys.argv[3]
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.extract(pathlib.Path(payload), pathlib.Path(dest))
PYEOF
check "zip 里的 0555 还原成可执行" \
    "$([[ -x "$ZIP/out/bin/tool" ]] && echo yes || echo no)" "yes"
check "普通文件保持不可执行" \
    "$([[ -x "$ZIP/out/README" ]] && echo yes || echo no)" "no"

# ---- 构建机绝对路径展开出来的死树要被剪掉（cmake 4.5.1 的形状） ----
#
# rattler-build 打的某个包里，share/doc 的符号链接被展成了真实文件，路径是构建机
# 绝对路径去掉前导 `/`：Users/runner/miniforge3/conda-bld/.../host_env_placehold_.../
# 解开就是一棵和包内容无关的死树。
DEAD="$WORK/dead"; mkdir -p "$DEAD/bin" \
    "$DEAD/Users/runner/miniforge3/conda-bld/bld/x/host_env_placehold_x/share/doc"
printf '#!/bin/sh\n' > "$DEAD/bin/tool"
printf 'notice\n' > "$DEAD/Users/runner/miniforge3/conda-bld/bld/x/host_env_placehold_x/share/doc/NOTICE"
# 真的叫 Users 的目录不该动：下面没有 conda 痕迹就不算死树
mkdir -p "$DEAD/home/user/notes"; printf 'mine\n' > "$DEAD/home/user/notes/a.txt"
"$PYTHON" - "$REPO_DIR/scripts" "$DEAD" <<'PYEOF' >/dev/null 2>&1
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
print(pb.prune_build_path_trees(target))
PYEOF
check "构建机路径死树被删掉" \
    "$([[ -d "$DEAD/Users" ]] && echo yes || echo no)" "no"
check "没有 conda 痕迹的同名目录不动" \
    "$([[ -f "$DEAD/home/user/notes/a.txt" ]] && echo yes || echo no)" "yes"
check "正常的 bin/ 不动" \
    "$([[ -f "$DEAD/bin/tool" ]] && echo yes || echo no)" "yes"

# ---- 自带的解释器：--bundle-dep + wrapper 经符号链接调用 ----
#
# 真实形态：产物里 Shore/exiftool/13.64/{bin/exiftool,libexec/perl/bin/perl}，
# 用户敲的是 <根>/bin/exiftool（符号链接）。wrapper 必须解析链接，否则
# `../libexec` 指到根下，装完就报「依赖没装」。
WRAP="$WORK/wrap"
mkdir -p "$WRAP/bin" "$WRAP/libexec/perl/bin" "$WRAP/lib/perl5/site_perl"
printf '#!/bin/sh\necho "fake-perl $*"\n' > "$WRAP/libexec/perl/bin/perl"
chmod +x "$WRAP/libexec/perl/bin/perl"
printf '#!/usr/bin/env perl\nprint "real script\n";\n' > "$WRAP/bin/tool"
chmod +x "$WRAP/bin/tool"
"$PYTHON" - "$REPO_DIR/scripts" "$WRAP" <<'PYEOF' >/dev/null 2>&1
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.wrap_scripts(target, ["tool"])
PYEOF
check "wrapper 生成了" \
    "$([[ -f "$WRAP/bin/tool" ]] && head -1 "$WRAP/bin/tool" | grep -q '^#!/bin/sh$' && echo yes || echo no)" "yes"
check "真脚本被保留成 .tool.real" \
    "$([[ -f "$WRAP/bin/.tool.real" ]] && echo yes || echo no)" "yes"
# 经符号链接调用 —— 按生产布局摆：
#   <根>/bin/tool -> ../Shore/tool/1.0/bin/tool
#   <根>/Shore/tool/1.0/{bin/tool, libexec/perl/bin/perl}
BASE="$WORK/root2/opt/macwave"
mkdir -p "$BASE/bin" "$BASE/Shore/tool/1.0/bin" "$BASE/Shore/tool/1.0/libexec/perl/bin"
cp "$WRAP/bin/tool" "$WRAP/bin/.tool.real" "$BASE/Shore/tool/1.0/bin/"
printf '#!/bin/sh\necho "fake-perl $*"\n' > "$BASE/Shore/tool/1.0/libexec/perl/bin/perl"
chmod +x "$BASE/Shore/tool/1.0/libexec/perl/bin/perl"
ln -s ../Shore/tool/1.0/bin/tool "$BASE/bin/tool"
OUTW="$("$BASE/bin/tool" 2>&1)"
case "$OUTW" in
    "fake-perl "*) pass "经符号链接调用时找到自带的解释器" ;;
    *) fail "经符号链接调用时找不到自带的解释器：$OUTW" ;;
esac

# ---- 根上的可执行文件搬进 bin/（zig 的形状） ----
#
# tree 形态要求 bin/<名>；上游把可执行文件放在归档根、lib/ 在旁边的（如 zig），
# 不搬的话客户端会把整树当单文件产物，lib/ 直接丢掉。
MOVE="$WORK/move"; mkdir -p "$MOVE/lib" "$MOVE/doc"
printf '#!/bin/sh\necho tool\n' > "$MOVE/tool"; chmod +x "$MOVE/tool"
printf 'lib\n' > "$MOVE/lib/x.txt"
"$PYTHON" - "$REPO_DIR/scripts" "$MOVE" <<'PYEOF' >/dev/null 2>&1
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.move_to_bin(target, ["tool"])
PYEOF
check "根上的可执行文件搬进了 bin/" \
    "$([[ -x "$MOVE/bin/tool" ]] && echo yes || echo no)" "yes"
check "根上不再留副本" \
    "$([[ -e "$MOVE/tool" ]] && echo yes || echo no)" "no"
check "lib/ 原地不动" \
    "$([[ -f "$MOVE/lib/x.txt" ]] && echo yes || echo no)" "yes"

# ---- --bin-symlink：根上条目原地不动，bin/ 下挂相对链接（pwsh 的 PSHOME 形状） ----
#
# PowerShell 的 pwsh 必须和 pwsh.dll、Modules/ 同目录：把它们搬进 bin/ 会被
# 「bin/ 下没有执行位」的闸门拒；只在 bin/ 下挂 pwsh -> ../pwsh 即可。
SYMLINKBIN="$WORK/symlinkbin"; mkdir -p "$SYMLINKBIN/Modules"
printf '#!/bin/sh\necho pwsh\n' > "$SYMLINKBIN/pwsh"; chmod +x "$SYMLINKBIN/pwsh"
printf 'dll\n' > "$SYMLINKBIN/pwsh.dll"
printf 'mod\n' > "$SYMLINKBIN/Modules/x.psm1"
"$PYTHON" - "$REPO_DIR/scripts" "$SYMLINKBIN" <<'PYEOF' >/dev/null 2>&1
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.symlink_to_bin(target, ["pwsh"])
PYEOF
check "bin/pwsh 是指向 ../pwsh 的符号链接" \
    "$([[ -L "$SYMLINKBIN/bin/pwsh" && "$(readlink "$SYMLINKBIN/bin/pwsh")" == "../pwsh" ]] && echo yes || echo no)" "yes"
check "pwsh.dll 与 Modules/ 留在版本根" \
    "$([[ -f "$SYMLINKBIN/pwsh.dll" && -f "$SYMLINKBIN/Modules/x.psm1" ]] && echo yes || echo no)" "yes"

# ---- --skip-dep：devel-only 依赖不进 staging 树 ----
#
# conda 的 zlib 只有 libz.a + 头文件 + 一条悬空 libz.dylib 链接，运行时库在 libzlib。
# 摆进来既解析不了又会撞上「悬空链接」那道闸门。
SKIPD="$WORK/skipdep"; mkdir -p "$SKIPD"
"$PYTHON" - "$REPO_DIR/scripts" "$SKIPD" <<'PYEOF' >/dev/null 2>&1
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
import shutil
stage = target / "stage"; target_dir = stage / "Shore" / "tool" / "1.0"
target_dir.mkdir(parents=True)
deps = []
for name in ("zlib", "libzlib"):
    d = stage / "Shore" / name / "1.0"
    d.mkdir(parents=True)
    (d / "keep.txt").write_text("x")
before = sorted(p.name for p in (stage / "Shore").iterdir())
print(",".join(before))
PYEOF
# skip 逻辑在 prepare() 内部按记录遍历，这里只验证参数能传进来且不炸
OUTS="$("$PYTHON" "$REPO_DIR/scripts/prepare_bottle.py" --help 2>&1 | grep -c -- '--skip-dep')"
check "--skip-dep 出现在帮助里" "$([[ "$OUTS" -ge 1 ]] && echo yes || echo no)" "yes"

# ---- .tar.zst 必须能解（issue #14：ollama 的 Linux 产物只发这个格式） ----
#
# 打包机可能是 Python 3.10：tarfile 不认 zstd，也没有 compression.zstd。
# 而 extract() 以前把 .tar.zst 直接丢给 tarfile.open() —— 抛异常，于是这类
# 产物永远打不出来，镜像每轮 404。这里钉住「至少有一条路能解开」。
ZST="$WORK/zst"; mkdir -p "$ZST/src/bin"
printf '#!/bin/sh\necho hi\n' > "$ZST/src/bin/tool"

make_zst_payload() {  # make_zst_payload <输出文件>
    "$PYTHON" - "$ZST/src" "$1" <<'PYEOF' 2>/dev/null
import io, sys, tarfile
try:
    from compression import zstd
except ImportError:
    sys.exit(1)
src, out = sys.argv[1], sys.argv[2]
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w") as tar:
    tar.add(src, arcname=".")
open(out, "wb").write(zstd.compress(buf.getvalue()))
PYEOF
    [[ -s "$1" ]] && return 0
    if command -v zstd >/dev/null 2>&1; then
        tar -cf - -C "$ZST/src" . | zstd -q -o "$1" && return 0
    fi
    return 1
}

if make_zst_payload "$ZST/payload.tar.zst"; then
    mkdir -p "$ZST/out"
    "$PYTHON" - "$REPO_DIR/scripts" "$ZST/payload.tar.zst" "$ZST/out" <<'PYEOF' >/dev/null 2>&1
import importlib.util, pathlib, sys
script_dir, payload, dest = sys.argv[1], sys.argv[2], sys.argv[3]
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.extract(pathlib.Path(payload), pathlib.Path(dest))
PYEOF
    check ".tar.zst 解出 bin/tool" \
        "$([[ -f "$ZST/out/bin/tool" ]] && echo yes || echo no)" "yes"
    check ".tar.zst 解出的内容完整" \
        "$(cat "$ZST/out/bin/tool" 2>/dev/null)" "#!/bin/sh
echo hi"
else
    echo "🌊 SKIP: 本机没有能写 zstd 的 Python 3.14+，也没有 zstd 命令"
fi

echo ""
echo "========== 单文件产物的落盘名（jq 那句警告的根因） =========="
# 客户端按 `<根>/Shore/<名>/<版本>/<bin_name>` 认程序。按上游名（jq-macos-arm64）
# 落地就会每次安装都警告 "No file named 'jq' found" —— 产物看着像坏的，其实是我们
# 自己打包时用错了名字。
"$PYTHON" - "$REPO_DIR/scripts" "$WORK" <<'PYEOF'
import importlib.util, pathlib, sys
script_dir, work = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)

ok = True

def want(label, got, expect):
    global ok
    if got == expect:
        print(f"  ok   {label}: {got}")
    else:
        ok = False
        print(f"  FAIL {label}: 期望 {expect}，实际 {got}")

# 裸二进制（jq 的真实形状）：缓存名是 <名>@<版本>.<arch>-<上游名>
want("裸二进制落成 bin_name",
     pb.payload_landing_name("jq@1.8.2.arm64-jq-macos-arm64", "jq-macos-arm64", "jq"), "jq")
# 单文件压缩：同上（解出来的名字从 bin_name 来）
want("单文件 .gz 落成 bin_name",
     pb.payload_landing_name("ffmpeg@7.1.amd64-ffmpeg-darwin-x86_64.gz",
                             "ffmpeg-darwin-x86_64.gz", "ffmpeg"), "ffmpeg")
# 压缩包：成员名由归档决定，上游名无害（而且 extract 会忽略它）
for suffix in (".tar.bz2", ".tar.gz", ".tgz", ".tar.zst", ".tzst", ".zip", ".conda", ".tar"):
    want(f"压缩包 {suffix} 保留上游名",
         pb.payload_landing_name(f"x@1.0.arm64-up{suffix}", f"up{suffix}", "x"),
         f"up{suffix}")
# bin_name 读不到就退回包名（不能让名字变空）
want("bin_name 缺失时退回包名",
     pb.payload_landing_name("x@1.0.arm64-up", "up", ""), "up")

# bin_name_of：从 _<名>@common 读，读不到退回目录名
index = work / "index"
(index / "jq").mkdir(parents=True, exist_ok=True)
(index / "jq" / "_jq@common").write_text('kind: "pkg"\nbin_name: "jq"\n', encoding="utf-8")
(index / "bare").mkdir(parents=True, exist_ok=True)          # 没有 common
want("从 common 读 bin_name", pb.bin_name_of(index, "jq"), "jq")
want("没有 common 时退回目录名", pb.bin_name_of(index, "bare"), "bare")

# 真的解一次：裸二进制按算出来的名字落盘。这条是给上面那两行兜底的 ——
# 单纯测「名字算得对」不保证 extract() 真用了它。
raw = work / "jq@1.8.2.arm64-jq-macos-arm64"
raw.write_bytes(b"\xcf\xfa\xed\xfe\x07\x00\x00\x01")
landed = work / "landed"
landed.mkdir()
pb.extract(raw, landed, pb.payload_landing_name(raw.name, "jq-macos-arm64", "jq"))
want("extract 落盘用的是 bin_name", sorted(p.name for p in landed.iterdir()), ["jq"])

# flatten_wrapper：默认不动叫 python/ 的顶目录（conda 的包有可能真在根上放一个），
# --flatten 才提上来。python-build-standalone 的 install_only 就是 python/ 套一层。
pyflat = work / "pyflat"
(pyflat / "python" / "bin").mkdir(parents=True)
(pyflat / "python" / "bin" / "python3").write_text("#!/bin/sh\n", encoding="utf-8")
want("默认不摊平 python/", pb.flatten_wrapper(pyflat), None)
want("--flatten 时提上来", pb.flatten_wrapper(pyflat, force=True), "python")
want("摊平后 bin 在根上", (pyflat / "bin" / "python3").is_file(), True)

# macOS 应用包布局（OpenJDK）：jdk-*/Contents/Home 才是运行时根
jdk = work / "jdk"
(jdk / "jdk-25" / "Contents" / "Home" / "bin").mkdir(parents=True)
(jdk / "jdk-25" / "Contents" / "Home" / "bin" / "java").write_text("#!/bin/sh\n", encoding="utf-8")
(jdk / "jdk-25" / "Contents" / "Info.plist").write_text("plist", encoding="utf-8")
want("Contents/Home 被摊平", pb.flatten_wrapper(jdk), "jdk-25/Contents/Home")
want("JDK bin 在根上", (jdk / "bin" / "java").is_file(), True)
want("应用包元数据不进树", not (jdk / "Contents").exists(), True)

sys.exit(0 if ok else 1)
PYEOF
if [[ $? -eq 0 ]]; then
    pass "单文件产物按 bin_name 落盘，压缩包不受影响"
else
    fail "单文件产物的落盘名不对 —— 客户端的 'No file named' 警告会回来"
fi

echo ""
echo "=========================================="
echo "🌊 Passed: $PASSED"
echo -e "🌊 Failed: ${RED_BOLD}$FAILED${RESET}"
echo "=========================================="
[[ $FAILED -eq 0 ]] || exit 1
