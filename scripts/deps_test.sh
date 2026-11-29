#!/bin/bash

# deps_test.sh
# 端到端依赖回归：装一个带依赖链的包 → 运行二进制 → 确认没有未解析的库引用
# → 检查引用计数标记 → 卸载 → 确认依赖目录与软链接都被级联清理
#
# 用法：
#   bash scripts/deps_test.sh                         # 全量：infosource 里所有声明了 deps 的包
#   bash scripts/deps_test.sh wget@1.25.0 tmux@3.6     # 只测指定的包
#   bash scripts/deps_test.sh --infosource <目录>      # 指定 infosource 检出目录
#
# 全量模式下每个包各取最高版本，一个包失败不会中断其余的，最后统一汇总。

set -o pipefail

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
YELLOW='\033[33m'
RESET='\033[0m'

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.sh
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/components.sh"
WAVE_BIN="$REPO_DIR/lib/wave.py"

INFOSOURCE_DIR=""
PKGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --infosource)   INFOSOURCE_DIR="$2"; shift 2 ;;
        --infosource=*) INFOSOURCE_DIR="${1#*=}"; shift ;;
        *)              PKGS+=("$1"); shift ;;
    esac
done

if [[ ! -f "$WAVE_BIN" ]]; then
    echo -e "${RED_BOLD}🌊 Error: wave.py not found at $WAVE_BIN${RESET}"
    exit 1
fi

# 沙箱：这个测试会真装真卸，必须在自己的树里跑。以前它读的是**真实**安装的
# base_dir，跑一次就把现有安装改一遍（2026-11-24 的教训）。
SANDBOX_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/deps_test.XXXXXX")"

trap 'rm -rf "$SANDBOX_ROOT"' EXIT
sandbox_install_tree "$SANDBOX_ROOT"
BASE_DIR="$SANDBOX_BASE"
PAYLOAD_DIR="$BASE_DIR/Shore"
BIN_DIR="$BASE_DIR/bin"
PAYLOAD_DIR="$BASE_DIR/Shore"

FAILED=0
CASE_FAILED=0
PASSED=0

# ==========================================
# 目标包清单
# ==========================================

discover_pkgs() {
    # 扫 infosource 的 pkginfo（0.1.0 起不再按架构分目录，标签在记录名里），
    # 输出「包名@最高版本 bin_name」。只有声明了 deps: 的包才算「带依赖链」。
    # test_* 是测试夹具，不进池子。
    python3 - "$1" <<'PY'
import pathlib
import platform
import re
import sys

root = pathlib.Path(sys.argv[1])
machine = platform.machine().lower()
arch = "arm64" if machine in ("arm64", "aarch64") else "amd64"
# 记录名是 _<名>@<版本>.<os>-<arch>，客户端会自己接上本机标签 —— 拿整串当版本号
# 会被接成 pkg@1.4.7.macos-arm64.macos-arm64，然后 404。
wanted = f".{('macos' if sys.platform == 'darwin' else 'linux')}-{arch}"
pkg_root = root
if not pkg_root.is_dir():
    sys.exit(0)


def version_key(version):
    parts = [int(part) for part in re.findall(r"\d+", version)]
    return parts + [0] * (4 - len(parts))


for pkg_dir in sorted(pkg_root.iterdir()):
    if not pkg_dir.is_dir() or pkg_dir.name.startswith("test"):
        continue

    # 纯依赖目录（kind: deps，没有 bin_name）不是软件包，装不上也不该进池子
    common_file = pkg_dir / f"_{pkg_dir.name}@common"
    if not common_file.is_file():
        continue
    common_text = common_file.read_text(errors="ignore")
    match = re.search(r'bin_name:\s*"([^"]+)"', common_text)
    if not match or re.search(r'^kind:\s*"deps"', common_text, re.M):
        continue
    bin_name = match.group(1)
    versions = []
    for entry in pkg_dir.iterdir():
        if entry.name.endswith("@common"):
            continue
        if "@" not in entry.name:
            continue
        if not entry.name.endswith(wanted):
            continue
        if re.search(r"^deps:", entry.read_text(errors="ignore"), re.M):
            versions.append(entry.name.split("@", 1)[1][: -len(wanted)])

    if versions:
        print(f"{pkg_dir.name}@{max(versions, key=version_key)} {bin_name}")
PY
}

