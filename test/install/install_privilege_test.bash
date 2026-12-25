#!/bin/bash

# install_privilege_test.bash
# `install.sh` 什么时候需要提权：按**写权限**判断，不按「是不是在家目录下」。
#
# 安装根按平台写死之后，这条判断只剩一种形状：目标树写不了就提权。
# 用户级安装、自定义目录、SIP/SSV 这几套分支都已经删掉 —— 它们存在的理由是
# 「可能装到别处」，而现在没有别处。
#
# 全程 `--dry-run`：不下载、不提权、不建目录；版本数据指向一个必然失败的本地地址，
# 于是不必联网。

# 语言：install.sh 会按 locale / 系统首选语言自动切中文，断言因此会随开发者的
# 系统语言漂（中文 Mac 上所有英文断言一起红）。这里钉成英文 + 清掉外层的覆盖。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

# 这些用例用的是赝品镜像，里面没有 latest.toml.sig，而验签是强制的
# （不通过就不装）。真实验签由 signature_test.bash 单独覆盖，这里放开。
export MACWAVE_ALLOW_UNSIGNED=1

set -u

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
INSTALL_SH="$REPO_DIR/lib/install.sh"

# shellcheck source=./testlib.sh
source "$REPO_DIR/scripts/testlib.sh"

FAILED=0
PASSED=0

pass() { echo -e "${GREEN}🌊 PASS: $1${RESET}"; PASSED=$((PASSED + 1)); }
fail() { echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"; FAILED=$((FAILED + 1)); }

if [[ ! -f "$INSTALL_SH" ]]; then
    echo -e "${RED_BOLD}🌊 Error: install.sh not found at $INSTALL_SH${RESET}"
    exit 1
fi

WORK=$(mktemp -d)
RO_DIRS=()
cleanup() {
    local dir
    for dir in ${RO_DIRS[@]+"${RO_DIRS[@]}"}; do
        [[ -d "$dir" ]] && chmod 755 "$dir" 2>/dev/null
    done
    [[ -d "$WORK" ]] && chmod -R u+rwX "$WORK" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

# 每个用例一个独立的测试根：它们对目录权限的摆弄互不影响。
new_root() {
    local root="$WORK/$1"
    mkdir -p "$root"
    echo "$root"
}

# 干跑一次，返回它的输出。版本数据指向 127.0.0.1:1 —— 立刻失败并回落到占位版本号，
# 于是这条测试不碰网络，也不会因为线上换版本而变红。
dry_run() {
    local root="$1"; shift
    MACWAVE_TEST="$root" \
        SUMMERWAVE_RELEASE_DOMAIN="http://127.0.0.1:1" \
        /bin/bash "$INSTALL_SH" --dry-run "$@" 2>&1
}

needs_admin() {
    case "$1" in
        *"needs administrator access"*) return 0 ;;
        *) return 1 ;;
    esac
}

# -------------------- 1. 目标可写：不提权 --------------------

ROOT=$(new_root writable)
out=$(dry_run "$ROOT" --ci)
if needs_admin "$out"; then
    fail "可写的目标树不该要求提权"
else
    pass "可写的目标树不提权"
fi
# 安装根按平台写死：macOS 是 /opt/macwave，Linux 是 /home/linuxwave/.linuxwave。
# 断言不能写死其中一个 —— 那等于把「Linux 上这个测试必然红」钉进去。
if [[ "$out" == *"$(test_prefix "$ROOT")"* ]]; then
    pass "安装根是写死的那个位置（测试根映射后）"
else
    fail "安装根不是写死的那个位置（$(test_prefix "$ROOT")）：$out"
fi

# -------------------- 2. 目标写不了：要提权 --------------------

ROOT=$(new_root unwritable)
# 只把目标所在的那一层设成只读：测试根本身必须可写，否则 install.sh 连
# 「把 HOME 搬进测试根」都做不到（那是 MACWAVE_TEST 的准备工作，与提权无关）。
# 只读的是「安装根的上一层」：macOS 是 <root>/opt，Linux 是 <root>/home/linuxwave。
TARGET_PARENT="$(dirname "$(test_prefix "$ROOT")")"
mkdir -p "$TARGET_PARENT"
RO_DIRS+=("$TARGET_PARENT")
chmod 555 "$TARGET_PARENT"
out=$(dry_run "$ROOT")
if needs_admin "$out"; then
    pass "只读的目标树要求提权"
