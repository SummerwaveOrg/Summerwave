#!/bin/bash

# curl/build.sh —— 打一个 Summerwave 自带的 curl（单文件、静态 OpenSSL + nghttp2）
#
# 产物：curl@8.23.0.<os>-<arch>（裸可执行文件，装在 <prefix>/sbin/curl）
# 发布：上传到 SummerwaveOrg/Runtime 的 curl-8.23.0 release。
#
# 用法：bash build/ports/curl/build.sh [macos-arm64|macos-amd64|linux-amd64|linux-arm64]
#
# macOS 目标用 clang 交叉编译（-arch），Linux 目标用 zig cc 交叉编译到 musl，
# 所以一台 macOS 机器可以打出全部四个平台。产物是静态链接的，Linux 侧不依赖
# 发行版的 glibc/OpenSSL 版本。
#
# 为什么不用系统 curl：macOS 上 `cp /usr/bin/curl` 出来的副本一旦发起网络请求
# 会被系统 SIGKILL；而且版本随 OS 漂移。自带一份才能固定 HTTP/2、TLS 与协议行为。

set -eE
set -u
set -o pipefail

VERSION="8.23.0"
NGHTTP2="1.71.0"
OPENSSL="3.5.10"
CURL_SHA256="e3de77cfa6367083c776a26647fc9f633b538c06c3baa73d931a252ac8f72b49"
NGHTTP2_SHA256="0cdd35ecec77919b4b7b245f87fe8d2216e3d62da854eb0838c594ff058042fc"
OPENSSL_SHA256="809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"
TARGET="${1:-macos-arm64}"

case "$TARGET" in
    macos-arm64)
        OS=macos ARCH=arm64 MINOS=15.0 HOST=aarch64-apple-darwin
        OPENSSL_TARGET=darwin64-arm64-cc
        CC="clang -arch arm64"
        CFLAGS="-arch arm64 -mmacosx-version-min=$MINOS"
        ;;
    macos-amd64)
        OS=macos ARCH=amd64 MINOS=13.0 HOST=x86_64-apple-darwin
        OPENSSL_TARGET=darwin64-x86_64-cc
        CC="clang -arch x86_64"
        CFLAGS="-arch x86_64 -mmacosx-version-min=$MINOS"
        ;;
    linux-amd64)
        OS=linux ARCH=amd64 HOST=x86_64-linux-musl
        OPENSSL_TARGET=linux-x86_64
        CC="zig cc -target x86_64-linux-musl"
        CFLAGS=""
        AR="zig ar" RANLIB="zig ranlib"
        ;;
    linux-arm64)
        OS=linux ARCH=arm64 HOST=aarch64-linux-musl
        OPENSSL_TARGET=linux-aarch64
        CC="zig cc -target aarch64-linux-musl"
        CFLAGS=""
        AR="zig ar" RANLIB="zig ranlib"
        ;;
    *)
        echo "usage: $0 [macos-arm64|macos-amd64|linux-amd64|linux-arm64]" >&2
        exit 1
        ;;
esac

if [ "$OS" = linux ] && ! command -v zig >/dev/null 2>&1; then
    echo "zig is required to build Linux curl targets" >&2
    exit 1
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/../out}"
FETCH="$HERE/../scripts/fetch.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/curl-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"

verify_source() {
    local file="$1" expected="$2" actual
    actual="$(shasum -a 256 "$file" | awk '{print $1}')"
    if [ "$actual" != "$expected" ]; then
        echo "sha256 mismatch for $file" >&2
        echo "  expected $expected" >&2
        echo "  actual   $actual" >&2
        exit 1
    fi
}

build_openssl() {
    echo "🌊 OpenSSL $OPENSSL ($TARGET)"
    bash "$FETCH" \
        "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL}/openssl-${OPENSSL}.tar.gz" \
        "$WORK/openssl.tar.gz"
    verify_source "$WORK/openssl.tar.gz" "$OPENSSL_SHA256"
    tar -xzf "$WORK/openssl.tar.gz" -C "$WORK"
    (
        cd "$WORK/openssl-${OPENSSL}"
        CC="$CC" CFLAGS="$CFLAGS" AR="${AR:-ar}" RANLIB="${RANLIB:-ranlib}" \
            ./Configure "$OPENSSL_TARGET" no-shared no-tests no-asm \
                --prefix="$WORK/ossl" --libdir="$WORK/ossl/lib"
        make -j"$JOBS"
        make install_sw
    )
}

