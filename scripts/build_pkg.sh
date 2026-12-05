#!/bin/bash

# build_pkg.sh —— 打一个「双击就装好」的 .pkg：Summerwave（命令行）+ WaveUI（桌面端）
#
# 为什么需要它：install.sh 面向的是愿意开终端的用户，WaveUI 的 dmg 只管应用本身。
# 要发给一个不懂命令行的朋友，这两步都不合适 —— 他得先认出终端、粘一条 curl 命令、
# 再单独装个 app，还要自己把 wave 加进 PATH。.pkg 把这些收成一次「下一步 → 安装」。
#
# 用法：
#   bash scripts/build_pkg.sh --version 0.2.1@2026-12-04T0205Z \
#        --ref v0.2.1@2026-12-04T0205Z --app ../WaveUI/.build/pkg-app/Summerwave.app
#
# 关键决定：
#   * **自带全部字节**（离线可装）：代码树、两份 macOS 自带 Python、两份 macOS
#     自带 curl 都在包里。
#     走网络的话，装到一半断线会留下半棵树，而朋友那边既看不到日志也不知道重试。
#     代价是包大一点（≈60 MB），换来「断网也能装完」。
#   * **不带任何凭据**：镜像账号是点对点给的，写进分发包等于对全世界的分发包公开。
#     安装完由使用者自己 `wave mirror set`（一条命令，与 shell 无关）。
#   * **app 用 universal**：我们不知道对方的 Mac 是哪种芯片。dmg 仍然按架构分，
#     那是下载页让用户自己选的场景；这里的场景是「一个文件发过去」。
#   * **PATH 用 /etc/paths.d**：不猜对方的 shell（bash / zsh / fish 的 rc 文件各不同），
#     /etc/paths.d 是 macOS 自己的机制，登录 shell 自动带上。
#
# 产物：dist/Summerwave-<版本>.pkg，以及它的 sha256。

set -o pipefail

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
YELLOW='\033[33m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

VERSION=""
REF=""
APP=""
UI_VERSION=""
INSTALLER=""
OUT=""
PIP_INDEX=""            # 空 = 用包内自带的离线 wheelhouse（不需要网络）
# 解释器从哪取。默认优先用环境里已经配好的 SUMMERWAVE_PYTHON_DOMAIN（开发机上通常
# 指着镜像，比 api.github.com 稳得多），没有才走 Release 资产接口。
PY_DOMAIN="${SUMMERWAVE_PYTHON_DOMAIN:-}"
CACHE="${PKG_CACHE:-$HOME/Library/Caches/Summerwave/pkg}"

die() { printf '%b\n' "${RED_BOLD}🌊 Error: $*${RESET}" >&2; exit 1; }
step() { printf '%b\n' "${GREEN}🌊 $*${RESET}"; }
hint() { printf '%b\n' "${YELLOW}🌊 $*${RESET}"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)     VERSION="${2:-}"; shift 2 ;;
        --version=*)   VERSION="${1#*=}"; shift ;;
        --ref)         REF="${2:-}"; shift 2 ;;
        --ref=*)       REF="${1#*=}"; shift ;;
        --app)         APP="${2:-}"; shift 2 ;;
        --app=*)       APP="${1#*=}"; shift ;;
        --ui-version)  UI_VERSION="${2:-}"; shift 2 ;;
        --ui-version=*) UI_VERSION="${1#*=}"; shift ;;
        --installer)   INSTALLER="${2:-}"; shift 2 ;;
        --installer=*) INSTALLER="${1#*=}"; shift ;;
        --python-domain) PY_DOMAIN="${2:-}"; shift 2 ;;
        --python-domain=*) PY_DOMAIN="${1#*=}"; shift ;;
        --pip-index)   PIP_INDEX="${2:-}"; shift 2 ;;
        --pip-index=*) PIP_INDEX="${1#*=}"; shift ;;
        --out)         OUT="${2:-}"; shift 2 ;;
        --out=*)       OUT="${1#*=}"; shift ;;
        -h|--help)     sed -n '3,30p' "$0"; exit 0 ;;
        *)             die "unknown argument: $1" ;;
    esac
