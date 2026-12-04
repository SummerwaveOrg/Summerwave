#!/bin/bash

# swipl/build.sh —— 从源码编 SWI-Prolog（整树产物）
#
# 上游：https://www.swi-prolog.org/download/stable/src/swipl-<版本>.tar.gz
# 产物：swipl@<版本>.macos-<arch>.tar.bz2，归档根 = 版本目录的内容
#       （bin/ lib/ share/）；索引里的包名与 bin_name 都是 `swipl`
#
# **为什么自建**：conda-forge 的 swi-prolog 只有 linux-64，macOS 一个二进制都没有；
# 上游 GitHub 的 Release 只发 Windows 安装包。macOS 要就得自己编。
#
# 四条约束，别改：
#   1. 固定上游版本与源码 sha256（下面两个值取自官方 tarball，2026-12-02 实测）；
#   2. 依赖**一律指向我们自己的树**（gmp / zlib / openssl / ncurses）。不指的话
#      CMake 会捡到构建机上的 Homebrew（openssl@4、utf8proc）与 MacPorts
#      （/opt/local 下的 gmp、ncurses、form）—— 那些路径在用户机上不存在；
#   3. 关掉会拉外部库的可选包：bdb（BerkeleyDB）、xpce（GUI）、odbc、
#      Python 桥（janus，要 Homebrew 的 Python.framework）、JPL（要 JDK）；
#   4. 顺序只能是「编 → 改 @rpath → 重定位 → 签名 → 打包」。重定位会作废已有签名。
#
# 关于 @rpath：conda 的 gmp/zlib/ncurses 自己的 install_name 就是
# `@rpath/libgmp.10.dylib` 这种形式，链接器会原样记下来，而 SWI 的 LC_RPATH 指向的是
# **构建时的暂存目录**。重定位会把那条 LC_RPATH 摘掉，`@rpath/…` 就无从解析 ——
# 所以打包前要先把这些引用改成 `@loader_path` 相对引用（下半段 rewrite_rpath 干这个）。
#
# 用法：bash swipl/build.sh [arch]        arch 默认 arm64
# 依赖：Xcode 命令行工具（clang、codesign、tar、curl）、cmake、ninja、pkg-config，
#       以及能取到我们 Deps 产物的环境（SUMMERWAVE_DEPS_DOMAIN，见 docs/ADD-PACKAGE-CHECKLIST）。

set -eE
set -u
set -o pipefail

NAME="swipl"
VERSION="11.0.1"
SRC_SHA256="f976bec4351143b7219bf1ba65a72e9a1183d44cd44813b944723b6df49db92f"
SRC_URL="https://www.swi-prolog.org/download/stable/src/swipl-${VERSION}.tar.gz"

# 依赖的版本。改版本时索引记录里的 deps 也要一起改。
GMP_VERSION="6.3.0"
ZLIB_VERSION="1.2.13"
OPENSSL_VERSION="3.6.5"
NCURSES_VERSION="6.6"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/../out}"
ARCH="${1:-arm64}"

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'
say() { printf '%b\n' "$*"; }
die() { printf '%b\n' "${RED_BOLD}🌊 Error: $*${RESET}" >&2; exit 1; }

FETCH="$HERE/../scripts/fetch.sh"
[ -f "$FETCH" ] || die "fetch.sh not found: $FETCH"
BUILD_ENV="$HERE/../scripts/build-env.sh"
[ -f "$BUILD_ENV" ] || die "build-env.sh not found: $BUILD_ENV"
# shellcheck source=../scripts/build-env.sh
source "$BUILD_ENV"

for tool in curl cmake ninja clang codesign tar python3 pkg-config; do
    command -v "$tool" >/dev/null 2>&1 \
        || die "$tool not found (install the Xcode command line tools and cmake/ninja/pkgconf)"
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/swipl-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

say "${GREEN}🌊 Downloading SWI-Prolog ${VERSION}${RESET}"
# SRC_TARBALL 只用于「已经手工下过一份」的场合（swi-prolog.org 在有些链路上只有
# 几十 KB/s，17 MB 要跑半小时）。照常还是走 fetch.sh。
if [[ -n "${SRC_TARBALL:-}" ]]; then
    say "   reusing $SRC_TARBALL"
    cp "$SRC_TARBALL" "$WORK/swipl.tar.gz"
else
    bash "$FETCH" "$SRC_URL" "$WORK/swipl.tar.gz"
fi
echo "${SRC_SHA256}  $WORK/swipl.tar.gz" | shasum -a 256 -c - >/dev/null \
    || die "source tarball does not match the pinned sha256"