TARGETS=()
if [[ ${#PKGS[@]} -gt 0 ]]; then
    for pkg in "${PKGS[@]}"; do
        TARGETS+=("$pkg ${pkg%@*}")
    done
elif [[ -n "$INFOSOURCE_DIR" && -d "$INFOSOURCE_DIR" ]]; then
    while IFS= read -r line; do
        [[ -n "$line" ]] && TARGETS+=("$line")
    done < <(discover_pkgs "$INFOSOURCE_DIR")
fi

if [[ ${#TARGETS[@]} -eq 0 ]]; then
    echo -e "${YELLOW}🌊 No dependency-bearing package found, falling back to wget@1.25.0${RESET}"
    TARGETS=("wget@1.25.0 wget")
fi

# 这是一条**真机**回归：要联网装真包。索引域名（raw.githubusercontent.com）
# 在校园网与家宽上十次有三次连不上，那种情况下红的是网络不是依赖链 —— 先探一次，
# 探不通就明确跳过，别让人去查一个不存在的 bug。
INDEX_PROBE="$(
    PYTHONPATH="$(component_paths)" python3 - "$REPO_DIR/lib" <<'PROBE_PY'
import sys

sys.path.insert(0, sys.argv[1])
import domains

print(domains.domain("api") or "https://raw.githubusercontent.com/SummerwaveOrg/SeaLane/HEAD")
PROBE_PY
)"
# 探的正是 install 的第一步（读 _<名>@common）：只探 /versions 不够，那个文件
# 小、常能通，而单条记录那次连接被 reset 才是真正的拦路虎。三次都失败才跳过。
PROBE_PKG="${TARGETS[0]%%@*}"
PROBE_URL="$INDEX_PROBE/$PROBE_PKG/_${PROBE_PKG}@common"
PROBE_OK=no
for _ in 1 2 3; do
    curl -fsS --max-time 15 "$PROBE_URL" > /dev/null 2>&1 && { PROBE_OK=yes; break; }
    sleep 2
done
if [[ "$PROBE_OK" != "yes" ]]; then
    echo -e "${YELLOW}🌊 Skipped: the package index is unreachable (this test needs the real one).${RESET}"
    echo -e "${YELLOW}🌊          $PROBE_URL${RESET}"
    exit 0
fi

echo "🌊 Dependency chain test: ${#TARGETS[@]} package(s)"
for target in "${TARGETS[@]}"; do
    echo "   ${target%% *}"
done

# ==========================================
# 单个包的完整回归
# ==========================================

run_case() {
    local PKG="$1"
    local BIN_NAME="$2"
    local VERSION="${PKG##*@}"
    # 0.1.0 的布局：包在 Shore/<包名>/<版本>/，bin/ 下只有不带版本号的链接
    local ARTIFACT_DIR="$PAYLOAD_DIR/${PKG%%@*}/$VERSION"
    local ARTIFACT_LINK="$BIN_DIR/$BIN_NAME"
    local LOG_FILE
    local INSTALL_RC=0
    local MARKERS
    local REMAINING
    local before="$FAILED"

    LOG_FILE="$(mktemp)"

    # 1. 安装（会把整条依赖链拉下来）
    echo ""
    echo "========== install $PKG =========="
    python3 "$WAVE_BIN" install "$PKG" > "$LOG_FILE" 2>&1 || INSTALL_RC=$?
    cat "$LOG_FILE"

    if [[ "$INSTALL_RC" -ne 0 ]]; then
        echo -e "${RED_BOLD}🌊 FAIL: install $PKG${RESET}"
        rm -f "$LOG_FILE"
        FAILED=$((FAILED + 1))
        CASE_FAILED=$((CASE_FAILED + 1))
        return
    fi

    # 2. 二进制要能真正跑起来（relink 漏改会在这里以 dyld 报错暴露）
    #    不同工具认的开关不一样：wget 用 --version，tmux 只认 -V，有的只认 --help，
    #    所以依次试；全都不行才算失败。
    echo "========== run $PKG =========="
    local RUN_OUT=""
    local RUN_RC=1
    local FLAG=""
    for TRY_FLAG in --version -V --help; do
        FLAG="$TRY_FLAG"
        RUN_OUT=$("$ARTIFACT_LINK" "$TRY_FLAG" 2>&1)
        RUN_RC=$?
        [[ "$RUN_RC" -eq 0 ]] && break
    done
    # 判据是「二进制起来了、动态库都解析得到」，不是「它支持这三个开关」。
    # choma 这类工具三个都不认：它会打印用法然后 exit 255 —— 那依然是**跑起来了**，
    # 反倒是 dyld 失败才是这条断言真正要抓的（relink 漏改的症状）。
    RAN_OK=0
    if [[ "$RUN_RC" -eq 0 ]]; then
        RAN_OK=1
    else
        case "$RUN_OUT" in
            *"Library not loaded"*|*"image not found"*)
                RAN_OK=0 ;;
            *"Options:"*|*"Usage:"*|*"usage:"*|*"用法"*)
                RAN_OK=1 ;;
            *)
                RAN_OK=0 ;;
        esac
    fi

    if [[ "$RAN_OK" -eq 1 ]]; then
        if [[ "$RUN_RC" -eq 0 ]]; then
            echo -e "${GREEN}🌊 OK: $PKG $FLAG${RESET}"
        else
            echo -e "${GREEN}🌊 OK: $PKG 起来了（$FLAG 打印用法后 exit ${RUN_RC}）${RESET}"
        fi
    else
        echo -e "${RED_BOLD}🌊 FAIL: $PKG 起不来（最后试的 ${FLAG}，rc=${RUN_RC}）${RESET}"
        echo "$RUN_OUT" | head -12 | sed 's/^/   /'
        FAILED=$((FAILED + 1))
    fi

    # 3. 依赖里的动态库引用不能有未解析项
    if grep -qE 'could not be linked|not provided by any installed dependency' "$LOG_FILE"; then
        echo -e "${RED_BOLD}🌊 FAIL: unresolved library references${RESET}"
        grep -E 'could not be linked|not provided by any installed dependency' "$LOG_FILE"
        FAILED=$((FAILED + 1))
    fi

    # 4. 依赖关系要落到收据上（4.x 的 .depped_* 标记已随旧布局删除：
    #    现在写的是 <安装目录>/_DEPS 与 Note 里的 deps 字段）
    if [[ -s "$ARTIFACT_DIR/_DEPS" ]]; then
        echo "🌊 _DEPS: $(tr '\n' ' ' < "$ARTIFACT_DIR/_DEPS")"
    else
        echo -e "${RED_BOLD}🌊 FAIL: no _DEPS receipt was written${RESET}"
        FAILED=$((FAILED + 1))
    fi
    if [[ -f "$ARTIFACT_DIR/Note" ]] && grep -q '"deps"' "$ARTIFACT_DIR/Note"; then
        echo "🌊 Note records the deps"
    else
        echo -e "${RED_BOLD}🌊 FAIL: Note does not record deps${RESET}"
        FAILED=$((FAILED + 1))
    fi

    # 5. 失败时先把证据留下来（卸载会把依赖树清空，之后就什么都看不到了）
    if [[ "$FAILED" -gt "$before" ]]; then
        echo -e "${YELLOW}🌊 诊断：$PKG 的依赖树里的库文件（含软链接指向）${RESET}"
        find "$PAYLOAD_DIR" -maxdepth 5 -name '*.dylib' -exec ls -la {} \; 2>/dev/null | sed 's/^/   /' | head -30
    fi

    # 6. 卸载，整条依赖链应被级联清理
    echo "========== uninstall $PKG =========="
    python3 "$WAVE_BIN" uninstall "$PKG" > /dev/null 2>&1 || true

    if [[ -e "$ARTIFACT_DIR" || -e "$ARTIFACT_LINK" ]]; then
        echo -e "${RED_BOLD}🌊 FAIL: $PKG was left behind${RESET}"
        FAILED=$((FAILED + 1))
    fi

    # 依赖也装在 Shore/<依赖名>/<版本>/，所以「级联清干净」= Shore 下没有剩目录
    REMAINING=$(find "$PAYLOAD_DIR" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | wc -l | tr -d ' ')
    if [[ "$REMAINING" -ne 0 ]]; then
        echo -e "${RED_BOLD}🌊 FAIL: $REMAINING dependency dir(s) left behind${RESET}"
        find "$PAYLOAD_DIR" -mindepth 2 -maxdepth 2 -type d
        FAILED=$((FAILED + 1))
    fi

    rm -f "$LOG_FILE"

    if [[ "$FAILED" -gt "$before" ]]; then
        echo -e "${RED_BOLD}🌊 $PKG: FAILED${RESET}"
        CASE_FAILED=$((CASE_FAILED + 1))
    else
        echo -e "${GREEN}🌊 $PKG: OK${RESET}"
        PASSED=$((PASSED + 1))
    fi
}

for target in "${TARGETS[@]}"; do
    run_case "${target%% *}" "${target##* }"
done

# ==========================================
# 结果
# ==========================================

echo ""
echo "🌊 Dependency chain test: ${#TARGETS[@]} package(s), $PASSED ok, $CASE_FAILED failed"
if [[ "$FAILED" -gt 0 ]]; then
    echo -e "${RED_BOLD}🌊 Dependency test failed ($FAILED check(s))${RESET}"
    exit 1
fi

echo -e "${GREEN}🌊 Dependency test passed${RESET}"