done

[[ -n "$VERSION" ]] || die "--version is required (e.g. 0.2.1@2026-12-04T0205Z)"
[[ -n "$REF" ]]     || REF="v$VERSION"
[[ -n "$APP" ]]     || die "--app is required (the Summerwave.app to embed)"
[[ -d "$APP" ]]     || die "app not found: $APP"
[[ -x "$APP/Contents/MacOS/Summerwave" ]] || die "not an app bundle: $APP"
[[ -n "$INSTALLER" ]] || INSTALLER="$REPO_DIR/dist/install.sh"
[[ -f "$INSTALLER" ]] || die "installer not found: $INSTALLER (run scripts/build_installer.py first)"
[[ -n "$OUT" ]] || OUT="$REPO_DIR/dist/Summerwave-$VERSION.pkg"

for tool in pkgbuild productbuild lipo; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool not found (install the Xcode command line tools)"
done

# app 必须是 universal：这个包会被发给「不知道是哪台 Mac」的人。
archs="$(lipo -archs "$APP/Contents/MacOS/Summerwave" 2>/dev/null || true)"
case "$archs" in
    *arm64*x86_64*|*x86_64*arm64*) ;;
    *) die "the app is '$archs', not universal — build it with --arch universal" ;;
esac
[[ -n "$UI_VERSION" ]] || UI_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
                                        "$APP/Contents/Info.plist" 2>/dev/null || echo "unknown")"

VERSION_NUMBER="${VERSION%%@*}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/summerwave-pkg.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
RES_REL="usr/local/share/summerwave"          # 包内路径；相对安装根 /
RES="$ROOT/$RES_REL"

step "Summerwave $VERSION_NUMBER (.pkg) · UI $UI_VERSION · archs $archs"
mkdir -p "$ROOT/Applications" "$RES/core/$REF" "$RES/python" "$WORK/scripts"

# -------------------- 1. 应用 --------------------
# 只拷内容。扩展属性（quarantine / FinderInfo）不能进包：装出来带着它们在
# 别人机器上会被 Gatekeeper 再拦一次，而那时我们在解压后的树里已经查不出原因。
ditto --noextattr --norsrc "$APP" "$ROOT/Applications/Summerwave.app" \
    || die "cannot copy the app bundle"

# -------------------- 2. 安装器 --------------------
cp "$INSTALLER" "$RES/install.sh" || die "cannot copy the installer"
chmod 755 "$RES/install.sh"

# -------------------- 3. 代码树（离线） --------------------
# 只铺**安装器清单里那些文件**，不是整个仓库。清单就在 install.sh 里
# （`MANIFEST_EOF` 那一段），是这一版真正会写进 /opt/macwave 的集合。
# 直接把 git archive 整棵树铺进去也能装（多出来的没人读），但那是白扛 6 MB 的
# release-4.6.0/ 与整个 build/ —— 而我们要发给朋友的文件越小越好。
step "Laying out the tree (only what the installer installs)"
mkdir -p "$WORK/tree"
git -C "$REPO_DIR" archive --format=tar "$REF" | tar -xf - -C "$WORK/tree" \
    || die "cannot export the tree at $REF (is the tag there?)"
"${MACWAVE_PYTHON:-python3}" - "$INSTALLER" "$WORK/tree" "$RES/core/$REF" <<'PY' \
    || die "cannot stage the tree"
import pathlib, shutil, sys

installer, source, dest = (pathlib.Path(arg) for arg in sys.argv[1:4])
lines = installer.read_text(encoding="utf-8").splitlines()
start = next((i for i, line in enumerate(lines) if "<<'MANIFEST_EOF'" in line), None)
if start is None:
    raise SystemExit("no MANIFEST_EOF block in the installer")
