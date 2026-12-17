#!/bin/bash
# 镜像站同步：在服务器上把 Summerwave/ 对齐到上游
#
# 五类东西来源不同，不能一把梭：
#   SeaLane / core/<发布 tag> / selfupdate / python  ← git 分支或 tag
#   bottle / deps                                   ← 我们自己的 Release（不碰上游）
# 同步完还要重建 versions 清单 —— 客户端「列出版本」全靠它，漏了会表现为「没有版本可装」。
# 最后再查一遍部署地板（每个 Mach-O 的 minos），超了就报错：那种包装得上、跑起来才炸。
#
# 用法：
#   bash mirror-sync.sh --dry-run    只报告会做什么，不写任何文件
#   bash mirror-sync.sh --no-payloads  只同步 git 树与清单，不碰产物（快）
#   bash mirror-sync.sh              全量同步
#
# 环境变量（都有默认值，正常不用设）：
#   ROOT            站点根目录（DEST=$ROOT/Summerwave）
#   MIRROR_ROOT     bottle/、deps/ 所在的那一层；不设就按标准布局自动判定
#   SRC             工作区（浅克隆与锁都在这里）
#   KEEP_RELEASES   保留最近几个发布 tag 的 core 目录（默认 3）
#   JOBS            产物并发下载数
#   OWNER           站点属主，默认 www:www
#   GH / ORG        上游地址（本地演练时改成 file:// 假仓库）
#
# 退出码：0 全部成功；1 有任何一步失败（cron 包装据此写 ALERT）

set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

ROOT=${ROOT:-/www/wwwroot/mirror.repohub.top}
DEST=$ROOT/Summerwave

# 站点的目录形状有两种（实测都见过），产物树不一定在 Summerwave/ 下面：
#   A. <ROOT>/Summerwave/{bottle,deps,sealane,core,selfupdate,python}
#   B. <ROOT>/{bottle,deps}, Summerwave/{sealane,core,selfupdate,python}
# 下面这几个步骤（产物同步的 --out、清单重建的 --mirror）都要指向**真正有
# bottle/ 的那一层**，选错就会出现「同步全绿、客户端却读不到新包」，
# 或者在最后一步才炸出 `does not look like a mirror root (no bottle/)`。
#
# 顺序：环境变量 > ${DEST}（标准布局）> ${ROOT}（产物在上面一层）> ${DEST}/Summerwave
# （有人手工把那棵嵌套了一层）。都没有就按 $DEST 当首次铺设。
if [[ -n "${MIRROR_ROOT:-}" ]]; then
    :                                    # 显式指定，原样用
elif [[ -d "$DEST/bottle" ]]; then
    MIRROR_ROOT=$DEST
elif [[ -d "$ROOT/bottle" ]]; then
    MIRROR_ROOT=$ROOT
elif [[ -d "$DEST/Summerwave/bottle" ]]; then
    MIRROR_ROOT=$DEST/Summerwave
else
    MIRROR_ROOT=$DEST
fi
SRC=${SRC:-/root/mirror-src}
GH=${GH:-https://github.com}
ORG=${ORG:-SummerwaveOrg}
# 保留最近几个发布 tag（见第 1 步）。第 3 步会删掉不在这个集合里的 core 目录，
# 而老客户端用 selfupdate 装上来的版本指着自己那一版的 tag ——
# 只留 1 个的话，新版一发就会把上一版的 core 目录删掉，停在旧版的用户再也升不上来。
KEEP_RELEASES=${KEEP_RELEASES:-3}
JOBS=${JOBS:-4}
OWNER=${OWNER:-www:www}

DRY_RUN=0
NO_PAYLOADS=0

# 保留策略（镜像类型）：每个包在每个平台只留最新 KEEP_VERSIONS 个版本的产物。
# 0（默认）= 不剪，历史行为不变；1 是最小的有意义值。
# 剪掉的只是产物，索引记录不删 —— 客户端取不到产物时会提示并询问是否回退到上游。
KEEP_VERSIONS=${KEEP_VERSIONS:-0}
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)     DRY_RUN=1; shift ;;
        --no-payloads) NO_PAYLOADS=1; shift ;;
        --keep-versions)
            KEEP_VERSIONS=${2:-}; shift 2 ;;
        --keep-versions=*)
            KEEP_VERSIONS=${1#*=}; shift ;;
        *) echo "未知参数：${1}（可用：--dry-run / --no-payloads / --keep-versions N）"; exit 2 ;;
    esac
done
if ! [[ "$KEEP_VERSIONS" =~ ^[0-9]+$ ]]; then
    echo "保留数量必须是整数（0 = 不剪）：${KEEP_VERSIONS}" >&2
    exit 2
fi

FAIL=0

# 产物要从「我们自己的 Release」取，地址由 domains.py 的内置默认值决定。
# 若这台机器的环境里残留了 MACWAVE_*_DOMAIN，路径会被改到别处（甚至指回自己），
# 那就成了「从镜像同步镜像」。这里显式清掉。
unset SUMMERWAVE_API_DOMAIN SUMMERWAVE_BOTTLE_DOMAIN SUMMERWAVE_DEPS_DOMAIN \
      SUMMERWAVE_CORE_DOMAIN SUMMERWAVE_RELEASE_DOMAIN SUMMERWAVE_PYTHON_DOMAIN \
      SUMMERWAVE_RUNTIME_DOMAIN MACWAVE_PIP_INDEX

