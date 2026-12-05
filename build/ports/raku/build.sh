#!/bin/bash

# raku/build.sh —— 从 Rakudo Star 源码编 Raku（MoarVM + NQP + Rakudo）
#
# 上游：https://github.com/rakudo/star
# 源码：https://github.com/rakudo/star/releases/download/2026.11/rakudo-star-2026.11.tar.gz
# 产物：raku@2026.11.<os>-<arch>.tar.bz2，归档根 = 版本目录的内容
#       （bin/ lib/ share/perl6/ 等）；包名与 bin_name 都是 `raku`
#
# 只编 core（MoarVM / NQP / Rakudo），不装 Rakudo Star 捆绑的社区模块：
# 用户要的是 `raku` 语言本身；模块走 zef，不该在包里冻结一堆版本。
#
# `rstar install` 自带 --relocatable，MoarVM/NQP/Rakudo 不把构建前缀烘死。
# 仍然按项目的铁律走：编 → 重定位 → 签名 → 打包。
#
# 用法：bash raku/build.sh [arch]        arch 默认 arm64
# 依赖：Xcode 命令行工具（clang、make、codesign、tar、curl）、perl

set -eE
set -u
set -o pipefail

NAME="raku"
VERSION="2026.11"
SRC_SHA256="97d226d46c2d52bb32e7de125e0c817d08f4d61fedff1624dc8d805493074913"
SRC_URL="https://github.com/rakudo/star/releases/download/${VERSION}/rakudo-star-${VERSION}.tar.gz"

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

for tool in curl make clang codesign tar python3 perl; do
    command -v "$tool" >/dev/null 2>&1 \
        || die "$tool not found (install the Xcode command line tools and perl)"
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/raku-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

say "${GREEN}🌊 Downloading Rakudo Star ${VERSION}${RESET}"
if [[ -n "${SRC_TARBALL:-}" ]]; then
    say "   reusing $SRC_TARBALL"
    cp "$SRC_TARBALL" "$WORK/rakudo-star.tar.gz"
else
    bash "$FETCH" "$SRC_URL" "$WORK/rakudo-star.tar.gz"
fi
echo "${SRC_SHA256}  $WORK/rakudo-star.tar.gz" | shasum -a 256 -c - >/dev/null \
    || die "source tarball does not match the pinned sha256"
tar -xzf "$WORK/rakudo-star.tar.gz" -C "$WORK"
SRC="$WORK/rakudo-star-${VERSION}"
[ -d "$SRC" ] || die "unpacked directory not found: $SRC"

# MoarVM 捆绑的 dyncall 只把 -fPIC 传给自己，交叉编译时汇编仍按构建机
# 架构编，链接就会报一堆 _dcbArg* / _dlLoadLibrary 找不到。把宿主 CFLAGS
# 同时传给 CFLAGS 和 ASFLAGS；原生构建只是多一遍同样的 -arch，无害。
python3 - "$SRC" <<'PATCH_DYNCALL'
import pathlib, sys
setup = next(pathlib.Path(sys.argv[1]).glob("src/moarvm-*/MoarVM-*/build/setup.pm"))
text = setup.read_text()
old = "CC=\\'$(CC)\\' CFLAGS=\\'-fPIC\\' $(MAKE) -f Makefile"
new = ("$(MAKE) -f Makefile CC=\\'$(CC)\\' "
       "CFLAGS=\\'$(CFLAGS) -fPIC\\' ASFLAGS=\\'$(CFLAGS)\\'")
if old in text:
    setup.write_text(text.replace(old, new, 1))
elif new not in text:
    raise SystemExit("dyncall CFLAGS rule not found in " + str(setup))
PATCH_DYNCALL

mw_build_env "$ARCH"

PREFIX="$(mw_prefix "$NAME" "$VERSION")"
STAGE_ROOT="$WORK/root"
TREE="$STAGE_ROOT$PREFIX"

mkdir -p "$TREE"
say "${GREEN}🌊 Building Raku ${VERSION} for ${ARCH}${RESET}"
say "   prefix: $PREFIX"

(
    cd "$SRC"
    CC="$CC" CXX="$CXX" CFLAGS="$CFLAGS" CXXFLAGS="$CXXFLAGS" LDFLAGS="$LDFLAGS" \
        bash bin/rstar install -p "$TREE" core
)

[ -x "$TREE/bin/raku" ] || die "install did not produce $TREE/bin/raku"

# rstar 的 --relocatable 只处理运行时；pkg-config 文件里仍然写着构建暂存前缀
# 和 Xcode SDK 路径。把暂存前缀换成安装后的真实前缀，并去掉 -isysroot，
# 否则 mw_verify_artifact 会把 moar.pc 判成「引用了用户机上不存在的路径」。
say "${GREEN}🌊 Rewriting text prefixes${RESET}"
python3 - "$TREE" "$STAGE_ROOT" "$PREFIX" <<'TEXT_REWRITE'
import pathlib, re, sys

tree, stage, prefix = (pathlib.Path(sys.argv[1]).resolve(),
                       sys.argv[2], sys.argv[3])
needles = (stage + prefix, stage)
for path in tree.rglob("*"):
    if not path.is_file() or path.is_symlink():
        continue
    data = path.read_bytes()
    if b"\0" in data:
        continue
    if not any(n.encode() in data for n in needles):
        continue
    # rstar 的日志会把 /var 写成 /private/var；统一按“任意暂存根 + 安装前缀”
    # 匹配，别只比较字符串。
    import re
    pattern = re.compile(
        rb"/(?:private/)?var/folders/[^\s\"']*?/root" + re.escape(prefix.encode()))
    data = pattern.sub(prefix.encode(), data)
    data = data.replace((stage + prefix).encode(), prefix.encode())
    data = data.replace(stage.encode(), b"")
    if path.suffix == ".pc":
        text = data.decode("utf-8", "surrogateescape")
        text = re.sub(r"\s-isysroot\s+\S+", "", text)
        data = text.encode("utf-8", "surrogateescape")
    path.write_bytes(data)
TEXT_REWRITE

say "${GREEN}🌊 Relocating and signing${RESET}"
mw_relocate_stage "$STAGE_ROOT"

mkdir -p "$OUT"
TAG="$(mw_bottle_tag "$ARCH")"
ARCHIVE="$OUT/${NAME}@${VERSION}.${TAG}.tar.bz2"
tar cjf "$ARCHIVE" -C "$TREE" . || die "cannot pack $ARCHIVE"

say ""
say "${GREEN}🌊 Artifact: $ARCHIVE${RESET}"
say "   sha256: $(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
say "   索引里要写：file: \"${NAME}@${VERSION}.${TAG}.tar.bz2\""
mw_verify_artifact "$ARCHIVE" "$ARCH" || die "artifact failed the upload gates"