end = next((i for i, line in enumerate(lines) if i > start and line.strip() == "MANIFEST_EOF"), None)
if end is None:
    raise SystemExit("the MANIFEST_EOF block is not terminated")

copied = 0
for line in lines[start + 1:end]:
    fields = line.split()
    if len(fields) != 3:
        continue
    rel, exec_flag = fields[0], fields[1]
    src = source / rel
    if not src.is_file():
        raise SystemExit(f"the tree at this tag has no {rel}, but the installer installs it")
    dst = dest / rel
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src, dst)
    if exec_flag == "1":
        dst.chmod(dst.stat().st_mode | 0o111)
    copied += 1
print(f"   {copied} file(s) from the installer manifest")
PY
[[ -f "$RES/core/$REF/lib/wave.py" ]] || die "the staged tree looks wrong (no lib/wave.py)"

# -------------------- 4. 自带 Python（两个 macOS 架构） --------------------
# 一个包要能在两种 Mac 上装，所以两份都塞进去（各约 26 MB）。版本与校验值只从
# config/portable_python.toml 读 —— 那是唯一来源，别在这里再抄一遍。
step "Bundling the portable Python"
# 版本、文件名、校验值只从 config/portable_python.toml 读 —— 唯一来源。
# 下载用 curl 而不是 Python 的 urllib：自带 Python 那份没有系统的根证书
# （conda 的 ca-certificates 在它自己树里），urllib 会直接 SSL 校验失败；
# curl 用系统的信任库，一次就过。
mkdir -p "$CACHE"
"${MACWAVE_PYTHON:-python3}" - "$REPO_DIR/config/portable_python.toml" <<'PY' > "$WORK/python-plan.tsv" \
    || die "cannot read config/portable_python.toml"
import sys, tomllib
doc = tomllib.loads(open(sys.argv[1], encoding="utf-8").read())
for section in ("macos-arm64", "macos-amd64"):
    entry = doc[section]
    print("\t".join((entry["asset"], entry["sha256"], doc["repo"], entry["asset_id"])))
PY

while IFS=$'\t' read -r name want repo asset_id; do
    [[ -n "$name" ]] || continue
    cached="$CACHE/$name"
    target="$RES/python/$name"
    if [[ -f "$cached" && "$(shasum -a 256 "$cached" | awk '{print $1}')" == "$want" ]]; then
        hint "= $name"
    else
        rm -f "$cached.part"
        if [[ -n "$PY_DOMAIN" ]]; then
            url="${PY_DOMAIN%/}/$name"
        else
            # 资产接口要 octet-stream 那个 header，否则回的是 JSON 元数据；-L 跟到 CDN。
            url="https://api.github.com/repos/$repo/releases/assets/$asset_id"
        fi
        # 26 MB 的包在半路断掉过（curl 18: transfer closed）；断点续传 + 重试，
        # 有 aria2c 就用它（多线程、自带续传），没有再退回 curl。
        got_ok=0
        if command -v aria2c >/dev/null 2>&1; then
            if aria2c -x8 -s8 -k1M --file-allocation=none --summary-interval=0 \
                      --max-tries=8 --retry-wait=3 --allow-overwrite=true \
                      --auto-file-renaming=false -d "$CACHE" -o "$name.part" "$url" >/dev/null 2>&1; then
                got_ok=1
            fi
        fi
        if (( got_ok == 0 )); then
            # -H 只对资产接口有意义，对镜像无害（多一个请求头而已）。
            curl -fsSL --http1.1 -C - --retry 8 --retry-delay 5 --max-time 3600 \
                 -H 'Accept: application/octet-stream' \
                 -o "$cached.part" "$url" || die "cannot download $name"
        fi
        got="$(shasum -a 256 "$cached.part" | awk '{print $1}')"
        [[ "$got" == "$want" ]] || { rm -f "$cached.part"; die "sha256 mismatch for $name: $got != $want"; }
        mv "$cached.part" "$cached"
        hint "+ $name"
    fi
    cp "$cached" "$target" || die "cannot stage $name"