tar -xzf "$WORK/swipl.tar.gz" -C "$WORK"
SRC="$WORK/swipl-${VERSION}"
[ -d "$SRC" ] || die "unpacked directory not found: $SRC"

mw_build_env "$ARCH"

PREFIX="$(mw_prefix "$NAME" "$VERSION")"     # 装完之后的绝对路径，烘进 cmake
STAGE_ROOT="$WORK/root"                      # ≙ 安装根 /
TREE="$STAGE_ROOT$PREFIX"
DEPS_STAGE="$WORK/deps"                      # 依赖树单独摆一份，用来算相对路径

# -------------------- 1. 摆依赖树 --------------------
#
# 重定位按「运行时布局」算相对路径：要看到 Shore/<名>/<版本> 才算得出
# `@loader_path/../../gmp/6.3.0/lib/…`。所以先把依赖解到一棵假根下面，
# 编的时候也直接指向它们。
[ -n "${SUMMERWAVE_DEPS_DOMAIN:-}" ] \
    || die "SUMMERWAVE_DEPS_DOMAIN is not set; it is where our deps artifacts live"

TAG="$(mw_bottle_tag "$ARCH")"

fetch_dep() {
    local name="$1" version="$2"
    local dir="$DEPS_STAGE/Shore/$name/$version"
    local url="${SUMMERWAVE_DEPS_DOMAIN%/}/$name/$name@${version}.${TAG}.tar.bz2"
    say "   dep: $name $version"
    mkdir -p "$dir"
    curl -sSfL --max-time 300 -o "$WORK/$name.tar.bz2" "$url" || die "cannot download $url"
    tar -xjf "$WORK/$name.tar.bz2" -C "$dir"
}

say "${GREEN}🌊 Staging dependencies${RESET}"
fetch_dep gmp "$GMP_VERSION"
fetch_dep zlib "$ZLIB_VERSION"
fetch_dep openssl "$OPENSSL_VERSION"
fetch_dep ncurses "$NCURSES_VERSION"

DEP_GMP="$DEPS_STAGE/Shore/gmp/$GMP_VERSION"
DEP_ZLIB="$DEPS_STAGE/Shore/zlib/$ZLIB_VERSION"
DEP_OPENSSL="$DEPS_STAGE/Shore/openssl/$OPENSSL_VERSION"
DEP_NCURSES="$DEPS_STAGE/Shore/ncurses/$NCURSES_VERSION"

# -------------------- 2. configure + build --------------------
#
# OPENSSL_CONF：我们那份 openssl 的 OPENSSLDIR 被烘成了 `$PREFIX/ssl`（安装后的
# 绝对路径），构建机上没有那个目录，于是构建期任何用到 TLS 的步骤都会
# `Can't open "…/openssl.cnf"`。指向暂存的那份 —— 只影响构建期。
#
# PKG_CONFIG_LIBDIR：把 pkg-config 的视野限制在我们自己的树上。不限制的话
# `pkg_check_modules(UTF8PROC …)` 会捡到 Homebrew 的 utf8proc，产物就带着
# /opt/homebrew 的绝对路径。
say "${GREEN}🌊 Configuring (cmake + ninja)${RESET}"
# CMake 的 FindPkgConfig 只认自己的搜索列表，不一定能看见 PATH 里的 pkg-config
# （这台机器上就找不到，报 "Could NOT find PkgConfig"）。直接给绝对路径。
PKG_CONFIG_BIN="$(command -v pkg-config || command -v pkgconf)" \
    || die "pkg-config not found (brew install pkgconf)"
export PKG_CONFIG_BIN
export PKG_CONFIG_LIBDIR="$DEP_ZLIB/lib/pkgconfig:$DEP_OPENSSL/lib/pkgconfig:$DEP_NCURSES/lib/pkgconfig"
export PKG_CONFIG_PATH="$PKG_CONFIG_LIBDIR"
export OPENSSL_CONF="$DEP_OPENSSL/ssl/openssl.cnf"

