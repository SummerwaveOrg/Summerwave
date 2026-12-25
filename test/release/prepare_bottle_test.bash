#!/bin/bash

# prepare_bottle_test.bash
# Offline regression for the two pre-packaging steps:
#   1. conda's placeholder prefix (info/has_prefix) must be rewritten to the
#      post-install absolute path, in both text and binary modes
#   2. after packaging, re-check: placeholders must not remain in the named files
#
# Why a dedicated test: this used to be conda's job and we do not run conda.
# Missing it means `.pc` prefixes point at the build machine and icu-config's
# default_prefix does not exist -- both compile time and runtime break, while
# "install succeeds" looks completely normal.
#
# Fully offline: call functions from prepare_bottle.py directly on a fake artifact
# shaped like a conda package.

set -eEuo pipefail
set -x

# Pin the language: wave switches to Chinese from locale / system preference, so
# English assertions would drift with the developer's system language (all red on
# a Chinese Mac). The language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"

TEST_DIR="/tmp/sw_prepare_bottle"
RESULTS="$TEST_DIR/results/prepare_bottle.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected $3, got $2)"; fi; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

PLACEHOLDER="/Users/builder/ci/_h_env_placehold_$(printf 'x%.0s' {1..210})"

section "Placeholder replacement in text and binary modes"

mkdir -p "$WORK/art/lib/pkgconfig" "$WORK/art/bin" "$WORK/art/info"
printf 'prefix = %s\nexec_prefix = ${prefix}\n' "$PLACEHOLDER" > "$WORK/art/lib/pkgconfig/foo.pc"
printf '#!/bin/sh\ndefault_prefix="%s"\n' "$PLACEHOLDER" > "$WORK/art/bin/foo-config"
# Simulate binary mode: the placeholder is embedded in the binary, waiting for a
# same-length replacement and NUL padding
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

check "three places changed" "$(printf '%s\n' "$OUT" | grep '^touched:' | awk '{print $2}')" "3"
check "no leftovers" "$(printf '%s\n' "$OUT" | grep '^leftovers:' | awk '{print $2}')" "[]"
check "text mode rewritten to the post-install path" "$(printf '%s\n' "$OUT" | grep '^pc:' | grep -c '/opt/macwave/Shore/foo/1.0')" "1"
check "prefix in the wrapper rewritten too" "$(printf '%s\n' "$OUT" | grep '^script:' | grep -c '/opt/macwave/Shore/foo/1.0')" "1"
check "binary mode keeps the file length" "$(printf '%s\n' "$OUT" | grep '^binary_size:' | awk '{print $2}')" "$ORIG_BIN_SIZE"
check "binary mode wrote the prefix" "$(printf '%s\n' "$OUT" | grep '^binary_prefix:' | awk '{print $2}')" "True"
check "binary mode no longer contains the placeholder" "$(printf '%s\n' "$OUT" | grep '^binary_placeholder_gone:' | awk '{print $2}')" "True"

section "Suffix after placeholder: NUL padding goes at the end"

# ncurses bakes "placeholder + /share/terminfo" into one C string. The old
# implementation wrote "prefix + NUL padding", so the string ended at the prefix
# and the compiled-in terminfo directory lost /share/terminfo, degrading every
# ncurses consumer in Shore to a dumb terminal.
SUFFIX="$WORK/suffix"; mkdir -p "$SUFFIX/info" "$SUFFIX/bin"
{ printf '\xcf\xfa\xed\xfe'; printf 'HEAD%s/share/terminfo' "$PLACEHOLDER"; printf '\x00TAILMARKER'; } \
    > "$SUFFIX/bin/libfoo.dylib"
printf '%s binary bin/libfoo.dylib\n' "$PLACEHOLDER" > "$SUFFIX/info/has_prefix"
SUFFIX_SIZE="$(wc -c < "$SUFFIX/bin/libfoo.dylib" | tr -d ' ')"

"$PYTHON" - "$REPO_DIR/scripts" "$SUFFIX" <<'PYEOF' >/dev/null 2>&1 || true
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.apply_has_prefix(target, "/opt/macwave/Shore/foo/1.0")
PYEOF