done < "$WORK/python-plan.tsv"

# -------------------- 4a. 内置 curl（离线） --------------------
#
# 安装器的 install_libexec_curl 会从 SUMMERWAVE_RUNTIME_DOMAIN 取 curl；不把两份
# macOS curl 也放进包里的话，离线安装会在最后一步尝试连 GitHub，然后静默地少一个
# libexec/curl。版本与 sha256 只从 lib/install.sh 读 —— 那是安装器实际使用的来源。
step "Bundling the built-in curl"
"${MACWAVE_PYTHON:-python3}" - "$REPO_DIR/lib/install.sh" <<'PYPLAN' > "$WORK/curl-plan.tsv" \
    || die "cannot read the curl pins from lib/install.sh"
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
version = re.search(r'^CURL_VERSION="([^"]+)"', text, re.M)
if not version:
    raise SystemExit("no CURL_VERSION in lib/install.sh")
for platform in ("macos-arm64", "macos-amd64"):
    match = re.search(rf'^\s*{platform}\) sha="([0-9a-f]{{64}})"', text, re.M)
    if not match:
        raise SystemExit(f"no sha256 for {platform} in lib/install.sh")
    print("\t".join((version.group(1), platform, match.group(1))))
PYPLAN

# 这个包只服务 macOS；CURL_VERSION 从 install.sh 里读，避免两处各写一遍版本号。
CURL_VERSION="$(awk -F'\t' 'NR==1{print $1}' "$WORK/curl-plan.tsv")"
[[ -n "$CURL_VERSION" ]] || die "cannot determine the curl version"
mkdir -p "$CACHE/runtime" "$RES/runtime/curl-$CURL_VERSION"

while IFS=$'\t' read -r curl_version platform want; do
    [[ -n "$curl_version" ]] || continue
    asset="curl@${curl_version}.${platform}"
    cached="$CACHE/runtime/$asset"
    target="$RES/runtime/curl-$curl_version/$asset"
    if [[ -f "$cached" && "$(shasum -a 256 "$cached" | awk '{print $1}')" == "$want" ]]; then
        hint "= $asset"
    else
        rm -f "$cached.part"
        runtime_domain="${SUMMERWAVE_RUNTIME_DOMAIN:-https://github.com/SummerwaveOrg/Runtime/releases/download}"
        url="${runtime_domain%/}/curl-${curl_version}/$asset"
        curl -fsSL --http1.1 -C - --retry 8 --retry-delay 5 --max-time 600 \
             -o "$cached.part" "$url" || die "cannot download $asset"
        got="$(shasum -a 256 "$cached.part" | awk '{print $1}')"
        [[ "$got" == "$want" ]] || { rm -f "$cached.part"; die "sha256 mismatch for $asset: $got != $want"; }
        mv "$cached.part" "$cached"
        hint "+ $asset"
    fi
    cp -X "$cached" "$target" || die "cannot stage $asset"
done < "$WORK/curl-plan.tsv"

# -------------------- 4b. Python 依赖（离线 wheelhouse） --------------------
#
# 安装器会建一个私有 venv 并 `pip install requests packaging urllib3 rich`。
# 那一步默认回 PyPI —— 离线安装就断在这里。pip 认 `--index-url file://…`，
# 所以把轮子打成一个**本地 simple 索引**，安装时一次网络请求都不发。
#
# 轮子是全平台通用的：十个里有九个是 py3-none-any，剩下 charset_normalizer 是
# universal2（Intel 与 Apple Silicon 同一份）。下面会核一遍，避免哪天变成
# 某个架构专属的轮子还照打不误 —— 那样另一半用户的安装会卡在 pip 上。
if [[ -n "$PIP_INDEX" ]]; then
    hint "--pip-index given: the package will need the network for pip ($PIP_INDEX)"
