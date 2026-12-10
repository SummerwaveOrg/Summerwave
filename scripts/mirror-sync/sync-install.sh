#!/bin/bash
# 在服务器上安装镜像同步：每天 03:23 跑一次 mirror-sync.sh
#
# 时间排在巡检（04:17）之前：同步完再体检，体检看到的就是同步后的状态。
set -uo pipefail
DIR=${DIR:-/root/mirror-sync}
# 权限在 rsync 之后可能被覆盖成 644，这里每次都兜底
chmod +x "$DIR"/*.sh 2>/dev/null || true

# 保留策略要写进 cron 行才算“生效”——手改 crontab 后重跑本脚本会被覆盖掉，
# 所以这里把已有的 KEEP_VERSIONS 读回来，没显式给参数就沿用。
KEEP_VERSIONS=""
while (( $# )); do
    case $1 in
        --keep-versions)   KEEP_VERSIONS=${2:-}; shift 2 ;;
        --keep-versions=*) KEEP_VERSIONS=${1#*=}; shift ;;
        *) echo "未知参数：$1" >&2; exit 2 ;;
    esac
done
if [[ -z $KEEP_VERSIONS ]]; then
    KEEP_VERSIONS=$(crontab -l 2>/dev/null | grep "$DIR/sync-run.sh" \
        | sed -n 's/.*KEEP_VERSIONS=\([0-9][0-9]*\).*/\1/p' | head -1)
fi
KEEP_VERSIONS=${KEEP_VERSIONS:-0}
if ! [[ $KEEP_VERSIONS =~ ^[0-9]+$ ]]; then
    echo "❌ 保留数量必须是整数（0 = 不剪）：$KEEP_VERSIONS" >&2; exit 2
fi

if ! /bin/bash -n "$DIR/mirror-sync.sh"; then
    echo "❌ mirror-sync.sh 语法有问题，不安装"; exit 1
fi

CRON_LINE="23 3 * * * KEEP_VERSIONS=$KEEP_VERSIONS bash $DIR/sync-run.sh >/dev/null 2>&1"
CUR=$(crontab -l 2>/dev/null | grep -v "$DIR/sync-run.sh" || true)
{ [[ -n "$CUR" ]] && printf '%s\n' "$CUR"; printf '%s\n' "$CRON_LINE"; } | crontab -
echo "✅ cron 已安装："
crontab -l | grep "$DIR/sync-run.sh" | sed 's/^/   /'

echo
echo "首次执行一次（只同步 git 树与清单，不碰产物）…"
/bin/bash "$DIR/sync-run.sh" --no-payloads
rc=$?
echo
if (( rc == 0 )); then
    echo "✅ 首次同步通过"
else
    echo "❌ 首次同步失败（退出码 ${rc}），详见 $DIR/last-run.log"
fi

echo
echo "查看方式："
echo "  tail -5  $DIR/history.log      最近几次的结论"
echo "  cat      $DIR/last-run.log     本次完整输出"
echo "  ls       $DIR/ALERT            存在=当前有故障"
echo
echo "cron 是每天 03:23 的**全量**同步（含产物与解释器压缩包）。"
if (( KEEP_VERSIONS > 0 )); then
    echo "保留策略：每个包每个平台只留最新 ${KEEP_VERSIONS} 个版本的产物（剪掉的版本仍列在清单里，"
    echo "          客户端取不到产物时会询问是否回退上游）。改策略重跑："
    echo "          /bin/bash $DIR/sync-install.sh --keep-versions N"
else
    echo "保留策略：不剪（KEEP_VERSIONS=0）。要开：/bin/bash $DIR/sync-install.sh --keep-versions 3"
fi
echo "已存在的文件不联网、直接按 sha256 跳过，所以日常开销很小。"
echo "这次试跑带 --no-payloads，只验 git 树这条链路；产物交给今晚的 cron。"
exit "$rc"