CMAKE_ARGS=(
    -G Ninja
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_INSTALL_PREFIX="$PREFIX"
    -DINSTALL_DOCUMENTATION=OFF
    -DPKG_CONFIG_EXECUTABLE="$PKG_CONFIG_BIN"
    -DCMAKE_OSX_ARCHITECTURES="$(mw_clang_arch "$ARCH")"
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$(mw_deployment_target "$ARCH")"
    # SWI 拿 CMAKE_SYSTEM_PROCESSOR 拼架构子目录（lib/swipl/lib/<arch>-darwin）。
    # 交叉编时那个值是**构建机**的，所以必须显式给，否则 amd64 产物里的
    # @loader_path 会指向 arm64-darwin。
    -DSWIPL_ARCH="$(mw_clang_arch "$ARCH")-darwin"
    -DGMP_INCLUDE_DIRS="$DEP_GMP/include"
    -DGMP_LIBRARIES="$DEP_GMP/lib/libgmp.dylib"
    -DGMP_LIBRARIES_DIR="$DEP_GMP/lib"
    -DZLIB_ROOT="$DEP_ZLIB"
    -DOPENSSL_ROOT_DIR="$DEP_OPENSSL"
    -DCURSES_INCLUDE_PATH="$DEP_NCURSES/include"
    -DCURSES_LIBRARY="$DEP_NCURSES/lib/libncurses.dylib"
    -DCURSES_NCURSES_LIBRARY="$DEP_NCURSES/lib/libncurses.dylib"
    -DFORM_LIBRARY="$DEP_NCURSES/lib/libform.dylib"
    -DSWIPL_PACKAGES_BDB=OFF
    -DSWIPL_PACKAGES_XPCE=OFF
    -DSWIPL_PACKAGES_ODBC=OFF
    -DSWIPL_PACKAGES_PYTHON=OFF
    -DSWIPL_PACKAGES_JAVA=OFF
)

cmake -S "$SRC" -B "$WORK/build" "${CMAKE_ARGS[@]}"
DESTDIR="$STAGE_ROOT" ninja -C "$WORK/build" install

[ -x "$TREE/bin/swipl" ] || die "install did not produce $TREE/bin/swipl"

# -------------------- 3. @rpath → @loader_path --------------------
#
# 判据与 relocate_rpath.py 对绝对引用用的是同一套：在树里找到依赖的真实位置，
# 写成相对路径。找不到就退出 —— 那说明还有东西链在外面。
rewrite_rpath() {
    python3 - "$1" <<'PY'
import os, subprocess, sys

root = sys.argv[1]
index = {}
for dirpath, _dirs, files in os.walk(root):
    for name in files:
        index.setdefault(name, os.path.join(dirpath, name))

MACHO = {"feedface", "feedfacf", "cefaedfe", "cffaedfe", "cafebabe"}
missing, changed = [], 0
for dirpath, _dirs, files in os.walk(root):
    for name in files:
        path = os.path.join(dirpath, name)
        if os.path.islink(path):
            continue
        try:
            with open(path, "rb") as handle:
                if handle.read(4).hex() not in MACHO:
                    continue
        except OSError:
            continue
        out = subprocess.run(["otool", "-L", path], capture_output=True, text=True).stdout
        for line in out.splitlines()[1:]:
            ref = line.strip().split(" ")[0]
            if not ref.startswith("@rpath/"):
                continue
            target = index.get(os.path.basename(ref))
            if not target:
                missing.append(f"{path}: {ref}")
                continue
            rel = os.path.relpath(target, dirpath)
            subprocess.run(["install_name_tool", "-change", ref,
                            "@loader_path/" + rel, path], check=True)
            changed += 1
if missing:
    sys.exit("unresolved @rpath references:\n  " + "\n  ".join(missing))
print(f"rewrote {changed} @rpath reference(s)")
PY
}

say "${GREEN}🌊 Rewriting @rpath references${RESET}"
# 目标树与依赖放进同一个根，重定位才能把它们算成同一棵树内部的相对路径
DEST_ROOT="$WORK/stage"
mkdir -p "$DEST_ROOT/Shore/$NAME"
cp -R "$TREE" "$DEST_ROOT/Shore/$NAME/$VERSION"
cp -R "$DEPS_STAGE/Shore/." "$DEST_ROOT/Shore/"
rewrite_rpath "$DEST_ROOT"

say "${GREEN}🌊 Relocating and signing${RESET}"
mw_relocate_stage "$DEST_ROOT"

FINAL="$DEST_ROOT/Shore/$NAME/$VERSION"

mkdir -p "$OUT"
ARCHIVE="$OUT/${NAME}@${VERSION}.macos-${ARCH}.tar.bz2"
tar cjf "$ARCHIVE" -C "$FINAL" . || die "cannot pack $ARCHIVE"

say ""
say "${GREEN}🌊 Artifact: $ARCHIVE${RESET}"
say "   sha256: $(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
say "   索引里要写：file: \"${NAME}@${VERSION}.macos-${ARCH}.tar.bz2\""
say "               deps: gmp@${GMP_VERSION} zlib@${ZLIB_VERSION} openssl@${OPENSSL_VERSION} ncurses@${NCURSES_VERSION}"