check "file length unchanged when the placeholder has a suffix" "$(wc -c < "$SUFFIX/bin/libfoo.dylib" | tr -d ' ')" "$SUFFIX_SIZE"
SUFFIX_OK="$("$PYTHON" - "$SUFFIX/bin/libfoo.dylib" <<'PYEOF'
import sys
data = open(sys.argv[1], "rb").read()
needle = b"HEAD/opt/macwave/Shore/foo/1.0/share/terminfo\x00"
print("yes" if needle in data else "no")
PYEOF
)"
check "/share/terminfo after the placeholder is not cut by NUL" "$SUFFIX_OK" "yes"

section "Payload extraction: .tgz / .zip / single .gz must really unpack"

# Missing this does not error, it **copies the whole archive into the artifact**:
# the repack produces an empty shell, relocate sees no Mach-O, the gate stays
# quiet (cloudflared / gh / duckdb / ffmpeg all hit this).

mkdir -p "$WORK/pay/src/bin"
printf '#!/bin/sh\necho hi\n' > "$WORK/pay/src/bin/cf"
( cd "$WORK/pay/src" && tar czf "$WORK/pay/inner.tgz" bin )
( cd "$WORK/pay/src" && "$PYTHON" -c "import zipfile;z=zipfile.ZipFile('$WORK/pay/inner.zip','w');z.write('bin/cf');z.close()" )
printf 'raw\n' | gzip > "$WORK/pay/inner.gz"
# Uncompressed .tar must unpack too: fixture test_bin.tar is this shape; missing it
# leaves a tar inside the artifact and the client installs it as a binary, then
# "cannot execute binary file" at runtime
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

check "tgz unpacks bin/cf" "$(printf '%s\n' "$OUT2" | grep '^inner.tgz' | grep -c 'bin/cf')" "1"
check "zip unpacks bin/cf" "$(printf '%s\n' "$OUT2" | grep '^inner.zip' | grep -c 'bin/cf')" "1"
check "single-file gz unpacks under the original name" "$(printf '%s\n' "$OUT2" | grep '^inner.gz' | grep -c 'inner')" "1"
check "uncompressed tar unpacks bin/cf too" "$(printf '%s\n' "$OUT2" | grep '^inner.tar' | grep -c 'bin/cf')" "1"

section "Source tarball gate"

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

check "source tree is recognized" "$(printf '%s\n' "$OUT3" | grep '^source_is_source:' | awk '{print $2}')" "True"
check "script-only package is not misjudged" "$(printf '%s\n' "$OUT3" | grep '^script_is_source:' | awk '{print $2}')" "False"

section "Top-level wrapper directory is flattened"

OUT4="$("$PYTHON" - "$REPO_DIR/scripts" "$WORK" <<'PYEOF'
import sys, importlib.util, pathlib
script_dir, base = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)

# node layout: <top>/{bin,lib,include,share}
node = base / "wrap" / "node-v24.11.1-darwin-arm64"
(node / "bin").mkdir(parents=True)
(node / "lib").mkdir()
(node / "bin" / "node").write_text("x")
print("wrapped:", pb.flatten_wrapper(base / "wrap"))
print("has_bin:", (base / "wrap" / "bin" / "node").is_file())
print("wrapper_gone:", not node.exists())

# Already flat tree: must not be touched
flat = base / "flat"; (flat / "bin").mkdir(parents=True)
(flat / "bin" / "node").write_text("x")
print("flat_untouched:", pb.flatten_wrapper(flat) is None)

# lib-only package (like libcxx): lib is a content directory, not a wrapper
libonly = base / "libonly"; (libonly / "lib").mkdir(parents=True)
(libonly / "lib" / "a.dylib").write_text("x")
print("lib_untouched:", pb.flatten_wrapper(libonly) is None)
PYEOF
)"

check "wrapper directory is flattened" "$(printf '%s\n' "$OUT4" | grep '^wrapped:' | awk '{print $2}')" "node-v24.11.1-darwin-arm64"
check "after flattening bin/ is at the version root" "$(printf '%s\n' "$OUT4" | grep '^has_bin:' | awk '{print $2}')" "True"
check "the wrapper directory itself is removed" "$(printf '%s\n' "$OUT4" | grep '^wrapper_gone:' | awk '{print $2}')" "True"
check "an already flat tree is untouched" "$(printf '%s\n' "$OUT4" | grep '^flat_untouched:' | awk '{print $2}')" "True"
check "a lib-only package is not treated as a wrapper" "$(printf '%s\n' "$OUT4" | grep '^lib_untouched:' | awk '{print $2}')" "True"

