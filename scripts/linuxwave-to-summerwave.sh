#!/bin/bash

# linuxwave-to-summerwave.sh
#
# 在一台**装过旧 LinuxWave** 的 Linux 机器上，把家搬到 Summerwave 1.x。
#
# 为什么需要单独一个脚本：Summerwave 1.0 不兼容任何旧内容 —— 它既不迁移旧布局
# （`bin/<名>@<版本>/`、`deps/`、`links/`），也不清理它们。旧树如果正好也在
# `/home/linuxwave/.linuxwave`（1.0 的安装根），直接覆盖得到的是「新旧混在一起」
# 的树：`wave list` 只读 `Shore/`，旧东西看不见，但磁盘上还在。
#
# 所以这里做四件事：看清楚旧树是什么 → 挪开它 → 装 1.x → 验一遍。
#
# 用法（拷到 U 盘，插到 Linux 机器上）：
#   bash linuxwave-to-summerwave.sh              # 默认：旧树改名备份，再装
#   bash linuxwave-to-summerwave.sh --purge      # 直接删旧树（确认没有包再这么干）
#   bash linuxwave-to-summerwave.sh --keep       # 只看一眼，什么都不改
#   bash linuxwave-to-summerwave.sh --yes        # 不问确认（U 盘上无人值守时）
#
# 镜像账号来自脚本同目录的 mirror.env（见该文件里的注释），也可以命令行给。

set -uo pipefail

BASE_DIR="/home/linuxwave/.linuxwave"
SHARED_USER="linuxwave"
INSTALL_ROOT="/home/linuxwave"

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
YELLOW='\033[33m'
RESET='\033[0m'

mw_say()  { printf '%s\n' "$*"; }
ok()   { printf "${GREEN}🌊 %s${RESET}\n" "$*"; }
warn() { printf "${YELLOW}🌊 %s${RESET}\n" "$*"; }
die()  { printf "${RED_BOLD}🌊 %s${RESET}\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

PURGE=0
KEEP_ONLY=0
ASSUME_YES=0
UNATTENDED=1
INSTALLER=""
MIRROR_HOST="mirror.repohub.top"
MIRROR_USER=""
MIRROR_PASS=""
PIP_INDEX="https://pypi.tuna.tsinghua.edu.cn/simple"

usage() {
    sed -n '3,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    mw_say ""
    mw_say "  --purge              删除旧树而不是改名备份"
    mw_say "  --keep               只检查并报告，不改动任何东西"
    mw_say "  --yes                不问确认"
    mw_say "  --interactive        安装器走交互（默认给 --ci，完全不提问）"
    mw_say "  --installer PATH|URL 安装器位置（默认用同目录的 install.sh）"
    mw_say "  --mirror-host HOST   镜像域名（默认 ${MIRROR_HOST}）"
    mw_say "  --user NAME          镜像账号（默认读同目录 mirror.env）"
    mw_say "  --pass PASS          镜像口令（默认读同目录 mirror.env，或交互输入）"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --purge)        PURGE=1; shift ;;
        --keep)         KEEP_ONLY=1; shift ;;
        --yes|-y)       ASSUME_YES=1; shift ;;
        --interactive)  UNATTENDED=0; shift ;;
        --installer)    INSTALLER="${2:?--installer 需要一个值}"; shift 2 ;;
        --mirror-host)  MIRROR_HOST="${2:?--mirror-host 需要一个值}"; shift 2 ;;
        --user)         MIRROR_USER="${2:?--user 需要一个值}"; shift 2 ;;
        --pass)         MIRROR_PASS="${2:?--pass 需要一个值}"; shift 2 ;;
        -h|--help)      usage; exit 0 ;;
        *)              die "未知参数：$1（--help 看用法）" ;;
    esac
done

# -------------------- 0. 环境自检 --------------------

[[ "$(uname -s)" == "Linux" ]] || die "这个脚本只给 Linux 用（当前是 $(uname -s)）。"

if [[ -f "$SCRIPT_DIR/mirror.env" ]]; then
    # shellcheck disable=SC1091  # 运行期才存在的配置文件，静态分析看不到
    . "$SCRIPT_DIR/mirror.env"
    MIRROR_HOST="${SUMMERWAVE_MIRROR_HOST:-$MIRROR_HOST}"
    MIRROR_USER="${SUMMERWAVE_MIRROR_USER:-$MIRROR_USER}"
    MIRROR_PASS="${SUMMERWAVE_MIRROR_PASS:-$MIRROR_PASS}"
    PIP_INDEX="${SUMMERWAVE_PIP_INDEX:-$PIP_INDEX}"