hr()   { printf '%s\n' "------------------------------------------------------------"; }
ok()   { printf '  ✅ %-44s %s\n' "$1" "${2:-}"; }
no()   { FAIL=$((FAIL+1)); printf '  ❌ %-44s %s\n' "$1" "${2:-}"; }
note() { printf '  ·  %s\n' "$*"; }
mw_say()  { printf '%s\n' "$*"; }

# -------------------- 小工具 --------------------

# toml_value 文件 键 —— 读平铺的 key = "value"。读不到返回非零。
#
# 用 while read 在 bash 里逐行匹配，不用 `| grep | head -1`：后者在 pipefail 下
# 会因为 head 提前退出让管道返回 141（SIGPIPE），「拿到了值却算失败」极难查。
# 读 [section] 下的 key（config/portable_python.toml 的 [macos-arm64] 这类）。
# 只在镜像脚本里用；toml_value 保持平铺语义不变。
toml_section_value() {
    local file=$1 section=$2 key=$3 line current="" inside=0
    [[ -f "$file" ]] || return 1
    while IFS= read -r line; do
        line=${line%%#*}
        if [[ "$line" =~ ^[[:space:]]*\[([^]]+)\][[:space:]]*$ ]]; then
            current="${BASH_REMATCH[1]}"
            if [[ "$current" == "$section" ]]; then inside=1; else inside=0; fi
            continue
        fi
        (( inside )) || continue
        if [[ "$line" =~ ^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"(.*)\"[[:space:]]*$ ]]; then
            printf '%s' "${BASH_REMATCH[1]}"
            return 0
        fi
    done < "$file"
    return 1
}


toml_value() {
    local file=$1 key=$2 line
    [[ -f "$file" ]] || return 1
    while IFS= read -r line; do
        line=${line%%#*}
        if [[ "$line" =~ ^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"(.*)\"[[:space:]]*$ ]]; then
            printf '%s' "${BASH_REMATCH[1]}"
            return 0
        fi
    done < "$file"
    return 1
}

# sha256_of 文件 —— Linux 用 sha256sum，macOS 用 shasum（本地演练会用到）
sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}


# -------------------- 防重入 --------------------

mkdir -p "$SRC" || { mw_say "❌ 建不了工作区 $SRC"; exit 1; }
LOCK="$SRC/.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
    mw_say "另一轮同步正在进行（${LOCK}），本次跳过"
    exit 0
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

# -------------------- 取一份干净的源码 --------------------

# git_update 名称 仓库 引用 —— 克隆或就地更新到该引用的最新提交
#
# 用 fetch + reset 而不是 pull：浅克隆上 pull 遇到分支切换会失败，
# 而 reset --hard FETCH_HEAD 对「换引用」与「快进」是同一种写法。
git_update() {
    local key=$1 repo=$2 ref=$3
    local dir="$SRC/$key" url="$GH/$ORG/$repo"

    if [[ ! -d "$dir/.git" ]]; then
        rm -rf "$dir"
        git clone --quiet --depth 1 --branch "$ref" "$url" "$dir" >/dev/null 2>&1
        [[ -d "$dir/.git" ]] || return 1
    else
        # 克隆里记着当初的 remote 地址；GH/ORG 变了要跟着改，否则改了两处地址还在fetch旧的
        git -C "$dir" remote set-url origin "$url" >/dev/null 2>&1
        git -C "$dir" fetch --quiet --depth 1 origin "$ref" >/dev/null 2>&1 || return 1
        git -C "$dir" reset --quiet --hard FETCH_HEAD >/dev/null 2>&1 || return 1
        git -C "$dir" clean -qxdf >/dev/null 2>&1 || return 1
    fi
    return 0
}

# publish 目录 目标 [额外排除] —— 把一棵树铺到站点上
publish() {
    local dir=$1 dest=$2 exclude=${3:-}
    local args=(-a --partial)

    # versions 由第 5 步生成，上游没有 —— 不排除就会被 --delete 删掉
    args+=(--exclude versions --exclude .git)
    [[ -n "$exclude" ]] && args+=(--exclude "$exclude")

    mkdir -p "$dest" || return 1
    # `--exclude versions` 的副作用：存着 versions 的目录删不掉，rsync 会为每个
    # 这样的目录打一行 `cannot delete non-empty directory:`。那是**预期**的 ——
    # versions 是本地生成的，必须留着。这类行单独挑出去，只报真正的错误，
    # 否则一次同步刷出两百行红字，真失败反而看不见。
    # 整段输出一起收（不加 -v 时 rsync 的 stdout 基本是空的），再挑出噪声行。
    # 不用 `2>&1 >/dev/null`：那样在命令替换里 stderr 会跟着 stdout 一起丢掉。
    local out rc benign=0 line
    out=$(rsync "${args[@]}" --delete "$dir/" "$dest/" 2>&1)
    rc=$?
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        # 两种写法都要认：rsync 3.x 是 `cannot delete non-empty directory: <路径>`，
        # macOS 自带的 2.6.9 是 `<路径>: not empty, cannot delete`。
        case "$line" in
            "cannot delete non-empty directory: "*|*"not empty, cannot delete"*)
                benign=$((benign+1)) ;;
            *) printf '%s\n' "$line" >&2 ;;
        esac
    done <<< "$out"
    if (( benign > 0 )); then
        note "保留 $benign 个含 versions 的目录（预期行为，不是错误）"
    fi
    return "$rc"
}

# tree 名称 仓库 引用 目标 [额外排除]
tree() {
    local key=$1 repo=$2 ref=$3 dest=$4 exclude=${5:-}

    if (( DRY_RUN )); then
        local want
        want=$(git ls-remote "$GH/$ORG/$repo" "$ref" 2>/dev/null | awk 'NR==1{print substr($1,1,8)}')
        if [[ -z "$want" ]]; then
            no "$key" "上游 $repo 的 $ref 取不到"
            return 1
        fi
        ok "$key" "上游 $ref @ ${want}"
        return 0
    fi

    if ! git_update "$key" "$repo" "$ref"; then
        no "$key" "$repo 的 $ref 更新失败"
        return 1
    fi
    if ! publish "$SRC/$key" "$dest" "$exclude"; then
        no "$key" "rsync 到 $dest 失败"
        return 1
    fi
    ok "$key" "$(find "$dest" -type f | wc -l | tr -d ' ') 个文件"
    return 0
}

# -------------------- 主流程 --------------------

mw_say "镜像同步 · Summerwave"
mw_say "  站点根目录 $ROOT"
mw_say "  产物树     ${MIRROR_ROOT}（bottle/、deps/ 所在的那一层）"
mw_say "  工作区     $SRC"
(( DRY_RUN )) && mw_say "  模式       演练（不写文件）"
hr

mw_say "第 1/8 步 · 取同步工具与当前发布线"

if (( DRY_RUN )); then
    note "演练模式：跳过工具克隆"
else
    # 跟哪条分支取工具：默认 1.0（活跃开发线，sync_payloads / build_catalog /
    # audit_min_os 都在这条线上迭代）。main 是已发布线，只在发版时才动 ——
    # 拿它当工具来源，服务器就会一直跑几个月前的脚本。
    if git_update tools Summerwave "${TOOLS_REF:-1.0}"; then
        ok "同步工具" "$SRC/tools"
    else
        no "同步工具" "取不到 Summerwave 仓库，后面都做不了"
        hr; mw_say "❌ 中止：拿不到工具就没有可信的命名规则"; exit 1
    fi
fi

CUR=""
# 发布线现在是**发布 tag**，不是 configdata 里的 branch 字段（那个仓库已归档）。
# 客户端拼的是 <CORE>/<tag>/…（scripts/build_installer.py --ref 注入 MACWAVE_CORE_REF），
# 所以镜像必须按 tag 铺目录 —— 按分支铺的话路径永远对不上，取核心本体必 404。
#
# tag 列表从 GitHub 的发布接口取（api.github.com，校园网实测成功率最高）。
# 不读 configdata：它 2026-11-28 已归档，读出来的是 MacWave 4.x 时期的 branch: 4.1。
if (( DRY_RUN )); then
    note "演练模式：仍会向 GitHub 查询发布 tag 列表"
fi
RELEASE_API="https://api.github.com/repos/$ORG/Summerwave/releases?per_page=100"
_token=""
[[ -n "${GH_TOKEN:-}" ]] && _token="Authorization: Bearer $GH_TOKEN"
RELEASES=$(curl -fsSL --max-time 60 --retry 3 --retry-delay 2 \
               ${_token:+-H "$_token"} -H "Accept: application/vnd.github+json" \
               "$RELEASE_API" 2>/dev/null \
           | grep -o '"tag_name":[[:space:]]*"[^"]*"' \
           | sed 's/.*"\([^"]*\)"$/\1/')
if [[ -z "$RELEASES" ]]; then
    # 还没发布过任何版本时 tag 列表就是空的 —— 那不是错误，而是「core 无可同步」。
    # 索引与产物照样可以先铺（它们不依赖 tag），等发了版再跑一次就有 core 了。
    note "还没有任何发布 tag（仓库尚未发布）—— 本次跳过 core，其余照常同步"
    TAGS=""
    CUR=""
else
    # 保留最近的 N 个发布（含当前最新那个）。老 tag 目录会一直留着 —— 那是
    # 「镜像仍在服务一个已下线的版本」。N 取 3：够 N-1 / N-2 两条退路。
    CUR=$(printf '%s\n' "$RELEASES" | head -1)
    TAGS=$(printf '%s\n' "$RELEASES" | head -"$KEEP_RELEASES")
    note "当前发布 ${CUR}，共保留 $(printf '%s\n' "$TAGS" | wc -l | tr -d ' ') 个发布 tag"
fi

hr
mw_say "第 2/8 步 · 同步索引、解释器与发布接口"
# SeaLane（索引仓）要铺进一层 `HEAD/`：客户端默认地址是
# `…/SummerwaveOrg/SeaLane/HEAD`（HEAD 是默认分支的别名），拼路径时直接接
# `<名>/_<名>@<版本>.macos-<arch>`（0.1.0 起单一命名空间，平台标签编在记录名里）。站点上那层
# HEAD 是真实目录（nginx 只做 `alias /…/Summerwave/sealane/`），所以数据必须落在 HEAD 里。
infosource_publish() {
    tree sealane SeaLane main "$DEST/sealane/HEAD" || return 1

    # 旧版脚本把同一份内容铺在上一级（`$DEST/sealane/pkg/…`）。留着有两个坏处：
    # 一是占空间，二是排查时容易对着那份没人读的副本找问题。
    local stale
    for stale in pkg docs scripts deps .github README.md LICENSE .gitignore \
                 fill_deps.py versions; do
        [[ -e "$DEST/sealane/$stale" ]] || continue
        if (( DRY_RUN )); then
            note "演练模式：会删掉旧布局 $DEST/sealane/$stale"
        else
            rm -rf "${DEST:?}/sealane/$stale"
            note "已清掉旧布局 $DEST/sealane/$stale"
        fi
    done
    return 0
}
infosource_publish
# 发布接口（自更新用）。0.1.0 起没有 Selfupdate 仓库了：该装哪一版来自 GitHub 的
# release，资产是 install.sh 与它的 .sig。
#
# 两种路径都铺：
#   <release>/releases/download/<tag>/install.sh   ← 镜像模式（按文件名）
#   <release>/releases/assets/<id>                 ← 与 GitHub 完全同形
# 第二条是硬链接，不占第二份空间；这样「一套拼接规则通吃」也成立 —— 用户把
# SUMMERWAVE_RELEASE_DOMAIN 指过来之后，无论客户端拼 id 还是拼文件名都能取到。
release_publish() {
    local api="https://api.github.com/repos/SummerwaveOrg/Summerwave"
    local dest="$DEST/release" tag name dir

    if (( DRY_RUN )); then
        note "演练模式：会同步 release 的 latest / tags / download / assets 到 $dest"
        return 0
    fi

    mkdir -p "$dest/tags" "$dest/download" "$dest/assets" || return 1

    curl -fsSL --max-time 60 "$api/releases/latest" -o "$dest/latest" || return 1
    tag=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tag_name"])' \
          "$dest/latest" 2>/dev/null)
    if [[ -z "$tag" ]]; then
        note "读不到 latest 的 tag_name，release 这一块跳过"
        return 1
    fi
    curl -fsSL --max-time 60 "$api/releases/tags/$tag" -o "$dest/tags/$tag" || return 1

    dir="$dest/download/$tag"
    mkdir -p "$dir" || return 1
    # uninstall.sh 也要同步：README 的卸载命令直接指向 <release>/download/uninstall.sh，
    # 漏掉它镜像上那条命令就 404。它不签名（文档里就是 curl | bash）。
    #
    # 那一串之外，`*.pkg` 也要搬：双击安装包随每个 release 分发（给不开终端的人），
    # 55 MB，从镜像取比从 GitHub 取稳得多 —— 国内的 github.com release 通道
    # 常常是 0 字节超时。名字从 `tags/$tag` 那份 JSON 里读，不写死。
    local names=(install.sh install.sh.sig uninstall.sh)
    local pkg
    while IFS= read -r pkg; do
        [[ -n "$pkg" ]] && names+=("$pkg")
    done < <(python3 -c '
import json, sys
info = json.load(open(sys.argv[1]))
for asset in info.get("assets", []):
    if asset.get("name", "").endswith(".pkg"):
        print(asset["name"])
' "$dest/tags/$tag" 2>/dev/null)

    # 期望的字节数：从 tags JSON 里读。**不能只看「文件存在」**——同一个 tag 下的
    # 资产被重新上传过（0.2.1 的 pkg 修完 PATH 后重传了一次），只看存在就永远
    # 停在旧的那份，而镜像上的下载链接照样 200，谁也发现不了。
    local want_size
    for name in "${names[@]}"; do
        want_size="$(python3 -c '
import json, sys
info = json.load(open(sys.argv[1]))
for asset in info.get("assets", []):
    if asset.get("name") == sys.argv[2]:
        print(asset.get("size", 0))
        break
' "$dest/tags/$tag" "$name" 2>/dev/null)"
        if [[ -s "$dir/$name" ]]; then
            # 大小对得上就不重下（55 MB 每 6 小时重下一遍没有意义）。
            if [[ -z "$want_size" || "$(wc -c < "$dir/$name" | tr -d ' ')" == "$want_size" ]]; then
                continue
            fi
            note "$name 大小变了（$(wc -c < "$dir/$name" | tr -d ' ') → ${want_size}），重下"
        fi
        curl -fsSL --max-time 1800 \
            "https://github.com/SummerwaveOrg/Summerwave/releases/download/$tag/$name" \
            -o "$dir/$name.part" && mv "$dir/$name.part" "$dir/$name" || return 1
    done

    python3 - "$dest" "$tag" <<'PY_RELEASE'
import json
import os
import pathlib
import shutil
import sys

dest, tag = pathlib.Path(sys.argv[1]), sys.argv[2]
info = json.loads((dest / "tags" / tag).read_text(encoding="utf-8"))
linked = 0
for asset in info.get("assets", []):
    name, aid = asset.get("name"), asset.get("id")
    if not name or not aid:
        continue
    src = dest / "download" / tag / name
    if not src.is_file():
        continue
    dst = dest / "assets" / str(aid)
    if dst.exists() or dst.is_symlink():
        dst.unlink()
    try:
        os.link(src, dst)          # 同一文件系统：不占第二份空间
    except OSError:
        shutil.copyfile(src, dst)  # 跨设备时才真复制
    linked += 1
print(linked)
PY_RELEASE

    note "release ${tag} 已同步（latest / tags / download / assets）"
    return 0
}
release_publish || note "release 同步失败：自更新会回落到 api.github.com"
# pythondata/<版本>/*.tar.gz 是自带解释器的产物，仓库里没有（二进制不进 git），
# 由下一步单独补。这里不排除的话，--delete 会先把它删掉，镜像就装不了解释器。
tree python     Python     main "$DEST/python" '*.tar.gz'

hr
if [[ -z "$TAGS" ]]; then
    mw_say "第 3/8 步 · 同步 core 发布 tag —— 跳过（仓库还没发过版）"
else
    mw_say "第 3/8 步 · 同步 core 发布 tag（客户端拼的是 <CORE>/<tag>/…）"
fi
CORE_OK=1
for t in $TAGS; do
    tree "core-$t" Summerwave "$t" "$DEST/core/$t" || CORE_OK=0
done

# 每个 core 目录旁边再放一个整包，客户端取 <CORE>/<ref>/archive.tar.gz。
#
# 这一步省的是**延迟**不是带宽：一次安装原本发 90 个请求，每个多 70 ms 就白等
# 6 秒 —— 镜像本来是为了更快，结果比直连还慢。整包里的内容仍然逐条对 sha256，
# 打包不会降低安全性。
#
# 顶层目录必须是 <tag>/，客户端解包用的是 tar --strip-components=1。
if (( ! DRY_RUN )); then
    for t in $TAGS; do
        [[ -d "$DEST/core/$t" ]] || continue
        # 临时文件必须**放在被打包的目录之外**：放在 $t/ 里面时 tar 会边写边读自己，
        # 报 "file changed as we read it" 并以非 0 退出（实测），整包永远打不出来。
        tmp="$DEST/core/.$t.archive.tar.gz.tmp"
        if tar -czf "$tmp" -C "$DEST/core" --exclude='archive.tar.gz*' "$t" 2>/dev/null \
           && mv -f "$tmp" "$DEST/core/$t/archive.tar.gz"; then
            note "core/$t 整包：$(du -h "$DEST/core/$t/archive.tar.gz" | cut -f1)"
            [[ -n "${OWNER:-}" ]] && chown "$OWNER" "$DEST/core/$t/archive.tar.gz" 2>/dev/null
        else
            rm -f "$tmp"
            note "core/$t 整包生成失败 —— 客户端会退回逐文件，功能不受影响"
        fi
    done
fi

# 发布多了，旧 tag 目录会一直留着 —— 那是「镜像仍在服务一个已下线的版本」。
# 只保留最近 KEEP_RELEASES 个 tag。
#
# 但只要有一个 tag 没同步成功就不清理：刚发新版的瞬间新 tag 目录还没建好，
# 清理会把仍在服务的老 tag 删掉 —— 一次上游打嗝变成镜像全站不可用。
if (( ! DRY_RUN && CORE_OK )) && [[ -n "$TAGS" ]] && [[ -d "$DEST/core" ]]; then
    for d in "$DEST/core"/*; do
        [[ -d "$d" ]] || continue
        name=$(basename "$d")
        keep=0
        for t in $TAGS; do [[ "$t" == "$name" ]] && keep=1; done
        if (( keep == 0 )); then
            rm -rf "$d"
            note "删除下线的 core 目录 core/$name"
        fi
    done
elif (( ! DRY_RUN )) && (( ! CORE_OK )); then
    note "有 core tag 没同步成功，跳过清理（避免删掉仍在服务的版本）"
fi

mw_say "第 4/8 步 · 补齐自带解释器的压缩包"

# 0.1.0 起，解释器的版本、文件名、sha256 与 asset id 都在
# config/portable_python.toml（四个平台各一节）。镜像模式客户端拼
#   <PYTHON>/<文件名>
# 所以四个 tar.gz 摊平放在 $DEST/python/ 下即可（见 lib/install.sh 的
# ensure_portable_python）。仓库里只有 toml、没有二进制，这一步必须镜像自己做。
python_platform() {   # python_platform <节名，如 macos-arm64>
    local section=$1 toml="$SRC/tools/config/portable_python.toml" name sha aid dest url
    if [[ ! -f "$toml" ]]; then
        no "python-${section}" "缺 ${toml}（先让第 1 步把 tools 同步下来）"
        return 1
    fi
    name=$(toml_section_value "$toml" "$section" asset)
    sha=$(toml_section_value "$toml" "$section" sha256)
    aid=$(toml_section_value "$toml" "$section" asset_id)
    if [[ -z "$name" || -z "$sha" ]]; then
        no "python-${section}" "portable_python.toml 的 [${section}] 缺 asset / sha256"
        return 1
    fi

    dest="$DEST/python/$name"
    if [[ -f "$dest" ]]; then
        if [[ "$(sha256_of "$dest")" == "$sha" ]]; then
            ok "python-${section}" "${name}（已存在）"
            return 0
        fi
        note "python-${section} 本地这份校验不符，重下"
    fi

    if (( DRY_RUN )); then
        note "python-${section} 将要下载 ${name}"
        return 0
    fi

    # 资产接口能 302 到 CDN，可用时优先用它（与客户端同一条路）；id 缺了才回落文件名
    if [[ -n "$aid" ]]; then
        url="https://api.github.com/repos/SummerwaveOrg/Python/releases/assets/$aid"
    else
        url="https://github.com/SummerwaveOrg/Python/releases/download/cpython-${PY_VERSION}/${name}"
    fi

    mkdir -p "$DEST/python"
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 1800 \
             -H "Accept: application/octet-stream" -o "${dest}.part" "$url"; then
        rm -f "${dest}.part"
        no "python-${section}" "下载失败：${name}"
        return 1
    fi
    if [[ "$(sha256_of "${dest}.part")" != "$sha" ]]; then
        rm -f "${dest}.part"
        no "python-${section}" "sha256 不符，已丢弃（不把验不过的文件留在镜像里）"
        return 1
    fi
    mv "${dest}.part" "$dest"
    ok "python-${section}" "${name}（$(wc -c < "$dest" | tr -d ' ') 字节）"
    return 0
}

PY_VERSION=""
if [[ -f "$SRC/tools/config/portable_python.toml" ]]; then
    PY_VERSION=$(toml_value "$SRC/tools/config/portable_python.toml" version)
fi

if [[ -z "$PY_VERSION" ]]; then
    no "python" "读不到 config/portable_python.toml 里的 version"
    FAIL=$((FAIL+1))
else
    note "当前解释器版本 ${PY_VERSION}"
    for _pf in macos-arm64 macos-amd64 linux-arm64 linux-amd64; do
        python_platform "$_pf" || FAIL=$((FAIL+1))
    done
fi

hr
# 内置运行时（libexec/curl、libexec/openssl）。客户端从
#   <RUNTIME>/<名字>-<版本>/<名字>@<版本>.<平台>
# 取，与 GitHub Release 的路径同形，所以镜像只要摊成同一棵树。
#
# 值来自 config/runtime.toml（唯一来源），与 lib/install.sh 里硬编码的那份由
# scripts/check_runtime_shas.py 钉着不许走散。
runtime_asset() {   # runtime_asset <名字> <版本> <平台> <sha256>
    local name=$1 version=$2 platform=$3 sha=$4
    local dir="$DEST/runtime/${name}-${version}"
    local dest="$dir/${name}@${version}.${platform}"
    local url tmp
    url="${RUNTIME_UPSTREAM}/${name}-${version}/${name}@${version}.${platform}"

    if [[ -f "$dest" ]]; then
        if [[ "$(sha256_of "$dest")" == "$sha" ]]; then
            note "runtime-${name}-${platform} 已存在"
            return 0
        fi
        note "runtime-${name}-${platform} 本地这份校验不符，重下"
    fi
    if (( DRY_RUN )); then
        note "runtime-${name}-${platform} 将要下载"
        return 0
    fi
    mkdir -p "$dir"
    tmp="${dest}.part"
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 300 -o "$tmp" "$url"; then
        rm -f "$tmp"
        no "runtime-${name}-${platform}" "下载失败：${url}"
        return 1
    fi
    if [[ "$(sha256_of "$tmp")" != "$sha" ]]; then
        rm -f "$tmp"
        no "runtime-${name}-${platform}" "sha256 不符，已丢弃"
        return 1
    fi
    mv "$tmp" "$dest"
    ok "runtime-${name}-${platform}" "$(wc -c < "$dest" | tr -d ' ') 字节"
    return 0
}

RUNTIME_TOML="$SRC/tools/config/runtime.toml"
# 产物的上游：默认 GitHub Release（安装器不配镜像时取的也是这里）
RUNTIME_UPSTREAM="${SUMMERWAVE_RUNTIME_DOMAIN:-https://github.com/SummerwaveOrg/Runtime/releases/download}"
if [[ ! -f "$RUNTIME_TOML" ]]; then
    note "没有 config/runtime.toml（工具克隆是旧的）：跳过内置运行时"
else
    for _rt in curl openssl; do
        _rt_version=$(toml_section_value "$RUNTIME_TOML" "$_rt" version)
        if [[ -z "$_rt_version" ]]; then
            note "runtime.toml 里没有 [${_rt}] 的 version：跳过"
            continue
        fi
        for _pf in macos-arm64 macos-amd64 linux-amd64 linux-arm64; do
            _rt_sha=$(toml_section_value "$RUNTIME_TOML" "${_rt}.${_pf}" sha256)
            if [[ -z "$_rt_sha" ]]; then
                no "runtime-${_rt}-${_pf}" "runtime.toml 的 [${_rt}.${_pf}] 缺 sha256"
                FAIL=$((FAIL+1))
                continue
            fi
            runtime_asset "$_rt" "$_rt_version" "$_pf" "$_rt_sha" || FAIL=$((FAIL+1))
        done
    done
fi

hr
mw_say "第 5/8 步 · 补齐产物（bottle / deps）"
if (( DRY_RUN )); then
    note "演练模式：跳过（真跑时从 $ORG/Bottle 的 Release 取 bottle/ 与 deps/ 两类产物，逐字节校验 sha256）"
elif (( NO_PAYLOADS )); then
    note "按要求跳过（--no-payloads）"
elif ! mkdir -p "$DEST/bottle" "$DEST/deps" 2>/dev/null; then
    no "产物" "无法创建 $DEST/bottle 与 $DEST/deps"
else
    # 只增不删：上游删掉一个旧包时，镜像里已有的文件不该跟着消失 ——
    # 客户端的索引缓存可能还指向它。
    # 索引里有几条**故意做坏**的记录（缺 sha256、校验值不符、上游 404），
    # 它们是负向测试夹具，本来就取不到。名单与 CI 共用同一份文件，免得两边走散：
    # 不跳过的话每次同步都会报同样的失败，真正的故障反而被淹没。
    #
    # 先找脚本旁边那份（运维部署时一起传上来），再找工具克隆里的那份 ——
    # 后者要等改动进了 main 才有，而镜像不该等一次合并才能正确工作。
    skip=""
    for candidate in "$SCRIPT_DIR/known-bad-records.txt" \
                     "$SRC/tools/scripts/known-bad-records.txt"; do
        if [[ -f "$candidate" ]]; then
            skip=$(tr '\n' ',' < "$candidate")
            break
        fi
    done
    if [[ -z "$skip" ]]; then
        note "没找到 known-bad-records.txt，坏记录会照常报错"
    fi

    # --keep-versions：让第 5 步和第 5.5 步说同一件事。不给的话，这里会把上一轮
    # 刚剪掉的旧版本再下载一遍（issue #15：每轮白下 ~10 GB）。
    keep_args=()
    (( KEEP_VERSIONS > 0 )) && keep_args=(--keep-versions "$KEEP_VERSIONS")
    out=$(python3 "$SRC/tools/scripts/sync_payloads.py" \
            --infosource "$DEST/sealane/HEAD" \
            --out "$MIRROR_ROOT" \
            --source payload \
            --skip "$skip" \
            --jobs "$JOBS" \
            ${keep_args[@]+"${keep_args[@]}"} 2>&1)
    rc=$?
    mw_say "$out" | tail -6
    if (( rc == 0 )); then
        ok "产物" "$(find "$MIRROR_ROOT/bottle" "$MIRROR_ROOT/deps" -type f 2>/dev/null | wc -l | tr -d ' ') 个文件"
    else
        no "产物" "有失败项，见上（已存在的文件不受影响）"
    fi
fi

# 保留策略。放在产物同步之后、重建清单之前：清单要按剪完之后的树生成。
# 只删 bottle/ 里超出保留数的旧版本；deps/ 不动（依赖通常只有一个版本，
# 删了会让已有安装没法重装）。
if (( ! DRY_RUN && ! NO_PAYLOADS )); then
    hr
    if (( KEEP_VERSIONS > 0 )); then
        mw_say "第 5.5/8 步 · 保留策略（每个包每个平台留最新 ${KEEP_VERSIONS} 个版本）"
        out=$(python3 "$SRC/tools/scripts/prune_payloads.py" \
                --mirror "$MIRROR_ROOT" \
                --keep-versions "$KEEP_VERSIONS" 2>&1)
        rc=$?
        mw_say "$out" | tail -3
        if (( rc == 0 )); then
            ok "保留策略" "每包每平台 ${KEEP_VERSIONS} 个"
        else
            no "保留策略" "有文件删不掉，见上"
        fi
        # 把策略写在站点上：运维、以及将来想知道「这个镜像留几个版本」的人有个准信。
        # 不写进索引目录（那一层会被 rsync --delete 对齐回 git 树）。
        python3 "$SRC/tools/scripts/write_mirror_policy.py" \
            --root "$MIRROR_ROOT" --keep-versions "$KEEP_VERSIONS" >/dev/null 2>&1 \
            && note "策略写入 $MIRROR_ROOT/mirror.json" \
            || note "策略文件没写成（不影响同步）"
    else
        rm -f "$MIRROR_ROOT/mirror.json"
        note "保留策略：全部保留（--keep-versions 0）"
    fi
fi

hr
mw_say "第 6/8 步 · 重建 versions 清单与 catalog.json"
if (( DRY_RUN )); then
    note "演练模式：跳过"
else
    # 剪过产物的镜像必须把记录照列 —— 否则「镜像里没有那个版本」会在版本解析阶段
    # 就报「没有这个版本」，用户连「回退上游」这个选项都看不到。
    keep_missing=()
    (( KEEP_VERSIONS > 0 )) && keep_missing=(--keep-missing)
    out=$(python3 "$SRC/tools/scripts/build_versions_index.py" \
            --infosource "$DEST/sealane/HEAD" \
            --mirror "$MIRROR_ROOT" ${keep_missing[@]+"${keep_missing[@]}"} 2>&1)
    rc=$?
    mw_say "$out" | tail -4
    if (( rc == 0 )); then
        ok "清单" "$(find "$DEST/sealane/HEAD" -name versions -type f | wc -l | tr -d ' ') 个，INDEX.md $([[ -f "$DEST/sealane/HEAD/INDEX.md" ]] && echo 已更新 || echo 未生成)"
    else
        no "清单" "重建失败 —— 客户端会表现为「没有版本可装」"
    fi
    # 整棵索引的单文件投影：客户端读它一次之后，search / info / latest / catalog
    # 全是本地查表。生成失败不算致命 —— 老客户端根本不读它，新客户端会退回逐文件取件，
    # 但新装的客户端会一直慢，所以还是报出来。
    if [[ -f "$SRC/tools/scripts/build_catalog.py" ]]; then
        out=$(python3 "$SRC/tools/scripts/build_catalog.py" \
                --infosource "$DEST/sealane/HEAD" \
                --mirror "$MIRROR_ROOT" \
                --out "$DEST/sealane/HEAD/catalog.json" 2>&1)
        rc=$?
        mw_say "$out" | tail -3
        if (( rc == 0 )); then
            ok "catalog" "$(du -h "$DEST/sealane/HEAD/catalog.json" | cut -f1)（SHA256 $(cut -c1-12 "$DEST/sealane/HEAD/catalog.sha256")）"
        else
            no "catalog" "生成失败 —— 新客户端会退回逐文件取件，功能不受影响但浏览很慢"
        fi
    else
        note "build_catalog.py 还没同步到服务器（工具克隆是旧的）：跳过"
    fi
    # 索引仓库自带的 .git 不该留在站点根下
    rm -rf "$DEST/sealane/HEAD/.git"
fi

hr
mw_say "第 7/8 步 · 部署地板审计（产物能不能在声明的最低 macOS 上跑）"

# 为什么要在同步里做：minos 超标是「装得上、跑起来才炸」，客户端看不出任何异常。
# 这一步读每个 Mach-O 的 LC_BUILD_VERSION.minos，只要有一条超过地板就算失败 ——
# 宁可让同步报错（每天 cron 会提醒），也不要让用户装到一个跑不起来的包。
#
# 判据（不传 --infosource 时就是「比地板」）：
#   记录声明了 min_os → 产物不得超过声明（声明诚实就不算问题）
#   记录没声明        → 产物不得超过地板（超了就是谎报兼容性）
# 地板与 SummerwaveOrg/Ports 的 scripts/build-env.sh 是同一组值：arm64 = 15.0、amd64 = 12.0。
# **在服务器上对本地目录跑**：几千个文件的解压与读取都在本机，不用下载，几十秒。
if (( DRY_RUN )); then
    note "演练模式：跳过"
elif (( NO_PAYLOADS )); then
    note "只同步了索引，没有动产物：跳过（这一轮没有新字节可查）"
else
    AUDIT="$SRC/tools/scripts/audit_min_os.py"
    if [[ ! -f "$AUDIT" ]]; then
        note "audit_min_os.py 还没同步到服务器（工具克隆是旧的）：跳过"
    else
        floor_problems=0
        # 缓存放到 /root 下：$DEST 是站点根，往里写隐藏文件不合适
        AUDIT_CACHE="${AUDIT_CACHE:-/root/mirror-sync/.min-os-cache.json}"
        for arch in arm64 amd64; do
            out=$(python3 "$AUDIT" --mirror "$MIRROR_ROOT" --arch "$arch" \
                    --infosource "$DEST/sealane/HEAD" \
                    --cache "$AUDIT_CACHE" 2>&1)
            rc=$?
            summary=$(printf '%s\n' "$out" | grep -E 'Mach-O slice' | tail -1)
            if (( rc == 0 )); then
                ok "地板 $arch" "${summary:-通过}"
            else
                floor_problems=$((floor_problems + rc))
                mw_say "$out" | grep -E '^   ❌' | head -8
                no "地板 $arch" "${summary:-有产物超过部署地板}"
            fi
        done
        if (( floor_problems == 0 )); then
            note "超过地板的产物：0（这是必要条件，真能跑还要在旧系统上实跑）"
        fi
    fi
fi

hr
# -------------------- 第 8 步：WaveUI 站点与 dmg --------------------
#
# 与前面七步是两回事：前面同步的是 Summerwave 的**数据层**（索引 + 产物），
# 这一步同步的是 WaveUI 的**展示层**（静态页面）与它那几个 dmg。
#
# dmg 只从 GitHub Release 取 —— 仓库里 dmg/ 目录是本地调试构建，绝不进镜像。
# 站点从 gh-pages 取，所以「镜像上看到的」= 「ui.summerwave.org 上看到的」。
if (( DRY_RUN )); then
    mw_say "第 8/8 步 · WaveUI 站点与 dmg —— 跳过（演练模式）"
else
    mw_say "第 8/8 步 · WaveUI 站点与 dmg"
    WAVEUI_SYNC="$(dirname "${BASH_SOURCE[0]}")/waveui-sync.sh"
    if [[ ! -f "$WAVEUI_SYNC" ]]; then
        note "waveui-sync.sh 还没同步到服务器：跳过"
    else
        ROOT="$ROOT" OWNER="$OWNER" bash "$WAVEUI_SYNC" 2>&1 | sed 's/^/  /'
        waveui_rc=${PIPESTATUS[0]}
        if (( waveui_rc != 0 )); then
            FAIL=$((FAIL + 1))
            no "WaveUI" "站点或 dmg 没同步完整"
        fi
    fi
fi

hr
if (( ! DRY_RUN )); then
    # 只在这次真的往产物树写过东西时才 chown 它 —— 产物动辄 1.5 GB，
    # `--no-payloads` 时递归改一遍纯属白花时间（况且那一轮它是只读的）。
    chown_ok=1
    chown -R "$OWNER" "$DEST" 2>/dev/null || chown_ok=0
    if (( ! NO_PAYLOADS )) && [[ "$MIRROR_ROOT" != "$DEST" ]]; then
        chown -R "$OWNER" "$MIRROR_ROOT" 2>/dev/null || chown_ok=0
    fi
    if (( chown_ok )); then
        ok "属主" "$OWNER"
    else
        no "属主" "chown 失败（nginx 可能读不到新文件）"
    fi
fi

hr
if (( FAIL > 0 )); then
    mw_say "❌ $FAIL 项失败"
    exit 1
fi
mw_say "✅ 同步完成"
exit 0