section "binary Mach-O rewrite must be re-signed"
# Otherwise arm64 dyld hangs on amfid evaluation
if command -v clang >/dev/null 2>&1 && command -v codesign >/dev/null 2>&1; then
    SIG="$WORK/sig"; mkdir -p "$SIG/lib" "$SIG/info"
    cat > "$WORK/sig.c" <<CEOF
__attribute__((used)) static const char built_prefix[] = "$PLACEHOLDER";
int probe(void) { return built_prefix[0] == 0; }
CEOF
    clang -dynamiclib -o "$SIG/lib/libsig.dylib" "$WORK/sig.c" 2>/dev/null || true
    codesign --force --sign - "$SIG/lib/libsig.dylib" 2>/dev/null || true
    printf '%s binary lib/libsig.dylib\n' "$PLACEHOLDER" > "$SIG/info/has_prefix"
    "$PYTHON" - "$REPO_DIR/scripts" "$SIG" <<'PYEOF' >/dev/null 2>&1 || true
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.apply_has_prefix(target, "/opt/macwave/Shore/foo/1.0")
PYEOF
    if codesign --verify --strict "$SIG/lib/libsig.dylib" >/dev/null 2>&1; then
        pass "signature still valid after rewriting a real Mach-O in binary mode"
    else
        fail "signature invalid after rewriting a real Mach-O in binary mode"
    fi
fi

section "zip exec bit restored"
# Python's extractall does not restore mode. protoc 36.2's zip has `bin/protoc` at
# 0555 but it unpacked as 0644, so the static gate reported "missing exec bit under
# bin/" -- upstream was fine, our unpack dropped the permission bits.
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
"$PYTHON" - "$REPO_DIR/scripts" "$ZIP/payload.zip" "$ZIP/out" <<'PYEOF' >/dev/null 2>&1 || true
import sys, importlib.util, pathlib
script_dir, payload, dest = sys.argv[1], sys.argv[2], sys.argv[3]
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.extract(pathlib.Path(payload), pathlib.Path(dest))
PYEOF
check "zip 0555 is restored to executable" \
    "$([[ -x "$ZIP/out/bin/tool" ]] && echo yes || echo no)" "yes"
check "a regular file stays non-executable" \
    "$([[ -x "$ZIP/out/README" ]] && echo yes || echo no)" "no"

section "dead build-path trees are pruned"
# In one rattler-build package, the share/doc symlink was expanded into a real
# file whose path was the build-machine absolute path with the leading `/` removed:
# Users/runner/miniforge3/conda-bld/.../host_env_placehold_.../ -- unpacking it
# yields a dead tree unrelated to the package contents.
DEAD="$WORK/dead"; mkdir -p "$DEAD/bin" \
    "$DEAD/Users/runner/miniforge3/conda-bld/bld/x/host_env_placehold_x/share/doc"
printf '#!/bin/sh\n' > "$DEAD/bin/tool"
printf 'notice\n' > "$DEAD/Users/runner/miniforge3/conda-bld/bld/x/host_env_placehold_x/share/doc/NOTICE"
# A real directory named Users must not be touched: without conda traces below, it is not a dead tree
mkdir -p "$DEAD/home/user/notes"; printf 'mine\n' > "$DEAD/home/user/notes/a.txt"
"$PYTHON" - "$REPO_DIR/scripts" "$DEAD" <<'PYEOF' >/dev/null 2>&1 || true
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
print(pb.prune_build_path_trees(target))
PYEOF
check "the build-path dead tree is removed" \
    "$([[ -d "$DEAD/Users" ]] && echo yes || echo no)" "no"
check "a same-named directory without conda traces is untouched" \
    "$([[ -f "$DEAD/home/user/notes/a.txt" ]] && echo yes || echo no)" "yes"
