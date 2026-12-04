#!/bin/bash

# waveui-sync.sh —— 把 WaveUI 的站点与正式 Release 的 dmg 同步到镜像站
#
# 两个来源，各自唯一：
#   * 站点      ← WaveUI 仓库的 gh-pages 分支（scripts/publish-site.sh 推上去的那份）
#   * dmg       ← GitHub Release 的最新 tag（**不是**仓库里的 dmg/ 目录 ——
#                 那是本地调试构建，永远不会出现在镜像上）
#
# 用法（在服务器上跑，root）：
#   bash /root/mirror-sync/waveui-sync.sh
#
# 环境变量：
#   ROOT        站点根目录，默认 /www/wwwroot/mirror.repohub.top
#   OWNER       目录属主，默认 www:www
#   REPO        WaveUI 仓库，默认 SummerwaveOrg/WaveUI
#   GH_PROXY    下载 dmg 的代理前缀（国内直连 release 常常几 KB/s）
#   GH_API      GitHub API 基地址（测试时可换成赝品）

set -uo pipefail

ROOT="${ROOT:-/www/wwwroot/mirror.repohub.top}"
OWNER="${OWNER:-www:www}"
REPO="${REPO:-SummerwaveOrg/WaveUI}"
GH_PROXY="${GH_PROXY:-https://ghproxy.net/}"
GH_API="${GH_API:-https://api.github.com}"
DEST="$ROOT/waveui"
DOWNLOADS="$DEST/Downloads"

GREEN='\033[32m'; RED='\033[1;31m'; YELLOW='\033[33m'; RESET='\033[0m'
ok()   { printf "${GREEN}  ✅ %s${RESET}\n" "$*"; }
no()   { printf "${RED}  ❌ %s${RESET}\n" "$*"; }
note() { printf "${YELLOW}  ·  %s${RESET}\n" "$*"; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

hr
printf '镜像同步 · WaveUI\n'
note "站点    $DEST"
note "下载    ${DOWNLOADS}（← GitHub Release 的正式产物）"
hr

mkdir -p "$DEST" "$DOWNLOADS"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# -------------------- 1. 站点本体 --------------------
#
# 用 gh-pages 而不是仓库里的 site/：gh-pages 是「已经对外发布过」的那一份，
# 拿它同步镜像，两个站点的内容永远一致。仓库里 site/ 还在改的时候，
# 镜像不会先跑出去。
printf '第 1/2 步 · 同步站点页面\n'
if git clone -q --depth 1 --branch gh-pages "https://github.com/$REPO.git" "$WORK/site" 2>/dev/null; then
    # --delete + 排除 Downloads：页面以 gh-pages 为准，dmg 由下一步铺。
    rsync -a --delete --exclude 'Downloads/' --exclude '.DS_Store' --exclude 'CNAME' \
          "$WORK/site/" "$DEST/"
    ok "页面" "$(find "$DEST" -maxdepth 1 -type f | wc -l | tr -d ' ') 个顶层文件"
else
    no "gh-pages 拉不下来；页面保持原样"
fi

# -------------------- 2. 正式 Release 的 dmg --------------------
#
# 文件名固定成 Summerwave-<arch>.dmg（不带版本号），这样页面上的链接不用随
# 发版改动。真身按版本名存着，切换靠符号链接；旧版本留一份，回滚只需改链接。
printf '\n第 2/2 步 · 同步 Release 的 dmg\n'
release="${GH_API}/repos/$REPO/releases/latest"
meta="$WORK/release.json"
if ! curl -sSfL --max-time 60 "$release" -o "$meta"; then
    no "取不到 latest release（${release}）"
    exit 1
fi

# 只认 tar 之外的 dmg；digest 是 GitHub 自己算的 sha256，用作可信锚点。
read -r tag < <(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tag_name"])' "$meta")
assets="$(python3 - "$meta" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
for item in doc.get("assets", []):
    name = item.get("name", "")
    if not name.endswith(".dmg"):
        continue
    digest = (item.get("digest") or "").removeprefix("sha256:")
    arch = "arm64" if "arm64" in name else ("amd64" if "amd64" in name else "")
    if arch and digest:
        print(f"{arch}\t{name}\t{digest}")
PY
)"
if [[ -z "$assets" ]]; then
    no "latest release ($tag) 里没有可用的 dmg"
    exit 1
fi
note "latest release：$tag"

failures=0
sums="$WORK/SHA256SUMS"
: > "$sums"
while IFS=$'\t' read -r arch name digest; do
    [[ -n "$arch" ]] || continue
    versioned="$DOWNLOADS/$name"
    want="$digest"
    have=""
    [[ -f "$versioned" ]] && have="$(sha256sum "$versioned" | awk '{print $1}')"
    if [[ "$have" == "$want" ]]; then
        note "$name 已在（digest 相同）"
    else
        url="https://github.com/$REPO/releases/download/$tag/$name"
        # -C -：断点续传；代理的 HTTP/2 会中途抛 INTERNAL_ERROR，走 1.1。
        rm -f "$versioned.part"
        if curl -sSfL --http1.1 -C - --retry 5 --retry-delay 3 --max-time 1800 \
                --speed-limit 1024 --speed-time 120 \
                -o "$versioned.part" "${GH_PROXY}${url}" \
           || curl -sSfL --http1.1 -C - --retry 5 --retry-delay 3 --max-time 1800 \
                -o "$versioned.part" "$url"; then
            got="$(sha256sum "$versioned.part" | awk '{print $1}')"
            if [[ "$got" == "$want" ]]; then
                mv "$versioned.part" "$versioned"
                ok "$name" "$(numfmt --to=iec "$(stat -c %s "$versioned")")"
            else
                rm -f "$versioned.part"
                no "$name 校验不符（${got} ≠ ${want}）"
                failures=$((failures + 1))
                continue
            fi
        else
            rm -f "$versioned.part"
            # 下载失败时保留旧的版本化文件，链接不换 —— 宁可用上一版，也别给 404。
            no "$name 下载失败"
            failures=$((failures + 1))
            continue
        fi
    fi
    printf '%s  %s\n' "$want" "$name" >> "$sums"
    ln -sfn "$name" "$DOWNLOADS/Summerwave-$arch.dmg"
done <<< "$assets"

printf '%s\n' "$tag" > "$DOWNLOADS/version.txt"
cp "$sums" "$DOWNLOADS/SHA256SUMS"

# 清掉上一个版本的真身（符号链接可能还指着它，所以只删「不是当前 tag」的）
for old in "$DOWNLOADS"/Summerwave-*.dmg; do
    [[ -L "$old" ]] && continue
    base="$(basename "$old")"
    grep -qF "$base" "$DOWNLOADS/SHA256SUMS" || rm -f "$old"
done

chown -R "$OWNER" "$DEST" 2>/dev/null || note "chown 失败（${OWNER}）"
hr
if (( failures )); then
    no "同步完成，但有 $failures 个 dmg 没更新"
    exit 1
fi
ok "同步完成 · $tag"