else
    step "Bundling the Python dependencies (offline)"
    mkdir -p "$CACHE/wheels"
    deps=(requests packaging urllib3 rich)
    # 缓存里已经齐全就不联网（重复打同一个版本时省一次下载）。
    need=1
    if [[ -d "$CACHE/wheels" ]]; then
        for dep in "${deps[@]}"; do
            compgen -G "$CACHE/wheels/${dep//-/_}-*.whl" >/dev/null \
                || compgen -G "$CACHE/wheels/${dep}-*.whl" >/dev/null || need=0
        done
    else
        need=0
    fi
    if (( need == 0 )); then
        "${MACWAVE_PYTHON:-python3}" -m pip download --quiet --only-binary=:all: \
            --dest "$CACHE/wheels" "${deps[@]}" || die "cannot download the dependency wheels"
    fi

    "${MACWAVE_PYTHON:-python3}" - "$CACHE/wheels" "$RES/wheels" <<'PY' || die "cannot build the local wheel index"
import pathlib, re, shutil, sys

source, dest = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
dest.mkdir(parents=True, exist_ok=True)
index = dest / "simple"
if index.exists():
    shutil.rmtree(index)
index.mkdir()
count = 0
for wheel in sorted(source.glob("*.whl")):
    universal = wheel.name.endswith("-none-any.whl") or "universal2" in wheel.name
    if not universal:
        raise SystemExit(f"{wheel.name} is built for one architecture only; "
                         "the .pkg has to install on both Apple Silicon and Intel")
    shutil.copy2(wheel, dest / wheel.name)
    # 项目名：PEP 427 的名字段（第一个 '-' 之前），下划线归一成 '-'
    project = re.split(r"-\d", wheel.name, maxsplit=1)[0].replace("_", "-").lower()
    page = index / project
    page.mkdir(exist_ok=True)
    (page / "index.html").write_text(f'<a href="../../{wheel.name}">{wheel.name}</a>\n')
    count += 1
print(f"   {count} wheel(s) + simple index")
PY
fi

# -------------------- 5. 安装脚本 --------------------
cat > "$WORK/scripts/preinstall" <<'PRE'
#!/bin/bash
# 这个包会同时装上一个桌面应用，而它要求 macOS 26。系统更老时停下来说清楚 ——
# 装到一半才在「打开 app」那一步失败，用户以为是我们装坏了。
set -u
needed=26
running="$(sw_vers -productVersion)"
major="${running%%.*}"
if [[ "$major" -lt "$needed" ]]; then
    echo "" >&2
    echo "Summerwave UI needs macOS $needed or later; this Mac runs $running." >&2
    echo "Install the command-line half alone instead:" >&2
    echo "  https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh" >&2
    echo "" >&2
    exit 1
fi
exit 0
PRE

cat > "$WORK/scripts/postinstall" <<'POST'
#!/bin/bash
# 装完之后：跑安装器（离线），再把 /opt/macwave/bin 加进所有登录 shell 的 PATH。
#
# 这个脚本以 root 运行（pkg 的约定），所以安装器不需要 sudo —— 它判断
# 「要不要提权」那一段会直接过。$HOME 指向 /var/root，但安装根是写死的
# /opt/macwave，状态文件也写在那里，与谁在安装无关。
set -u

RES="/usr/local/share/summerwave"
[[ -f "$RES/install.sh" ]] || { echo "the bundled installer is missing ($RES/install.sh)" >&2; exit 1; }

# 离线：代码树、解释器与自带 curl 都在本包里。file:// 是安装器认的地址形式
# （镜像也用它）。
# pip 源：默认指向包内那份离线 wheelhouse（simple 索引 + 十个轮子）。
# 不这样做的话，安装的最后一步会回 PyPI —— 断网的机器就断在这里，而前面
# 已经装好的部分看上去像是成功了一半。
echo "Installing the Summerwave command-line tools into /opt/macwave ..."
if ! SUMMERWAVE_CORE_DOMAIN="file://$RES/core" \
     SUMMERWAVE_PYTHON_DOMAIN="file://$RES/python" \
     SUMMERWAVE_RUNTIME_DOMAIN="file://$RES/runtime" \
     SUMMERWAVE_PIP_INDEX="__PIP_INDEX__" \
     /bin/bash "$RES/install.sh" --ci; then
    echo "" >&2
    echo "Installing the command-line tools failed (see the output above)." >&2
    echo "The Summerwave UI app was installed, but it will not work without the CLI." >&2
    exit 1