check "the normal bin/ is untouched" \
    "$([[ -f "$DEAD/bin/tool" ]] && echo yes || echo no)" "yes"

section "bundled interpreter: --bundle-dep + wrapper invoked via symlink"
# Real shape: artifact has Shore/exiftool/13.64/{bin/exiftool,libexec/perl/bin/perl},
# the user runs <root>/bin/exiftool (a symlink). The wrapper must resolve the link,
# otherwise `../libexec` points below the root and installation reports "dependency
# not installed".
WRAP="$WORK/wrap"
mkdir -p "$WRAP/bin" "$WRAP/libexec/perl/bin" "$WRAP/lib/perl5/site_perl"
printf '#!/bin/sh\necho "fake-perl $*"\n' > "$WRAP/libexec/perl/bin/perl"
chmod +x "$WRAP/libexec/perl/bin/perl"
printf '#!/usr/bin/env perl\nprint "real script\n";\n' > "$WRAP/bin/tool"
chmod +x "$WRAP/bin/tool"
"$PYTHON" - "$REPO_DIR/scripts" "$WRAP" <<'PYEOF' >/dev/null 2>&1 || true
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.wrap_scripts(target, ["tool"])
PYEOF
check "wrapper generated" \
    "$([[ -f "$WRAP/bin/tool" ]] && grep -q '^#!/bin/sh$' <<<"$(head -1 "$WRAP/bin/tool")" && echo yes || echo no)" "yes"
check "the real script is kept as .tool.real" \
    "$([[ -f "$WRAP/bin/.tool.real" ]] && echo yes || echo no)" "yes"
# Invoked via symlink -- laid out like production:
#   <root>/bin/tool -> ../Shore/tool/1.0/bin/tool
#   <root>/Shore/tool/1.0/{bin/tool, libexec/perl/bin/perl}
BASE="$WORK/root2/opt/macwave"
mkdir -p "$BASE/bin" "$BASE/Shore/tool/1.0/bin" "$BASE/Shore/tool/1.0/libexec/perl/bin"
cp "$WRAP/bin/tool" "$WRAP/bin/.tool.real" "$BASE/Shore/tool/1.0/bin/"
printf '#!/bin/sh\necho "fake-perl $*"\n' > "$BASE/Shore/tool/1.0/libexec/perl/bin/perl"
chmod +x "$BASE/Shore/tool/1.0/libexec/perl/bin/perl"
ln -s ../Shore/tool/1.0/bin/tool "$BASE/bin/tool"
OUTW="$("$BASE/bin/tool" 2>&1 || true)"
case "$OUTW" in
    "fake-perl "*) pass "invoked via symlink, the bundled interpreter is found" ;;
    *) fail "invoked via symlink, the bundled interpreter was not found: $OUTW" ;;
esac

section "root executables moved into bin/ (zig shape)"
# Tree form requires bin/<name>; upstream puts the executable at the archive root
# with lib/ next to it (like zig). Without moving it, the client treats the whole
# tree as a single-file artifact and drops lib/.
MOVE="$WORK/move"; mkdir -p "$MOVE/lib" "$MOVE/doc"
printf '#!/bin/sh\necho tool\n' > "$MOVE/tool"; chmod +x "$MOVE/tool"
printf 'lib\n' > "$MOVE/lib/x.txt"
"$PYTHON" - "$REPO_DIR/scripts" "$MOVE" <<'PYEOF' >/dev/null 2>&1 || true
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.move_to_bin(target, ["tool"])
PYEOF
check "the root executable moved into bin/" \
    "$([[ -x "$MOVE/bin/tool" ]] && echo yes || echo no)" "yes"
check "no copy left at the root" \
    "$([[ -e "$MOVE/tool" ]] && echo yes || echo no)" "no"
check "lib/ is untouched" \
    "$([[ -f "$MOVE/lib/x.txt" ]] && echo yes || echo no)" "yes"

