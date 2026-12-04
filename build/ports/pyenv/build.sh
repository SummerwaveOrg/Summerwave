#!/bin/bash

# pyenv/build.sh —— 把 pyenv 打包成整树产物（纯脚本，不编译）
#
# 上游：https://github.com/pyenv/pyenv
# 源码：https://github.com/pyenv/pyenv/archive/refs/tags/v2.8.15.tar.gz
# 产物：pyenv@2.8.15.<os>-<arch>.tar.bz2，归档根 = 版本目录的内容
#
# 为什么需要这个端口：pyenv 只发源码，不发 macOS/Linux 二进制。它本身是
# 一组 Bash 脚本，不需要编译，但直接解压出的根目录是 `pyenv-<版本>/`，
# 与 Summerwave 的整树布局（归档根 = 版本目录内容）不一致。
#
# 这个端口做的只有三件事：
#   1. 去掉上游的开发文件（.github / test / src 等）；
#   2. 把 `bin/pyenv` 换成 Summerwave 的启动器：把已装的 Python 树同步成
#      当前 pyenv root 下的版本目录，然后 exec 上游的 libexec/pyenv；
#   3. 按整树布局重新打包。
#
# 启动器为什么存在：pyenv 只认 `$PYENV_ROOT/versions/<名>`，而 Summerwave
# 的 Python 在 `Shore/<名>/<版本>/`。启动器用 pyenv 自己的目录约定把两者
# 连起来，不改 pyenv 本体，也不改 Summerwave 的安装布局。
# 扫描规则是通用的：任何 `Shore/<包>/<版本>/bin/python3` 都会被登记，
# 不针对 python3 写分支。
#
# 用法：
#   bash build/ports/pyenv/build.sh [arm64|amd64] [macos|linux]
# 产物默认写到 build/ports/out/；同一份字节可复制成四个平台名（脚本无架构差异）。

set -eE
set -u
set -o pipefail

VERSION="2.8.15"
SRC_URL="https://github.com/pyenv/pyenv/archive/refs/tags/v${VERSION}.tar.gz"
# 2026-12-04 实测的 GitHub 自动生成源码包；换了 tag 或 GitHub 重打，这里会先炸，
# 不会静默把另一份字节打进去。
SRC_SHA256="2bd8d2c6a25780bd7217f212a4a9f51f1e1075b33eec2c9cb3a2513b493da02a"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/../out}"
ARCH="${1:-arm64}"
OS_NAME="${2:-macos}"

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'
say() { printf '%b\n' "$*"; }
die() { printf '%b\n' "${RED_BOLD}🌊 Error: $*${RESET}" >&2; exit 1; }

FETCH="$HERE/../scripts/fetch.sh"
[ -f "$FETCH" ] || die "fetch.sh not found: $FETCH"

CLIENT_REPO="${MACWAVE_CLIENT_REPO:-$HERE/../../../SummerwaveOrg/Summerwave}"
[ -d "$CLIENT_REPO/config" ] || CLIENT_REPO="$(cd "$HERE/../../.." && pwd)"
TAG="$(python3 - "$CLIENT_REPO" "$ARCH" "$OS_NAME" <<'PY'
import sys
repo, arch, os_name = sys.argv[1:4]
sys.path.insert(0, repo + "/config")
import platforminfo
print(platforminfo.bottle_tag(arch, os_name=os_name))
PY
)" || die "cannot compute the platform tag"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/pyenv-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

say "${GREEN}🌊 Downloading pyenv ${VERSION}${RESET}"
bash "$FETCH" "$SRC_URL" "$WORK/pyenv.tar.gz"
echo "${SRC_SHA256}  $WORK/pyenv.tar.gz" | shasum -a 256 -c - >/dev/null \
    || die "source tarball does not match the pinned sha256"
mkdir -p "$WORK/src"
tar -xzf "$WORK/pyenv.tar.gz" -C "$WORK/src"
SRC="$(find "$WORK/src" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
[ -d "$SRC/libexec" ] || die "unpacked tree has no libexec/: $SRC"

TREE="$WORK/root/opt/macwave/Shore/pyenv/$VERSION"
mkdir -p "$TREE"
# 保留运行时需要的：bin/ libexec/ plugins/ pyenv.d/ completions/ man/ 与许可证。
# 去掉只对上游开发有用的：.github/ test/ src/ Makefile、演示图片。
(
    cd "$SRC"
    tar cf - \
        --exclude='.git' --exclude='.github' --exclude='.gitignore' \
        --exclude='.dockerignore' --exclude='.editorconfig' --exclude='.agignore' \
        --exclude='.vimrc' --exclude='test' --exclude='src' --exclude='Makefile' \
        --exclude='*.png' --exclude='*.gif' \
        . | (cd "$TREE" && tar xf -)
)
[ -x "$TREE/libexec/pyenv" ] || die "libexec/pyenv is missing or not executable"