fi

if [[ -z "$MIRROR_USER" ]]; then
    printf '镜像账号：'
    read -r MIRROR_USER
fi
if [[ -z "$MIRROR_PASS" ]]; then
    printf '镜像口令（不回显）：'
    read -rs MIRROR_PASS
    printf '\n'
fi
[[ -n "$MIRROR_USER" && -n "$MIRROR_PASS" ]] || die "镜像账号或口令为空。"

# 口令只允许这些字符：URL 里 `@ : / # ?` 都会把 userinfo 拆坏，
# 现有的镜像口令都是字母+数字，所以这里直接拦住而不是替用户编码。
case "$MIRROR_PASS" in
    *[@:/#?%\"\'\ ]*) die "口令里有 URL 特殊字符，请换成字母数字组合，或在 mirror.env 里写百分号编码后的值。" ;;
esac

MIRROR="https://${MIRROR_USER}:${MIRROR_PASS}@${MIRROR_HOST}/Summerwave"

mw_say "========== 环境 =========="
mw_say "  安装根     $BASE_DIR"
mw_say "  共享账户   $SHARED_USER"
mw_say "  镜像       https://${MIRROR_USER}:***@${MIRROR_HOST}/Summerwave"
mw_say ""

# -------------------- 1. 看旧树 --------------------

OLD_EXISTS=0
PACKAGE_COUNT=0
if [[ -d "$BASE_DIR" ]]; then
    OLD_EXISTS=1
    mw_say "========== 已有安装树 =========="
    mw_say "  大小       $(du -sh "$BASE_DIR" 2>/dev/null | cut -f1)"
    mw_say "  顶层       $(ls -A "$BASE_DIR" 2>/dev/null | tr '\n' ' ')"
    if [[ -d "$BASE_DIR/Shore" ]]; then
        PACKAGE_COUNT=$(find "$BASE_DIR/Shore" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | wc -l | tr -d ' ')
    fi
    mw_say "  已装包数   $PACKAGE_COUNT"
    if [[ -f "$BASE_DIR/var/config.sh" ]]; then
        mw_say "  旧状态     $(grep -h 'MACWAVE_VERSION' "$BASE_DIR/var/config.sh" 2>/dev/null | head -1)"
    fi
    # 旧布局的标志：1.0 不会有这两个目录
    for legacy in deps links; do
        if [[ -d "$BASE_DIR/$legacy" ]]; then
            mw_say "  旧布局     $BASE_DIR/${legacy}（1.0 不再使用）"
        fi
    done
    mw_say ""
fi

# 旧版本可能装在这几个位置（旧 LinuxWave 的候选菜单），它们不冲突，但要提醒
for other in "/opt/linuxwave" "/usr/local/linuxwave" "$HOME/.local/linuxwave"; do
    [[ -d "$other" ]] && warn "另外发现旧的安装目录：${other}（本脚本不动它，装完自行删除）"
done

if [[ "$KEEP_ONLY" -eq 1 ]]; then
    ok "--keep：只报告，没有改动任何东西。"
    exit 0
fi

# 有包还要求直接删，那必须是人明确说过「我确认」
if [[ "$OLD_EXISTS" -eq 1 && "$PURGE" -eq 1 && "$PACKAGE_COUNT" -gt 0 && "$ASSUME_YES" -eq 0 ]]; then
    die "旧树里有 $PACKAGE_COUNT 个已装的包。--purge 会连它们一起删；确认无误请加 --yes。"
fi

# 不许 sudo 就没有下一步
command -v sudo >/dev/null 2>&1 || die "没有 sudo，装不了（安装根在 /home/$SHARED_USER 下，需要提权）。"
sudo -v || die "sudo 认证失败。"

if [[ "$ASSUME_YES" -ne 1 ]]; then
    mw_say "即将："
    if [[ "$OLD_EXISTS" -eq 1 ]]; then
        if [[ "$PURGE" -eq 1 ]]; then
            mw_say "  1) 删除 $BASE_DIR"
        else
            mw_say "  1) 把 $BASE_DIR 改名为 $BASE_DIR.old-<时间戳>（可回滚）"
        fi
    else
        mw_say "  1) 不需要清理（没有旧树）"
    fi
    mw_say "  2) 安装 Summerwave 1.x 到 $BASE_DIR"
    printf '继续？[y/N] '
    read -r answer
    case "$answer" in
        y|Y|yes|YES) ;;
        *) die "已取消，什么都没改。" ;;
    esac
