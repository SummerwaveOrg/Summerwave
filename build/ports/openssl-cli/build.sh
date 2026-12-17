#!/bin/bash

# openssl-cli/build.sh —— 打一个**单文件、静态**的 openssl 命令行，放进 <prefix>/libexec/。
#
# 产物：openssl@<版本>.<os>-<arch>（裸可执行文件，装在 <prefix>/libexec/openssl）
# 发布：SummerwaveOrg/Runtime 的 openssl-<版本> release。
#
# 为什么需要它：验签（`wave selfupdate`）与逐文件 sha256（install.sh）原先都调用
# PATH 上的 `openssl`。那意味着「谁在验我们的签名」由用户的 PATH 顺序决定 ——
# 同一台 Mac 上 `which -a openssl` 能列出四份（我们自己的包、Homebrew、MacPorts、
# 系统 LibreSSL），而轻量 Linux 容器里可能一份都没有。内置一份静态的就谁都不欠。
#
# 与 build/ports/openssl/build.sh 的区别：那个打的是 SeaLane 的**整树**包
# （bin/ lib/ include/ ssl/，动态库给 git/curl/python 链），本脚本只要一个可执行
# 文件，静态链接、strip 过，装进 libexec 后不依赖任何自建库。
#
# 用法：bash build/ports/openssl-cli/build.sh [macos-arm64|macos-amd64|linux-amd64|linux-arm64|all]
#
# 一台 macOS 就能打出四个平台：macOS 目标用 clang -arch，Linux 目标用 zig cc
# 交叉到 musl（与 build/ports/curl/build.sh 同一套手法，见那边的注释）。

set -eE
set -u
set -o pipefail

VERSION="3.5.10"
SRC_SHA256="809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"
SRC_URL="https://github.com/openssl/openssl/releases/download/openssl-${VERSION}/openssl-${VERSION}.tar.gz"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/../out}"
FETCH="$HERE/../scripts/fetch.sh"
JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'
say() { printf '%b\n' "$*"; }
die() { printf '%b\n' "${RED_BOLD}🌊 Error: $*${RESET}" >&2; exit 1; }

[ -f "$FETCH" ] || die "fetch.sh not found: $FETCH"

# 关掉的特性：全是「编译体积」与「用不到的攻击面」，没有一个是 dgst 需要的。
# 验签只用到 SHA-256 与 RSA 公钥运算，所以证书/DTS/时间戳那一整套都不必带。
OPENSSL_OPTIONS="no-shared no-dso no-tests no-docs no-asm no-zlib no-engine no-legacy
no-ssl3 no-comp no-idea no-md2 no-rc5 no-whirlpool no-ripemd no-dtls no-srtp no-srp
no-ct no-ts no-cms no-ocsp no-cmp"

target_settings() {
    case "$1" in
        macos-arm64)
            OS=macos ARCH=arm64 MINOS=15.0 OPENSSL_TARGET=darwin64-arm64-cc
            CC="clang -arch arm64" CFLAGS="-arch arm64 -mmacosx-version-min=$MINOS -Os"
            LDFLAGS="-arch arm64 -mmacosx-version-min=$MINOS" ;;
        macos-amd64)
            OS=macos ARCH=amd64 MINOS=13.0 OPENSSL_TARGET=darwin64-x86_64-cc
            CC="clang -arch x86_64" CFLAGS="-arch x86_64 -mmacosx-version-min=$MINOS -Os"
            LDFLAGS="-arch x86_64 -mmacosx-version-min=$MINOS" ;;
        linux-amd64)
            OS=linux ARCH=amd64 OPENSSL_TARGET=linux-x86_64
            CC="zig cc -target x86_64-linux-musl" CFLAGS="-g0 -Os"
            # macOS 的 strip 不认 ELF：让链接器直接 -s 掉符号表。
            # 不这么做的话产物带着调试信息，40 MB 起步（实测 40/45 MB）。
            LDFLAGS="-s"
            AR="zig ar" RANLIB="zig ranlib" ;;
        linux-arm64)
            OS=linux ARCH=arm64 OPENSSL_TARGET=linux-aarch64
            CC="zig cc -target aarch64-linux-musl" CFLAGS="-g0 -Os"
            LDFLAGS="-s"
            AR="zig ar" RANLIB="zig ranlib" ;;
        *) die "unknown target: $1 (want macos-arm64|macos-amd64|linux-amd64|linux-arm64|all)" ;;
    esac
}

# 这台机器能不能执行刚产出的二进制？交叉编译的 Linux ELF 在 macOS 上跑不了，
# 那种情况只能做静态检查（链接形态、架构、静态标记），功能验证留给 CI 的
# Linux runner（scripts/openssl_cli_test.sh 会真的跑一遍）。
can_execute() {
    local bin="$1"
    local kind
    kind="$(file -b "$bin")"
    case "$kind" in
        *ELF*) [ "$(uname -s)" = Linux ] ;;
        *Mach-O*) [ "$(uname -s)" = Darwin ] || return 1
                  # 跨架构时依赖 Rosetta；没有就跳过功能验证
                  local bin_arch host_arch
                  bin_arch="$(lipo -archs "$bin" 2>/dev/null | awk '{print $1}')"
                  host_arch="$(uname -m)"
                  if [ "$bin_arch" = "$host_arch" ]; then return 0
                  elif [ "$host_arch" = arm64 ] && [ "$bin_arch" = x86_64 ]; then
                      arch -x86_64 true 2>/dev/null
                  else return 1; fi ;;
        *) return 1 ;;
    esac
}