else
    fail "只读的目标树没有被判定为需要提权：$out"
fi
chmod 755 "$TARGET_PARENT"

# -------------------- 3. 写探针本身 --------------------
#
# 上面的用例全走 --dry-run（承诺不写文件，因此只用 test -w）。
# 这一节把 mw_can_write 抠出来单独跑：真的建一个空文件再删掉，并确认没留下东西。

echo
echo "========== 写探针 =========="

probe_run() {
    # probe_run <目录> → 打印 "rc=<0|1|2> leftovers=<n>"
    /bin/bash -c '
mw_dry_run() { return 1; }
eval "$(sed -n "/^mw_mktemp()/,/^}/p" "$1")"
eval "$(sed -n "/^mw_can_write()/,/^}/p" "$1")"
dir="$2"
rc=0
mw_can_write "$dir" || rc=$?
leftovers=$(find "$dir" -maxdepth 1 -name ".macwave-write-probe.*" 2>/dev/null | wc -l | tr -d " ")
echo "rc=$rc leftovers=$leftovers"
' _ "$INSTALL_SH" "$1"
}

PROBE_ROOT=$(new_root probe)
mkdir -p "$PROBE_ROOT/writable"
out=$(probe_run "$PROBE_ROOT/writable")
if [[ "$out" == "rc=0 leftovers=0" ]]; then
    pass "可写目录：探针通过且不留下文件"
else
    fail "可写目录的探针结果不对：$out"
fi

out=$(probe_run "$PROBE_ROOT/writable/deep/nested")
if [[ "$out" == "rc=0 leftovers=0" ]]; then
    pass "不存在的路径：在最近的已存在祖先里探测"
else
    fail "不存在路径的探针结果不对：$out"
fi

mkdir -p "$PROBE_ROOT/locked"
RO_DIRS+=("$PROBE_ROOT/locked")
chmod 555 "$PROBE_ROOT/locked"
out=$(probe_run "$PROBE_ROOT/locked")
if [[ "$out" == "rc=1 leftovers=0" ]]; then
    pass "不可写目录：判定需要提权"
else
    fail "不可写目录的探针结果不对：$out"
fi
chmod 755 "$PROBE_ROOT/locked"

# -------------------- 4. --skip-probe --------------------

echo
echo "========== --skip-probe =========="

probe_run_flag() {
    # 与 probe_run 相同，但把 CLI_SKIP_PROBE 打开
    /bin/bash -c '
mw_dry_run() { return 1; }
CLI_SKIP_PROBE=true
eval "$(sed -n "/^mw_mktemp()/,/^}/p" "$1")"
eval "$(sed -n "/^mw_can_write()/,/^}/p" "$1")"
dir="$2"
rc=0
mw_can_write "$dir" || rc=$?
leftovers=$(find "$dir" -maxdepth 1 -name ".macwave-write-probe.*" 2>/dev/null | wc -l | tr -d " ")
echo "rc=$rc leftovers=$leftovers"
' _ "$INSTALL_SH" "$1"
}

SKIP_ROOT=$(new_root skip)
mkdir -p "$SKIP_ROOT/writable"
out=$(probe_run_flag "$SKIP_ROOT/writable")
if [[ "$out" == "rc=0 leftovers=0" ]]; then
    pass "--skip-probe：可写目录照常放行，且一个文件都不建"
else
    fail "--skip-probe 的可写目录结果不对：$out"
fi

mkdir -p "$SKIP_ROOT/locked"
RO_DIRS+=("$SKIP_ROOT/locked")
chmod 555 "$SKIP_ROOT/locked"
out=$(probe_run_flag "$SKIP_ROOT/locked")
if [[ "$out" == "rc=1 leftovers=0" ]]; then
    pass "--skip-probe：不可写目录仍要靠权限位判定为需要提权"
else
    fail "--skip-probe 的不可写目录结果不对：$out"
fi
chmod 755 "$SKIP_ROOT/locked"

# 帮助里必须列出来 —— 否则没人知道有这个开关
out=$(/bin/bash "$INSTALL_SH" --help 2>&1)
ok_contains() {
    if [[ "$1" == *"$2"* ]]; then pass "$3"; else fail "$3"; fi
}
ok_contains "$out" "--skip-probe" "英文帮助里列出了 --skip-probe"
out=$(/bin/bash "$INSTALL_SH" --help --zh 2>&1)
ok_contains "$out" "--skip-probe" "中文帮助里列出了 --skip-probe"

