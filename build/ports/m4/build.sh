#!/bin/bash
# m4/build.sh —— 从源码编 GNU m4（autoconf 的构建依赖）
set -eE
set -u
set -o pipefail
NAME="m4"
VERSION="1.4.21"
SRC_SHA256="38ae59f7a30bf9c108193cc5c25fbb06014f21e230c7ede2eff614f7b7c37ed8"
SRC_URL="https://ftp.gnu.org/gnu/m4/m4-${VERSION}.tar.gz"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/../out}"
ARCH="${1:-arm64}"
RED_BOLD='\033[1;31m'; GREEN='\033[32m'; RESET='\033[0m'
say() { printf '%b\n' "$*"; }
die() { printf '%b\n' "${RED_BOLD}🌊 Error: $*${RESET}" >&2; exit 1; }
FETCH="$HERE/../scripts/fetch.sh"; BUILD_ENV="$HERE/../scripts/build-env.sh"
source "$BUILD_ENV"
for tool in curl make clang codesign tar python3; do command -v "$tool" >/dev/null || die "$tool not found"; done
WORK="$(mktemp -d "${TMPDIR:-/tmp}/m4-build.XXXXXX")"; trap 'rm -rf "$WORK"' EXIT
say "${GREEN}🌊 Downloading m4 ${VERSION}${RESET}"
if [[ -n "${SRC_TARBALL:-}" ]]; then cp "$SRC_TARBALL" "$WORK/m4.tar.gz"; else bash "$FETCH" "$SRC_URL" "$WORK/m4.tar.gz"; fi
echo "${SRC_SHA256}  $WORK/m4.tar.gz" | shasum -a 256 -c - >/dev/null || die "source tarball sha256 mismatch"
tar -xzf "$WORK/m4.tar.gz" -C "$WORK"
SRC="$WORK/m4-${VERSION}"; [ -d "$SRC" ] || die "unpacked directory not found"
mw_build_env "$ARCH"
PREFIX="$(mw_prefix "$NAME" "$VERSION")"; STAGE_ROOT="$WORK/root"; TREE="$STAGE_ROOT$PREFIX"
mkdir -p "$TREE"
case "$ARCH" in
    arm64) HOST="aarch64-apple-darwin" ;;
    amd64) HOST="x86_64-apple-darwin" ;;
    *) die "unknown arch: $ARCH" ;;
esac
( cd "$SRC"; CC="$CC" CFLAGS="$CFLAGS" LDFLAGS="$LDFLAGS" \
    ./configure --host="$HOST" --prefix="$PREFIX" --disable-nls; \
  make -j"$(sysctl -n hw.ncpu)"; make install DESTDIR="$STAGE_ROOT" )
[ -x "$TREE/bin/m4" ] || die "install did not produce $TREE/bin/m4"
mw_relocate_stage "$STAGE_ROOT"
mkdir -p "$OUT"; TAG="$(mw_bottle_tag "$ARCH")"; ARCHIVE="$OUT/${NAME}@${VERSION}.${TAG}.tar.bz2"
tar cjf "$ARCHIVE" -C "$TREE" . || die "cannot pack $ARCHIVE"
say "${GREEN}🌊 Artifact: $ARCHIVE${RESET}"; say "   sha256: $(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
mw_verify_artifact "$ARCHIVE" "$ARCH" || die "artifact failed the upload gates"