fi

# PATH 与 MANPATH：不猜对方的 shell。/etc/paths.d 与 /etc/manpaths.d 是 macOS
# 自己的机制（/etc/zprofile 里 path_helper 读它们），登录 shell 自动带上。
#
# **两行都不能少**：`wave` 命令本身在 /opt/macwave/lib/ 里（lib/wave 是启动器），
# bin/ 只放软件包的可执行文件。只写 bin 的话，装完新开终端敲 `wave` 是
# command not found —— 而这台开发机上看不出来，因为 ~/.zprofile 里早就有
# install.sh 让我们加的那行 shellenv。`shellenv` 输出的正是这两个目录。
cat > /etc/paths.d/summerwave <<'PATHS'
/opt/macwave/bin
/opt/macwave/lib
PATHS
chmod 644 /etc/paths.d/summerwave

mkdir -p /etc/manpaths.d
echo "/opt/macwave/man" > /etc/manpaths.d/summerwave
chmod 644 /etc/manpaths.d/summerwave

# 包里那份安装器与代码树已经用完，留在磁盘上只会占 60 MB。
rm -rf /usr/local/share/summerwave

exit 0
POST
# 注入 pip 源：默认为包内那份离线索引（绝对路径，安装时就在本包里）。
if [[ -n "$PIP_INDEX" ]]; then
    pip_source="$PIP_INDEX"
else
    pip_source="file:///$RES_REL/wheels/simple"
fi
/usr/bin/sed -i '' "s|__PIP_INDEX__|$pip_source|" "$WORK/scripts/postinstall"
chmod 755 "$WORK/scripts/preinstall" "$WORK/scripts/postinstall"

# -------------------- 6. 安装界面 --------------------
# welcome / readme / conclusion 是用户在「安装」窗口里唯一会读的字。
# 说明与「下一步」写在这里，就不必再单独发一段文字给他。
cat > "$WORK/welcome.html" <<WELCOME
<html><head><meta charset="utf-8"></head><body>
<h2>Summerwave $VERSION_NUMBER</h2>
<p>Summerwave 是一个 macOS 的软件包管理器，本次安装会装好两样东西：</p>
<ul>
  <li><b>Summerwave</b>（命令行工具，装在 <code>/opt/macwave</code>）</li>
  <li><b>Summerwave UI $UI_VERSION</b>（桌面应用，装在「应用程序」里）</li>
</ul>
<p>全程离线完成，不需要网络。</p>
</body></html>
WELCOME

cat > "$WORK/readme.html" <<README
<html><head><meta charset="utf-8"></head><body>
<h3>安装之后</h3>
<ol>
  <li>打开「应用程序」里的 <b>Summerwave</b>（第一次打开请右键 → 打开）。</li>
  <li>要连镜像的话，在「设置」里填地址与账号，或者跑一条
      <code>/opt/macwave/lib/wave mirror set &lt;名称&gt; &lt;地址&gt;</code>。</li>
  <li>新开一个终端窗口，<code>wave</code> 就能用了。</li>
</ol>
<p>卸载：<code>sudo /opt/macwave/lib/wave uninstall</code> 只卸软件包；
彻底移除请用发布页里的 <code>uninstall.sh</code>。</p>
</body></html>
README