# `bin/pyenv` 上游是指向 ../libexec/pyenv 的软链接；换成一个启动器，先做
# 「把 Shore 里已装的 Python 登记为 pyenv 版本」，再把参数原样交给上游。
rm -f "$TREE/bin/pyenv"
cat > "$TREE/bin/pyenv" <<'LAUNCHER'
#!/bin/sh
# Summerwave pyenv launcher.
#
# pyenv only discovers versions under $PYENV_ROOT/versions. Summerwave keeps
# its packages under <install root>/Shore/<name>/<version>/, so this launcher
# links every installed Python tree into the pyenv root before dispatching.
# It does not modify pyenv itself: the link layout is exactly what pyenv
# already expects for a manually installed interpreter.
#
# The rule is generic: any Shore/<package>/<version>/bin/python3 is exposed as
# summerwave-<package>-<version>. There is no python3-only branch.

set -u

self=$0
while [ -L "$self" ]; do
    link=$(readlink "$self")
    case $link in
        /*) self=$link ;;
        *)  self=$(dirname "$self")/$link ;;
    esac
done
base=$(cd "$(dirname "$self")/.." && pwd -P) || exit 1
root=$(cd "$base/../../.." && pwd -P) || exit 1

if [ -z "${PYENV_ROOT:-}" ]; then
    shared="$root/var/pyenv"
    if mkdir -p "$shared/versions" 2>/dev/null && [ -w "$shared" ]; then
        PYENV_ROOT=$shared
    else
        # A non-admin user cannot write under the install root. Fall back to
        # pyenv's own default so selection still works per user.
        PYENV_ROOT="${HOME:-/tmp}/.pyenv"
        mkdir -p "$PYENV_ROOT/versions" 2>/dev/null || true
    fi
fi
export PYENV_ROOT

changed=0
for exe in "$root"/Shore/*/*/bin/python3; do
    [ -x "$exe" ] || continue
    version_dir=$(cd "$(dirname "$exe")/.." && pwd -P) || continue
    package=$(basename "$(dirname "$version_dir")")
    version=$(basename "$version_dir")
    name="summerwave-$package-$version"
    link="$PYENV_ROOT/versions/$name"
    if [ -L "$link" ] && [ "$(readlink "$link")" = "$version_dir" ]; then
        continue
    fi
    rm -f "$link" 2>/dev/null || continue
    if ln -s "$version_dir" "$link" 2>/dev/null; then
        changed=1
    fi
done

# Drop links whose Summerwave tree is gone (package uninstalled or upgraded).
for link in "$PYENV_ROOT"/versions/summerwave-*; do
    [ -L "$link" ] || continue
    target=$(readlink "$link")
    case $target in
        "$root"/Shore/*)
            if [ ! -e "$target" ]; then
                rm -f "$link" && changed=1
            fi
            ;;
    esac
done

# If the shared global selection pointed at a version we just removed, fall
# back to system instead of leaving every pyenv command erroring out.
if [ -f "$PYENV_ROOT/version" ]; then
    current=$(head -n 1 "$PYENV_ROOT/version" 2>/dev/null || true)
    case $current in
        summerwave-*)
            if [ ! -e "$PYENV_ROOT/versions/$current" ]; then
                printf 'system\n' > "$PYENV_ROOT/version" 2>/dev/null && changed=1
            fi
            ;;
    esac
fi

if [ "$changed" = 1 ]; then
    "$base/libexec/pyenv" rehash >/dev/null 2>&1 || true
fi

exec "$base/libexec/pyenv" "$@"
LAUNCHER
chmod 755 "$TREE/bin/pyenv"

mkdir -p "$OUT"
ARCHIVE="$OUT/pyenv@${VERSION}.${TAG}.tar.bz2"
tar cjf "$ARCHIVE" -C "$TREE" . || die "cannot pack $ARCHIVE"

say ""
say "${GREEN}🌊 Artifact: $ARCHIVE${RESET}"
say "   sha256: $(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
say "   size:   $(du -h "$ARCHIVE" | awk '{print $1}')"