build_nghttp2() {
    echo "🌊 nghttp2 $NGHTTP2 ($TARGET)"
    bash "$FETCH" \
        "https://github.com/nghttp2/nghttp2/releases/download/v${NGHTTP2}/nghttp2-${NGHTTP2}.tar.gz" \
        "$WORK/ng.tar.gz"
    verify_source "$WORK/ng.tar.gz" "$NGHTTP2_SHA256"
    tar -xzf "$WORK/ng.tar.gz" -C "$WORK"
    (
        cd "$WORK/nghttp2-${NGHTTP2}"
        CC="$CC" CFLAGS="$CFLAGS" AR="${AR:-ar}" RANLIB="${RANLIB:-ranlib}" \
            ./configure --host="$HOST" --prefix="$WORK/ng" \
                --enable-static --disable-shared \
                --disable-app --disable-examples --disable-python-bindings \
                --without-libxml2 --without-jemalloc --without-c-ares
        make -j"$JOBS"
        make install
    )
}

build_curl() {
    echo "🌊 curl $VERSION ($TARGET)"
    bash "$FETCH" \
        "https://github.com/curl/curl/releases/download/curl-8_23_0/curl-${VERSION}.tar.gz" \
        "$WORK/curl.tar.gz"
    verify_source "$WORK/curl.tar.gz" "$CURL_SHA256"
    tar -xzf "$WORK/curl.tar.gz" -C "$WORK"

    local ca_bundle ldflags
    if [ "$OS" = macos ]; then
        ca_bundle=/etc/ssl/cert.pem
        ldflags="-arch $ARCH -mmacosx-version-min=$MINOS"
        ldflags="$ldflags -L$WORK/ossl/lib -L$WORK/ng/lib"
        ldflags="$ldflags -framework CoreFoundation -framework SystemConfiguration -s"
    else
        ca_bundle=/etc/ssl/certs/ca-certificates.crt
        ldflags="-L$WORK/ossl/lib -L$WORK/ng/lib -s"
    fi

    (
        cd "$WORK/curl-${VERSION}"
        CC="$CC" CFLAGS="$CFLAGS" LDFLAGS="$ldflags" \
            PKG_CONFIG_LIBDIR="$WORK/ossl/lib/pkgconfig:$WORK/ng/lib/pkgconfig" \
            ./configure --host="$HOST" --prefix="$WORK/curl" \
                --with-openssl="$WORK/ossl" --with-nghttp2="$WORK/ng" \
                --with-ca-bundle="$ca_bundle" \
                --disable-shared --enable-static \
                --without-zlib --without-libidn2 --without-brotli --without-zstd \
                --without-libpsl --without-librtmp \
                --disable-ldap --disable-ldaps --disable-ftp --disable-file \
                --disable-tftp --disable-telnet --disable-dict --disable-gopher \
                --disable-imap --disable-pop3 --disable-smtp --disable-mqtt \
                --disable-rtsp --disable-smb
        make -j"$JOBS" LDFLAGS="$ldflags"
    )
}

verify() {
    local bin="$1"
    if [ "$OS" = macos ]; then
        if otool -L "$bin" | grep -E '/opt/homebrew|/usr/local' >/dev/null; then
            echo "curl still links a non-system library:" >&2
            otool -L "$bin" >&2
            exit 1
        fi
        if ! otool -l "$bin" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}' | grep -qx "$MINOS"; then
            echo "minos is not $MINOS" >&2
            exit 1
        fi
    else
        if ! file "$bin" | grep -q 'statically linked'; then
            echo "Linux curl is not statically linked:" >&2
            file "$bin" >&2
            exit 1
        fi
        if command -v readelf >/dev/null 2>&1 && readelf -d "$bin" 2>&1 | grep -q 'dynamic section'; then
            echo "Linux curl has a dynamic section:" >&2
            readelf -d "$bin" >&2
            exit 1
        fi
    fi
}

build_openssl
build_nghttp2
build_curl

BIN="$WORK/curl-${VERSION}/src/curl"
[ -x "$BIN" ] || { echo "build produced no curl binary" >&2; exit 1; }

# Linux 的 -s 已在链接时去掉符号；macOS 的 ld 不认 -s，单独 strip。
if [ "$OS" = macos ]; then
    strip -x "$BIN"
fi
verify "$BIN"

mkdir -p "$OUT"
cp "$BIN" "$OUT/curl@${VERSION}.${TARGET}"
chmod 755 "$OUT/curl@${VERSION}.${TARGET}"
echo "🌊 Artifact: $OUT/curl@${VERSION}.${TARGET}"
echo "   sha256: $(shasum -a 256 "$OUT/curl@${VERSION}.${TARGET}" | awk '{print $1}')"
