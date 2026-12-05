#!/bin/bash
# autoconf/build.sh —— 从源码编 GNU Autoconf（autoconf/automake 工具链的入口）
set -eE
set -u
set -o pipefail
NAME="autoconf"
VERSION="2.72"
SRC_SHA256="afb181a76e1ee72832f6581c0eddf8df032b83e2e0239ef79ebedc4467d92d6e"
SRC_URL="https://ftp.gnu.org/gnu/autoconf/autoconf-${VERSION}.tar.gz"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/../out}"
ARCH="${1:-arm64}"
RED_BOLD='\033[1;31m'; GREEN='\033[32m'; RESET='\033[0m'
say() { printf '%b\n' "$*"; }
die() { printf '%b\n' "${RED_BOLD}🌊 Error: $*${RESET}" >&2; exit 1; }
FETCH="$HERE/../scripts/fetch.sh"; BUILD_ENV="$HERE/../scripts/build-env.sh"
source "$BUILD_ENV"
for tool in curl make clang codesign tar python3 perl; do command -v "$tool" >/dev/null || die "$tool not found"; done
WORK="$(mktemp -d "${TMPDIR:-/tmp}/autoconf-build.XXXXXX")"; trap 'rm -rf "$WORK"' EXIT
say "${GREEN}🌊 Downloading autoconf ${VERSION}${RESET}"
if [[ -n "${SRC_TARBALL:-}" ]]; then cp "$SRC_TARBALL" "$WORK/autoconf.tar.gz"; else bash "$FETCH" "$SRC_URL" "$WORK/autoconf.tar.gz"; fi
echo "${SRC_SHA256}  $WORK/autoconf.tar.gz" | shasum -a 256 -c - >/dev/null || die "source tarball sha256 mismatch"
tar -xzf "$WORK/autoconf.tar.gz" -C "$WORK"
SRC="$WORK/autoconf-${VERSION}"; [ -d "$SRC" ] || die "unpacked directory not found"
mw_build_env "$ARCH"
PREFIX="$(mw_prefix "$NAME" "$VERSION")"; STAGE_ROOT="$WORK/root"; TREE="$STAGE_ROOT$PREFIX"
mkdir -p "$TREE"
case "$ARCH" in
    arm64) HOST="aarch64-apple-darwin" ;;
    amd64) HOST="x86_64-apple-darwin" ;;
    *) die "unknown arch: $ARCH" ;;
esac
( cd "$SRC"; CC="$CC" CFLAGS="$CFLAGS" LDFLAGS="$LDFLAGS" \
    ./configure --host="$HOST" --prefix="$PREFIX"; \
  make -j"$(sysctl -n hw.ncpu)"; make install DESTDIR="$STAGE_ROOT" )
[ -x "$TREE/bin/autoconf" ] || die "install did not produce $TREE/bin/autoconf"
mw_relocate_stage "$STAGE_ROOT"
mkdir -p "$OUT"; TAG="$(mw_bottle_tag "$ARCH")"; ARCHIVE="$OUT/${NAME}@${VERSION}.${TAG}.tar.bz2"
tar cjf "$ARCHIVE" -C "$TREE" . || die "cannot pack $ARCHIVE"
say "${GREEN}🌊 Artifact: $ARCHIVE${RESET}"; say "   sha256: $(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
MW_ALLOW_NO_MACHO=1 mw_verify_artifact "$ARCHIVE" "$ARCH" || die "artifact failed the upload gates"
