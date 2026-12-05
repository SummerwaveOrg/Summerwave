#!/bin/bash

# curl/build.sh —— 打一个 Summerwave 自带的 curl（单文件、静态 OpenSSL + nghttp2）
#
# 产物：curl@8.23.0.<os>-<arch>（裸可执行文件，装在 <base>/sbin/curl）
# 当前只做 macOS arm64；其他平台没有静态 OpenSSL 工具链时不要假装能做。
#
# 为什么不用系统 curl：macOS 上 `cp /usr/bin/curl` 出来的副本一旦发起网络请求
# 会被系统 SIGKILL；而且版本随 OS 漂移。自带一份才能固定 HTTP/2、TLS 与协议行为。
#
# 用法：OPENSSL_PREFIX=/opt/homebrew/opt/openssl@3 bash build/ports/curl/build.sh [arm64]

set -eE
set -u
set -o pipefail

VERSION="8.23.0"
NGHTTP2="1.71.0"
ARCH="${1:-arm64}"
TAG="macos-${ARCH}"
MINOS="15.0"
[ "$ARCH" = "arm64" ] || { echo "curl port currently supports macOS arm64 only" >&2; exit 1; }

OPENSSL_PREFIX="${OPENSSL_PREFIX:-/opt/homebrew/opt/openssl@3}"
[ -f "$OPENSSL_PREFIX/lib/libssl.a" ] || {
    echo "static OpenSSL not found under $OPENSSL_PREFIX (set OPENSSL_PREFIX)" >&2
    exit 1
}

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/../out}"
FETCH="$HERE/../scripts/fetch.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/curl-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

export MACOSX_DEPLOYMENT_TARGET="$MINOS"
export CFLAGS="-mmacosx-version-min=$MINOS"
export LDFLAGS="-mmacosx-version-min=$MINOS"

# 只放静态库的 OpenSSL 前缀，逼 curl 链接 .a 而不是 Homebrew 的 .dylib。
mkdir -p "$WORK/ossl/lib" "$WORK/ossl/include"
cp "$OPENSSL_PREFIX/lib/libssl.a" "$OPENSSL_PREFIX/lib/libcrypto.a" "$WORK/ossl/lib/"
ln -s "$OPENSSL_PREFIX/include/openssl" "$WORK/ossl/include/openssl"

echo "🌊 nghttp2 $NGHTTP2"
bash "$FETCH" "https://github.com/nghttp2/nghttp2/releases/download/v${NGHTTP2}/nghttp2-${NGHTTP2}.tar.gz" "$WORK/ng.tar.gz"
tar -xzf "$WORK/ng.tar.gz" -C "$WORK"
(
    cd "$WORK/nghttp2-${NGHTTP2}"
    ./configure --prefix="$WORK/ng" --enable-static --disable-shared \
        --disable-app --disable-examples --disable-python-bindings \
        --without-libxml2 --without-jemalloc --without-c-ares
    make -j"$(sysctl -n hw.ncpu)"
    make install
)

echo "🌊 curl $VERSION"
bash "$FETCH" "https://github.com/curl/curl/releases/download/curl-8_23_0/curl-${VERSION}.tar.gz" "$WORK/curl.tar.gz"
tar -xzf "$WORK/curl.tar.gz" -C "$WORK"
(
    cd "$WORK/curl-${VERSION}"
    ./configure --prefix="$WORK/out" \
        --with-openssl="$WORK/ossl" --with-ca-bundle=/etc/ssl/cert.pem \
        --with-nghttp2="$WORK/ng" --disable-shared --enable-static \
        --without-libidn2 --without-brotli --without-zstd --without-libpsl \
        --without-librtmp --disable-ldap --disable-ldaps --disable-ftp \
        --disable-file --disable-tftp --disable-telnet --disable-dict \
        --disable-gopher --disable-imap --disable-pop3 --disable-smtp \
        --disable-mqtt --disable-rtsp --disable-smb
    make -j"$(sysctl -n hw.ncpu)"
)

BIN="$WORK/curl-${VERSION}/src/curl"
[ -x "$BIN" ] || { echo "build produced no curl binary" >&2; exit 1; }
# 只允许系统库/框架：出现 /opt/homebrew 或 /usr/local 就说明静态链接没生效。
if otool -L "$BIN" | grep -E '/opt/homebrew|/usr/local' >/dev/null; then
    echo "curl still links a non-system library:" >&2
    otool -L "$BIN" >&2
    exit 1
fi
if ! otool -l "$BIN" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}' | grep -qx "$MINOS"; then
    echo "minos is not $MINOS" >&2
    exit 1
fi

mkdir -p "$OUT"
cp "$BIN" "$OUT/curl@${VERSION}.${TAG}"
chmod 755 "$OUT/curl@${VERSION}.${TAG}"
echo "🌊 Artifact: $OUT/curl@${VERSION}.${TAG}"
echo "   sha256: $(shasum -a 256 "$OUT/curl@${VERSION}.${TAG}" | awk '{print $1}')"