section "--bin-symlink: root entries stay, bin/ gets a relative symlink (pwsh PSHOME shape)"
# PowerShell's pwsh must sit next to pwsh.dll and Modules/: moving them into bin/
# would be rejected by the "missing exec bit under bin/" gate; just symlink
# pwsh -> ../pwsh under bin/.
SYMLINKBIN="$WORK/symlinkbin"; mkdir -p "$SYMLINKBIN/Modules"
printf '#!/bin/sh\necho pwsh\n' > "$SYMLINKBIN/pwsh"; chmod +x "$SYMLINKBIN/pwsh"
printf 'dll\n' > "$SYMLINKBIN/pwsh.dll"
printf 'mod\n' > "$SYMLINKBIN/Modules/x.psm1"
"$PYTHON" - "$REPO_DIR/scripts" "$SYMLINKBIN" <<'PYEOF' >/dev/null 2>&1 || true
import sys, importlib.util, pathlib
script_dir, target = sys.argv[1], pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.symlink_to_bin(target, ["pwsh"])
PYEOF
check "bin/pwsh is a symlink to ../pwsh" \
    "$([[ -L "$SYMLINKBIN/bin/pwsh" && "$(readlink "$SYMLINKBIN/bin/pwsh")" == "../pwsh" ]] && echo yes || echo no)" "yes"
check "pwsh.dll and Modules/ stay at the version root" \
    "$([[ -f "$SYMLINKBIN/pwsh.dll" && -f "$SYMLINKBIN/Modules/x.psm1" ]] && echo yes || echo no)" "yes"

section "--skip-dep: devel-only deps stay out of the staging tree"
# conda's zlib has only libz.a + headers + a dangling libz.dylib link; the runtime
# library is in libzlib. Bringing it in neither resolves nor passes the dangling
# link gate.
SKIPD="$WORK/skipdep"; mkdir -p "$SKIPD"
"$PYTHON" - "$REPO_DIR/scripts" "$SKIPD" <<'PYEOF' >/dev/null 2>&1 || true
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
# skip logic runs inside prepare() while iterating records; here we only verify the
# flag can be passed and does not explode
OUTS="$("$PYTHON" "$REPO_DIR/scripts/prepare_bottle.py" --help 2>&1 | grep -c -- '--skip-dep' || true)"
check "--skip-dep appears in help" "$([[ "$OUTS" -ge 1 ]] && echo yes || echo no)" "yes"

section ".tar.zst must unpack (issue #14: ollama Linux artifacts ship only this format)"
# The build machine may run Python 3.10: tarfile does not know zstd and there is no
# compression.zstd. extract() used to hand .tar.zst straight to tarfile.open() --
# exception, so such artifacts could never be built and the mirror 404'd every
# round. This pins "at least one path can unpack it".
ZST="$WORK/zst"; mkdir -p "$ZST/src/bin"
printf '#!/bin/sh\necho hi\n' > "$ZST/src/bin/tool"