fi

# -------------------- 2. 挪开旧树 --------------------

if [[ "$OLD_EXISTS" -eq 1 ]]; then
    if [[ "$PURGE" -eq 1 ]]; then
        sudo rm -rf "$BASE_DIR" || die "删不掉 $BASE_DIR"
        ok "旧树已删除"
    else
        BACKUP="$BASE_DIR.old-$(date +%Y%m%d%H%M%S)"
        sudo mv "$BASE_DIR" "$BACKUP" || die "改名失败（${BASE_DIR}）"
        ok "旧树已改名备份：$BACKUP"
        mw_say "  确认新装没问题后再删：sudo rm -rf $BACKUP"
    fi
fi

# -------------------- 3. 装 1.x --------------------

export SUMMERWAVE_API_DOMAIN="$MIRROR/sealane/HEAD"
export SUMMERWAVE_BOTTLE_DOMAIN="$MIRROR/bottle"
export SUMMERWAVE_DEPS_DOMAIN="$MIRROR/deps"
export SUMMERWAVE_CORE_DOMAIN="$MIRROR/core"
export SUMMERWAVE_PYTHON_DOMAIN="$MIRROR/python"
export MACWAVE_PIP_INDEX="$PIP_INDEX"

INSTALL_ARGS=()
if [[ "$UNATTENDED" -eq 1 ]]; then
    INSTALL_ARGS+=("--ci")
fi

mw_say ""
mw_say "========== 安装 =========="
if [[ -n "$INSTALLER" ]]; then
    install_source="$INSTALLER"
else
    install_source="$SCRIPT_DIR/install.sh"
fi

case "$install_source" in
    http://*|https://*)
        TMP_INSTALLER="$(mktemp "${TMPDIR:-/tmp}/summerwave-install.XXXXXX")"
        mw_say "下载安装器：$install_source"
        curl -fsSL "$install_source" -o "$TMP_INSTALLER" || die "安装器下载失败"
        install_source="$TMP_INSTALLER"
        ;;
    *)
        [[ -f "$install_source" ]] || die "找不到安装器：${install_source}（把它和本脚本放在同一目录，或用 --installer 指定）"
        ;;
esac

set -e
# shellcheck disable=SC2086  # INSTALL_ARGS 是有意展开的（可能为空数组）
/bin/bash "$install_source" ${INSTALL_ARGS[@]+"${INSTALL_ARGS[@]}"}
set +e

# -------------------- 4. 验一遍 --------------------

WAVE_BIN="$BASE_DIR/lib/wave"
mw_say ""
mw_say "========== 验证 =========="
if [[ -x "$WAVE_BIN" ]]; then
    ok "入口就位：$WAVE_BIN"
    "$WAVE_BIN" doctor
else
    die "入口不存在：${WAVE_BIN}（安装可能没完成，看上面的输出）"
fi

mw_say ""
mw_say "========== 还要你做两件事 =========="
mw_say "  1) 让 PATH 与镜像变量长期生效（把下面这块加进 ~/.bashrc，然后重开终端）："
mw_say ""
mw_say "     export PATH=\"$BASE_DIR:$BASE_DIR/bin:$BASE_DIR/lib:\$PATH\""
mw_say "     export SUMMERWAVE_API_DOMAIN=\"$MIRROR/sealane/HEAD\""
mw_say "     export SUMMERWAVE_BOTTLE_DOMAIN=\"$MIRROR/bottle\""
mw_say "     export SUMMERWAVE_DEPS_DOMAIN=\"$MIRROR/deps\""
mw_say "     export SUMMERWAVE_CORE_DOMAIN=\"$MIRROR/core\""
mw_say "     export SUMMERWAVE_PYTHON_DOMAIN=\"$MIRROR/python\""
mw_say "     export MACWAVE_PIP_INDEX=\"$PIP_INDEX\""
mw_say ""
mw_say "  2) 重新登录（或 newgrp ${SHARED_USER}）—— 你已被加进 '$SHARED_USER' 组，"
mw_say "     只有新会话里装包才不需要 sudo。"
mw_say ""
mw_say "  装机验证：wave doctor && wave install jq && jq --version"