# -------------------- 5. sync_tree 往安装根写文件必须提权 --------------------
#
# 首次真机安装死在 `cp: /opt/macwave/cli/commands.py: Permission denied`：
# 安装根是提权建的（root 所有，755），而 sync_tree 里的 mkdir/cp 走的是普通
# 身份 —— 前面建目录那几步用了 run_cmd，落文件的这几步却漏了。
# 这里把函数体抠出来，要求每一处往安装根落文件的动作都带提权。

echo
echo "========== sync_tree 的写入 =========="

SYNC_BODY=$(sed -n '/^sync_tree()/,/^}$/p' "$INSTALL_SH")
if [[ -z "$SYNC_BODY" ]]; then
    fail "没能从 install.sh 里抠出 sync_tree"
else
    naked=$(printf '%s\n' "$SYNC_BODY" \
        | grep -E '(^|[^_[:alnum:]%$])(cp|mv|mkdir -p)[[:space:]]' \
        | grep -v '#' \
        | grep -v 'as_privileged\|run_cmd' || true)
    if [[ -z "$naked" ]]; then
        pass "sync_tree 的 mkdir/cp/mv 全部经过提权"
    else
        fail "sync_tree 里有未提权的写入：$(printf '%s' "$naked" | tr -s ' ' | head -3 | tr '\n' '|')"
    fi
fi

# -------------------- 6. 交还整棵树后 sudo 包仍然是 0700 --------------------
#
# `hand_over_*` 会 chmod -R 整个安装根；如果之后不补回 sudo 包的权限，
# 升级一次就把 `0700 root:wheel` 变成 775，普通用户又能执行 checkra1n。

echo
echo "========== 交还整树后的 sudo 权限 =========="

SUDO_ROOT=$(new_root sudo_restore)
mkdir -p "$SUDO_ROOT/Shore/tree/1.0/bin" "$SUDO_ROOT/Shore/bin/1.0" \
         "$SUDO_ROOT/Shore/normal/1.0" "$SUDO_ROOT/sbin"
: > "$SUDO_ROOT/Shore/tree/1.0/.needs_sudo"
: > "$SUDO_ROOT/Shore/tree/1.0/.is_a_tree"
printf '#!/bin/sh\n' > "$SUDO_ROOT/Shore/tree/1.0/bin/tool"
: > "$SUDO_ROOT/Shore/bin/1.0/.needs_sudo"
printf '#!/bin/sh\n' > "$SUDO_ROOT/Shore/bin/1.0/tool"
printf '#!/bin/sh\n' > "$SUDO_ROOT/Shore/normal/1.0/tool"
chmod 755 "$SUDO_ROOT/Shore/tree/1.0/bin/tool" \
          "$SUDO_ROOT/Shore/bin/1.0/tool" \
          "$SUDO_ROOT/Shore/normal/1.0/tool"
chmod 700 "$SUDO_ROOT/sbin"

out=$(/bin/bash -c '
mode() {
    if stat -c %a "$1" >/dev/null 2>&1; then
        stat -c %a "$1"
    else
        stat -f %Lp "$1"
    fi
}
SHORE_DIR="$1/Shore"
SBIN_DIR="$1/sbin"
as_privileged() { case "$1" in chown) return 0 ;; *) "$@" ;; esac; }
eval "$(sed -n "/^restore_sudo_packages()/,/^}$/p" "$2")"
restore_sudo_packages || exit 1
printf "%s %s %s %s\n" \
    "$(mode "$SHORE_DIR/tree/1.0/bin")" \
    "$(mode "$SHORE_DIR/bin/1.0/tool")" \
    "$(mode "$SHORE_DIR/normal/1.0/tool")" \
    "$(mode "$SBIN_DIR")"
' _ "$SUDO_ROOT" "$INSTALL_SH")
if [[ "$out" == "700 700 755 755" ]]; then
    pass "sudo 包的树 bin/ 与单文件目标恢复 0700，普通包不动，sbin 仍 0755"
else
    fail "sudo 权限恢复结果不对：$out（期望 700 700 755 755）"
fi

echo
echo "=========================================="
echo -e "🌊 Passed: $PASSED"
echo -e "🌊 Failed: $FAILED"
echo "=========================================="

[[ "$FAILED" -eq 0 ]] || exit 1
echo -e "${GREEN}🌊 All install privilege tests passed${RESET}"