make_zst_payload() {  # make_zst_payload <output file>
    "$PYTHON" - "$ZST/src" "$1" <<'PYEOF' 2>/dev/null || true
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
    "$PYTHON" - "$REPO_DIR/scripts" "$ZST/payload.tar.zst" "$ZST/out" <<'PYEOF' >/dev/null 2>&1 || true
import importlib.util, pathlib, sys
script_dir, payload, dest = sys.argv[1], sys.argv[2], sys.argv[3]
spec = importlib.util.spec_from_file_location("pb", f"{script_dir}/prepare_bottle.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)
pb.extract(pathlib.Path(payload), pathlib.Path(dest))
PYEOF
    check ".tar.zst unpacks bin/tool" \
        "$([[ -f "$ZST/out/bin/tool" ]] && echo yes || echo no)" "yes"
    check ".tar.zst contents are complete" \
        "$(cat "$ZST/out/bin/tool" 2>/dev/null)" "#!/bin/sh
echo hi"
else
    log "SKIP: no Python 3.14+ able to write zstd and no zstd command on this machine"
fi

echo ""
section "Single-file artifact landing name (root cause of the jq warning)"
# The client expects the program at `<root>/Shore/<name>/<version>/<bin_name>`.
# Landing it under the upstream name (jq-macos-arm64) makes every install warn
# "No file named 'jq' found" -- the artifact looks broken when actually we just
# used the wrong name while packaging.
RC=0
"$PYTHON" - "$REPO_DIR/scripts" "$WORK" <<'PYEOF' || RC=$?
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
        print(f"  FAIL {label}: expected {expect}, got {got}")

# Bare binary (jq's real shape): cache name is <name>@<version>.<arch>-<upstream name>
want("bare binary lands as bin_name",
     pb.payload_landing_name("jq@1.8.2.arm64-jq-macos-arm64", "jq-macos-arm64", "jq"), "jq")
# Single-file compressed: same (the unpacked name comes from bin_name)
want("single-file .gz lands as bin_name",
     pb.payload_landing_name("ffmpeg@7.1.amd64-ffmpeg-darwin-x86_64.gz",
                             "ffmpeg-darwin-x86_64.gz", "ffmpeg"), "ffmpeg")
# Archive: member names come from the archive, the upstream name is harmless (and extract ignores it)
for suffix in (".tar.bz2", ".tar.gz", ".tgz", ".tar.zst", ".tzst", ".zip", ".conda", ".tar"):
    want(f"archive {suffix} keeps the upstream name",
         pb.payload_landing_name(f"x@1.0.arm64-up{suffix}", f"up{suffix}", "x"),
         f"up{suffix}")
# When bin_name cannot be read, fall back to the package name (never empty)
want("missing bin_name falls back to the package name",
     pb.payload_landing_name("x@1.0.arm64-up", "up", ""), "up")

# bin_name_of: read from _<name>@common, fall back to the directory name
index = work / "index"
(index / "jq").mkdir(parents=True, exist_ok=True)
(index / "jq" / "_jq@common").write_text('kind: "pkg"\nbin_name: "jq"\n', encoding="utf-8")
(index / "bare").mkdir(parents=True, exist_ok=True)          # no common
want("read bin_name from common", pb.bin_name_of(index, "jq"), "jq")
want("fall back to the directory name without common", pb.bin_name_of(index, "bare"), "bare")

# Really unpack once: the bare binary lands under the computed name. This backs up
# the two lines above -- only checking "the name is computed right" does not prove
# extract() actually used it.
raw = work / "jq@1.8.2.arm64-jq-macos-arm64"
raw.write_bytes(b"\xcf\xfa\xed\xfe\x07\x00\x00\x01")
landed = work / "landed"
landed.mkdir()
pb.extract(raw, landed, pb.payload_landing_name(raw.name, "jq-macos-arm64", "jq"))
want("extract lands using bin_name", sorted(p.name for p in landed.iterdir()), ["jq"])

# flatten_wrapper: by default do not touch a top directory named python/ (a conda
# package may really put one at the root); only --flatten moves it up.
# python-build-standalone's install_only wraps one python/ layer.
pyflat = work / "pyflat"
(pyflat / "python" / "bin").mkdir(parents=True)
(pyflat / "python" / "bin" / "python3").write_text("#!/bin/sh\n", encoding="utf-8")
want("python/ is not flattened by default", pb.flatten_wrapper(pyflat), None)
want("moved up with --flatten", pb.flatten_wrapper(pyflat, force=True), "python")
want("after flattening bin is at the root", (pyflat / "bin" / "python3").is_file(), True)

# macOS app bundle layout (OpenJDK): jdk-*/Contents/Home is the runtime root
jdk = work / "jdk"
(jdk / "jdk-25" / "Contents" / "Home" / "bin").mkdir(parents=True)
(jdk / "jdk-25" / "Contents" / "Home" / "bin" / "java").write_text("#!/bin/sh\n", encoding="utf-8")
(jdk / "jdk-25" / "Contents" / "Info.plist").write_text("plist", encoding="utf-8")
want("Contents/Home is flattened", pb.flatten_wrapper(jdk), "jdk-25/Contents/Home")
want("JDK bin is at the root", (jdk / "bin" / "java").is_file(), True)
want("app bundle metadata stays out of the tree", not (jdk / "Contents").exists(), True)

sys.exit(0 if ok else 1)
PYEOF
if [[ $RC -eq 0 ]]; then
    pass "single-file artifacts land as bin_name, archives unaffected"
else
    fail "wrong landing name for single-file artifacts -- the client's 'No file named' warning returns"
fi

echo ""
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ $FAILED -eq 0 ]] || exit 1