verify_static() {
    local bin="$1"
    [ -x "$bin" ] || die "build produced no openssl binary: $bin"
    if [ "$OS" = macos ]; then
        # 只允许系统库。任何自建库都说明静态没生效。
        if otool -L "$bin" | grep -E '/opt/homebrew|/usr/local|/opt/macwave' >/dev/null; then
            otool -L "$bin" >&2
            die "openssl still links a non-system library"
        fi
        # arm64 的 dyld 要求有签名；strip 之后必须重新 ad-hoc 签一次
        codesign --force --sign - --timestamp=none "$bin" >/dev/null 2>&1 || true
        codesign --verify --strict "$bin" || die "ad-hoc signature did not stick"
        # lipo 说的是 x86_64，我们用 amd64 —— 同一件事的两个名字，别在这里比错。
        local want_arch=arm64
        [ "$ARCH" = amd64 ] && want_arch=x86_64
        lipo -archs "$bin" | grep -qx "$want_arch" \
            || die "wrong arch: $(lipo -archs "$bin") (want $want_arch)"
    else
        local kind
        kind="$(file -b "$bin")"
        case "$kind" in
            *"statically linked"*) ;;
            *) echo "$kind" >&2; die "Linux openssl is not statically linked" ;;
        esac
        case "$kind" in
            *x86-64*|*x86_64*) [ "$ARCH" = amd64 ] || die "expected amd64, got: $kind" ;;
            *aarch64*|*ARM*)   [ "$ARCH" = arm64 ] || die "expected arm64, got: $kind" ;;
            *) die "unrecognised ELF machine: $kind" ;;
        esac
    fi
}

verify_functional() {
    local bin="$1"
    # 真的能用：签一个样本、验过、再确认改一个字节会失败；顺带对齐 sha256
    local probe="$WORK/probe"
    mkdir -p "$probe"
    printf 'summerwave\n' > "$probe/msg"
    "$bin" genrsa -out "$probe/key.pem" 2048 >/dev/null 2>&1 || die "genrsa failed"
    "$bin" rsa -in "$probe/key.pem" -pubout -out "$probe/pub.pem" >/dev/null 2>&1 \
        || die "rsa -pubout failed"
    "$bin" dgst -sha256 -sign "$probe/key.pem" -out "$probe/msg.sig" "$probe/msg" \
        >/dev/null 2>&1 || die "dgst -sign failed"
    "$bin" dgst -sha256 -verify "$probe/pub.pem" -signature "$probe/msg.sig" "$probe/msg" \
        >/dev/null 2>&1 || die "dgst -verify failed on a good signature"
    printf 'summerwavf\n' > "$probe/msg"
    if "$bin" dgst -sha256 -verify "$probe/pub.pem" -signature "$probe/msg.sig" "$probe/msg" \
        >/dev/null 2>&1; then
        die "dgst -verify accepted a tampered message"
    fi
    local want got
    want="$(printf 'summerwave\n' | shasum -a 256 | awk '{print $1}')"
    got="$(printf 'summerwave\n' | "$bin" dgst -sha256 -r | awk '{print $1}')"
    [ "$want" = "$got" ] || die "dgst -sha256 disagrees with shasum ($got != $want)"
}

build_one() {
    local target="$1"
    target_settings "$target"
    if [ "$OS" = linux ] && ! command -v zig >/dev/null 2>&1; then
        die "zig is required to build Linux targets"
    fi

    WORK="$(mktemp -d "${TMPDIR:-/tmp}/openssl-cli.XXXXXX")"
    say "${GREEN}🌊 openssl $VERSION ($target)${RESET}"
    bash "$FETCH" "$SRC_URL" "$WORK/src.tar.gz"
    local actual
    actual="$(shasum -a 256 "$WORK/src.tar.gz" | awk '{print $1}')"
    [ "$actual" = "$SRC_SHA256" ] || die "source tarball sha256 mismatch: $actual"
    tar -xzf "$WORK/src.tar.gz" -C "$WORK"
    local src="$WORK/openssl-$VERSION"
    [ -d "$src" ] || die "unpacked directory not found: $src"

    (
        cd "$src"
        # shellcheck disable=SC2086
        CC="$CC" CFLAGS="$CFLAGS" LDFLAGS="$LDFLAGS" \
            AR="${AR:-ar}" RANLIB="${RANLIB:-ranlib}" \
            ./Configure "$OPENSSL_TARGET" $OPENSSL_OPTIONS \
                --prefix="$WORK/prefix" --openssldir="$WORK/prefix/ssl" \
                --libdir=lib >/dev/null 2>&1
        make -j"$JOBS" build_sw >/dev/null
    )

    local bin="$src/apps/openssl"
    [ -x "$bin" ] || die "apps/openssl was not produced"
    # macOS 的 ELF 感知是零；Linux 那边已经用链接器 -s 去过符号，这里只处理 Mach-O。
    if [ "$OS" = macos ]; then strip -x "$bin"; fi
    verify_static "$bin"
    if can_execute "$bin"; then
        verify_functional "$bin"
        say "   verified: static link, signature round-trip, sha256 agreement"
    else
        say "   verified: static link and arch only (a $OS/$ARCH binary cannot run on this host)"
        say "   functional check runs in CI: scripts/openssl_cli_test.sh"
    fi

    mkdir -p "$OUT"
    local artifact="$OUT/openssl@${VERSION}.${target}"
    cp "$bin" "$artifact"
    chmod 755 "$artifact"
    say "🌊 $artifact ($(du -h "$artifact" | cut -f1))"
    say "   sha256: $(shasum -a 256 "$artifact" | awk '{print $1}')"
    rm -rf "$WORK"
}

if [ "${1:-}" = "all" ]; then
    for t in macos-arm64 macos-amd64 linux-amd64 linux-arm64; do build_one "$t"; done
else
    build_one "${1:-macos-arm64}"
fi