# 装完这一页：**不用再抄任何命令**。PATH 已经写进 /etc/paths.d 与
# /etc/manpaths.d（相当于 install.sh 最后让人 eval 的那两步），所以这里只提醒
# 「新开终端窗口」—— 已经开着的窗口读不到新路径。
cat > "$WORK/conclusion.html" <<'CONCLUSION'
<html><head><meta charset="utf-8"></head><body>
<h3>装好了</h3>
<p>在「应用程序」里找到 <b>Summerwave</b> 就能开始用了。</p>
<p><code>wave</code> 命令也已经配好（PATH 与 man 手册都写进了系统设置），
   <b>新开一个终端窗口</b>就能用；已经开着的窗口读不到新路径。</p>
<p>不需要执行 <code>eval</code> 或改 <code>.zshrc</code>。</p>
</body></html>
CONCLUSION

cp "$REPO_DIR/LICENSE" "$WORK/LICENSE.txt"

# -------------------- 7. 打 ----------------------------------------------
# --ownership recommended：包里的属主写成 root:wheel（与 install-location / 一致）。
# 不带 --sign：我们手上没有 Developer ID，签不了；对方首次打开需要「右键 → 打开」
# 或在「隐私与安全性」里放行一次。
step "Building the component package"
pkgbuild --root "$ROOT" \
         --scripts "$WORK/scripts" \
         --identifier org.summerwave.pkg \
         --version "$VERSION_NUMBER" \
         --install-location / \
         --ownership recommended \
         "$WORK/component.pkg" >/dev/null || die "pkgbuild failed"

# distribution.xml **不手写**：先让 productbuild --synthesize 生成一份正确的
# （它会把 pkg-ref、choices-outline、installKBytes 都写对），再把标题与那几段
# 说明插进去。手写的那版漏了 `<pkg-ref …>component.pkg</pkg-ref>`，productbuild
# 不报错、产出一个只有 8 KB 的空包 —— 装上之后什么都没有，而日志里一切正常。
productbuild --synthesize --package "$WORK/component.pkg" "$WORK/distribution.xml" \
    || die "cannot synthesize the distribution"
"${MACWAVE_PYTHON:-python3}" - "$WORK/distribution.xml" "$VERSION_NUMBER" <<'PY' \
    || die "cannot patch the distribution"
import pathlib, sys

path, version = pathlib.Path(sys.argv[1]), sys.argv[2]
text = path.read_text(encoding="utf-8")
# 插在 `<installer-gui-script …>` 那一行之后 —— 不是插在第 1 行之后：
# synthesize 产出的第 1 行是 `<?xml …?>`，往它后面插元素就成了「根元素之外还有内容」。
lines = text.splitlines(keepends=True)
for index, line in enumerate(lines):
    if line.lstrip().startswith("<installer-gui-script"):
        head, rest = "".join(lines[:index + 1]), "".join(lines[index + 1:])
        break
else:
    raise SystemExit("no <installer-gui-script> element in the synthesized distribution")
extra = (
    f"    <title>Summerwave {version}</title>\n"
    "    <organization>org.summerwave</organization>\n"
    '    <domains enable_localSystem="true" enable_currentUserHome="false" enable_anywhere="false"/>\n'
    '    <options customize="never" require-scripts="true" hostArchitectures="arm64,x86_64"/>\n'
    '    <welcome file="welcome.html" mime-type="text/html"/>\n'
    '    <readme file="readme.html" mime-type="text/html"/>\n'
    '    <conclusion file="conclusion.html" mime-type="text/html"/>\n'
    '    <license file="LICENSE.txt" mime-type="text/plain"/>\n'
)
path.write_text(head + "\n" + extra + rest, encoding="utf-8")
print("   distribution: " + head.splitlines()[0].strip())
PY

mkdir -p "$(dirname "$OUT")"
step "Building the product archive"
productbuild --distribution "$WORK/distribution.xml" \
             --resources "$WORK" \
             --package-path "$WORK" \
             "$OUT" >/dev/null || die "productbuild failed"

step "Artifact: $OUT"
step "   size   $(du -h "$OUT" | cut -f1)"
step "   sha256 $(shasum -a 256 "$OUT" | awk '{print $1}')"
