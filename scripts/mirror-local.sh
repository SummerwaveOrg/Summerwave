#!/bin/bash

# mirror-local.sh
# 把某个包（或几个包）的索引记录与产物摊成一份**本地镜像**目录，再起一个静态服务器，
# 于是 `wave install <包>` 不需要公网镜像也能装成功。
#
# 为什么需要它：镜像站不可达时（校园网、家宽到境外、服务器维护），只有两条路 ——
# 等，或者自己当镜像。wave 没有 `--from-file` 这类命令，它只认「地址 + 索引 + 产物」，
# 而这恰好就是一份静态目录树：
#
#   <root>/sealane/HEAD/<包>/_<包>@common              索引
#   <root>/sealane/HEAD/<包>/_<包>@<版本>.<os>-<arch>
#   <root>/bottle/<包>/<包>@<版本>.<os>-<arch>.tar.bz2  产物
#
# 目录名必须与 wave mirror set --all 拼出来的路径一致（sealane/HEAD、bottle、deps…），
# 否则 wave 会去访问不存在的地址 —— 这是唯一容易写错的地方。
#
# 用法：
#   scripts/local-mirror.sh hamc                 # 最新版本，本机架构
#   scripts/local-mirror.sh hamc@0.2.0           # 指定版本
#   scripts/local-mirror.sh hamc --arch amd64    # 指定架构（默认本机）
#   scripts/local-mirror.sh --serve              # 只起服务器（目录已备好时）
#
# 依赖：gh（登录状态）、python3。取件走 GitHub，因此**不需要**镜像站可达。

set -euo pipefail

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
YELLOW='\033[33m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

SEALANE_REPO="${SEALANE_REPO:-SummerwaveOrg/SeaLane}"
BOTTLE_REPO="${BOTTLE_REPO:-SummerwaveOrg/Bottle}"
ROOT="${LOCAL_MIRROR_ROOT:-$REPO_DIR/tmp/local-mirror}"
PORT="${LOCAL_MIRROR_PORT:-8712}"

die() { echo -e "${RED_BOLD}🌊 Error: $*${RESET}" >&2; exit 1; }

arch() {
    if [[ -n "${LOCAL_MIRROR_ARCH:-}" ]]; then
        echo "$LOCAL_MIRROR_ARCH"; return
    fi
    case "$(uname -m)" in
        arm64|aarch64) echo arm64 ;;
        x86_64|amd64)  echo amd64 ;;
        *) die "unsupported machine: $(uname -m); pass --arch arm64|amd64" ;;
    esac
}

serve() {
    # 版本清单：`wave install <包>` 不带版本号时会先取 <api>/<包>/versions；
    # 用 GitHub API 时那是 JSON，镜像只需要纯文本「一行一个」。漏了这一份，
    # 安装会在第 4 步停在「cannot reach the package list」。
    local idx_root="$ROOT/sealane/HEAD"
    if [[ -d "$idx_root" ]]; then
        find "$idx_root" -mindepth 1 -maxdepth 1 -type d ! -name HEAD \
            -exec basename {} \; | sort > "$idx_root/versions"
        for dir in "$idx_root"/*/; do
            [[ -d "$dir" ]] || continue
            find "$dir" -mindepth 1 -maxdepth 1 -type f ! -name versions \
                -exec basename {} \; | sort > "$dir/versions"
        done
    fi

    echo "🌊 Serving $ROOT on http://127.0.0.1:$PORT"
    echo "   In another terminal:"
    echo -e "${GREEN}     wave mirror set --all http://127.0.0.1:$PORT${RESET}"
    echo -e "${GREEN}     wave install <package>${RESET}"
    echo "   (undo one entry later with: wave mirror unset <name>; see 'wave mirror')"
    exec python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$ROOT"
}

# 从索引里挑版本：给定版本就用它，否则用目录里最高的那个
pick_version() {
    local name="$1" want="${2:-}"
    if [[ -n "$want" ]]; then
        echo "$want"; return
    fi
    gh api "repos/$SEALANE_REPO/contents/$name" --jq '.[].name' 2>/dev/null \
        | sed -n "s/^_${name}@\(.*\)\.${OS_TAG}-${ARCH}$/\1/p" \
        | sort -V | tail -1
}

fetch_package() {
    local spec="$1" name version
    name="${spec%%@*}"
    version=""
    [[ "$spec" == *@* ]] && version="${spec#*@}"

    version="$(pick_version "$name" "$version")"
    [[ -n "$version" ]] || die "no record for $name ($OS_TAG-$ARCH) in $SEALANE_REPO"

    local idx="$ROOT/sealane/HEAD/$name"
    local pay="$ROOT/bottle/$name"
    mkdir -p "$idx" "$pay"

    echo "🌊 $name@$version ($OS_TAG-$ARCH)"
    gh api "repos/$SEALANE_REPO/contents/$name/_${name}@common" --jq .content \
        | base64 -d > "$idx/_${name}@common" || die "cannot read _${name}@common"
    gh api "repos/$SEALANE_REPO/contents/$name/_${name}@${version}.${OS_TAG}-${ARCH}" \
        --jq .content | base64 -d > "$idx/_${name}@${version}.${OS_TAG}-${ARCH}" \
        || die "no record for $name@$version ($OS_TAG-$ARCH)"

    local file
    file="$(sed -n 's/^file: "\(.*\)"$/\1/p' "$idx/_${name}@${version}.${OS_TAG}-${ARCH}")"
    [[ -n "$file" ]] || die "record for $name@$version has no file field"

    if [[ ! -f "$pay/$file" ]]; then
        gh release download "$name" --repo "$BOTTLE_REPO" --pattern "$file" \
            --dir "$pay" --clobber || die "cannot download $file from $BOTTLE_REPO"
    fi

    # 记录里的 sha256 说的是这份字节；对不上宁可现在失败，也不要等装到一半
    local expect actual
    expect="$(sed -n 's/^sha256: "\(.*\)"$/\1/p' "$idx/_${name}@${version}.${OS_TAG}-${ARCH}")"
    actual="$(shasum -a 256 "$pay/$file" | awk '{print $1}')"
    [[ "$expect" == "$actual" ]] \
        || die "sha256 mismatch for $file (record $expect, file $actual)"
    echo "   ✓ record + payload verified"
}

OS_TAG="macos"
[[ "$(uname -s)" == "Linux" ]] && OS_TAG="linux"

want_serve_only=0
packages=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --serve) want_serve_only=1; shift ;;
        --arch) ARCH="$2"; shift 2 ;;
        -h|--help) sed -n '3,25p' "${BASH_SOURCE[0]}"; exit 0 ;;
        -*) die "unknown option $1" ;;
        *) packages+=("$1"); shift ;;
    esac
done
ARCH="${ARCH:-$(arch)}"

mkdir -p "$ROOT"
if (( want_serve_only == 0 )); then
    (( ${#packages[@]} )) || die "nothing to do: name a package (e.g. hamc) or use --serve"
    for spec in "${packages[@]}"; do
        fetch_package "$spec"
    done
fi

serve
