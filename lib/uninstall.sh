#!/bin/bash

# bash 3.2 (macOS)
# 本文件最近一次更新于：2026-12-23

# Summerwave Uninstaller
# 卸载 Summerwave 及清理环境配置

set -eE
set -u
set -o pipefail

# 环境变量的新旧名字（SUMMERWAVE_ / MACWAVE_ / LINUXWAVE_）：新的赢，旧的补齐。
# 与 config/envcompat.py、lib/install.sh 同一套规则 —— 这个脚本可能在 wave 之外
# 单独跑（用户 curl 下来执行），拿不到 Python 那份。
summerwave_alias_env() {
    local key base winner prefix name value
    while IFS= read -r key; do
        case "$key" in
            SUMMERWAVE_*) base="${key#SUMMERWAVE_}" ;;
            MACWAVE_*)    base="${key#MACWAVE_}" ;;
            LINUXWAVE_*)  base="${key#LINUXWAVE_}" ;;
            *) continue ;;
        esac
        [ -n "$base" ] || continue
        winner=""
        for prefix in SUMMERWAVE_ MACWAVE_ LINUXWAVE_; do
            value="$(printenv "${prefix}${base}" 2>/dev/null || true)"
            if [ -n "$value" ]; then winner="$value"; break; fi
        done
        [ -n "$winner" ] || continue
        for prefix in SUMMERWAVE_ MACWAVE_ LINUXWAVE_; do
            name="${prefix}${base}"
            value="$(printenv "$name" 2>/dev/null || true)"
            [ "$value" = "$winner" ] && continue
            export "$name=$winner"
        done
    done < <(env | sed 's/=.*//')
}
summerwave_alias_env

# 退出码要有语义
# 0 = 卸载完成（包括“本来就没装”）
# 1 = 用法错误（未知参数、没有终端可确认）
# 2 = 环境不满足（不是 macOS / Linux），或权限不足
# 3 = 部分失败（有明确清单写 stderr）

# -------------------- 测试根（隔离） --------------------
# MW_TEST_ROOT（SUMMERWAVE_TEST 或 SUMMERWAVE_TEST_ROOT；旧前缀经 summerwave_alias_env
# 补齐到 MACWAVE_TEST / MACWAVE_TEST_ROOT）指向一个目录时，把它当作 /：HOME 与所有
# 系统路径都挂到它下面，
# 整条链路都落在那个目录里，完全不碰真实系统。
# 没设置时 SYS_ROOT 为空，下面 "$SYS_ROOT/opt/..." 就还是 "/opt/..."，行为不变。

SYS_ROOT=""
MW_TEST_ROOT="${MACWAVE_TEST:-${MACWAVE_TEST_ROOT:-}}"
if [[ -n "$MW_TEST_ROOT" ]]; then
    _mw_root="$MW_TEST_ROOT"
    if [[ "$_mw_root" == "~"* ]]; then
        _mw_root="${HOME}${_mw_root#\~}"
    fi
    mkdir -p "$_mw_root"
    SYS_ROOT="$(cd "$_mw_root" && pwd)"
    export HOME="$SYS_ROOT${HOME}"
    mkdir -p "$HOME"
    echo "🌊 Test root: $SYS_ROOT"
fi

# 安装根写死，按内核分两处（与 install.sh、config/platforminfo.py 同一套规则）。
# 判的是内核不是 SYS_ROOT：测试根（MW_TEST_ROOT）把测试根当 /，两边都要跟着变。
# 未知平台：不猜安装根（install.sh 同样在平台守卫处报错退出），直接报错。
case "$(uname -s 2>/dev/null || true)" in
    Darwin) PREFIX="$SYS_ROOT/opt/macwave" ;;
    Linux)  PREFIX="$SYS_ROOT/home/linuxwave/.linuxwave" ;;
    *)
        echo "🌊 Error: Summerwave runs on macOS and Linux; this platform was not recognised." >&2
        echo "🌊 uname -s says: $(uname -s 2>/dev/null || echo unknown)" >&2
        echo "🌊 Nothing was deleted." >&2
        exit 2
        ;;
esac

# ==========================================
# 命令行参数（批量 / 脚本化卸载）
# ==========================================

CLI_FORCE=false
CLI_REMOVE_USER=false

usage() {
    cat <<'USAGE_EOF'
Summerwave uninstaller

Usage:
  uninstall.sh [options]

Options:
      --force         No confirmation prompt. Removes Summerwave and its
                      configuration.
      --remove-user   Accepted for compatibility with LinuxWave. Summerwave has no
                      dedicated account, so this does nothing.
      -h, --help      Show this help.

Without options the uninstaller asks once before deleting; it needs a terminal
for that, so use --force when there is none (CI, scripts).

Exit codes:
  0  Uninstalled (also when Summerwave was not installed).
  1  Usage error, or no terminal available to confirm on.
  2  Environment not satisfied (not macOS or Linux), or permission denied:
     sudo could not run.
  3  Partially removed; the items left behind are listed on stderr.

Running it straight from the repository (options go after '--'):
  /bin/bash -c "$(curl -fsSL <url>)" -- --force
USAGE_EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --force)
            CLI_FORCE=true
            ;;
        --remove-user)
            CLI_REMOVE_USER=true
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "🌊 Error: unknown option '$1'. Try --help." >&2
            exit 1
            ;;
    esac
    shift
done

# 用 `/bin/bash -c "$(curl ...)"` 运行时，第一个参数会变成脚本名（$0）：
#   /bin/bash -c "$(curl ...)" --force     ← --force 成了 $0，被静默丢掉
# 正确写法是加 `--`：它结束 bash 自身的选项，后面的参数才会传进脚本。
case "$0" in
    --) ;;              # 正确写法：`--` 之后的参数才轮到脚本
    -*)
        echo "🌊 Warning: '$0' was treated as the script name, not as an option." >&2
        echo "🌊 Put uninstaller options after '--', which ends bash's own options." >&2
        echo "🌊   /bin/bash -c \"\$(curl -fsSL <url>)\" -- $0" >&2
        ;;
esac

# 要删的只有一处：写死的安装根（见 config/platforminfo.py）。
# 没有配置文件可读，也没有别的候选目录。
PREFIXES=("$PREFIX")

if [[ "$CLI_REMOVE_USER" == "true" ]]; then
    echo "🌊 --remove-user: Summerwave has no dedicated account, nothing to remove."
fi

if [[ "$CLI_FORCE" == "true" ]]; then
    echo "🌊 --force: uninstalling without confirmation."
else
    echo -e "\033[1;31mYou are deleting Summerwave, are you sure? [Y/n]\033[0m"
    # 从 /dev/tty 读，且读不到就**中止**：
    # 删除是不可逆的，stdin 是 EOF（< /dev/null、CI、被别的命令吃掉输入）时
    # 绝不能默认当成「同意」。无人值守的场景请显式用 --force。
    # `2>/dev/null` 写在输入重定向之前：没有控制终端时打开 /dev/tty 会失败，
    # 重定向按从左到右处理，先屏蔽 stderr 才不会喷出那行原始报错。
    if ! read -n 1 -r 2>/dev/null < /dev/tty; then
        echo
        echo -e "\033[1;31m🌊 No terminal available to confirm on. Nothing was deleted.\033[0m" >&2
        echo "🌊 To uninstall non-interactively, run again with --force." >&2
        exit 1
    fi
    echo
    if [[ -n "$REPLY" && ! "$REPLY" =~ ^[Yy]$ ]]; then
        echo "🌊 Uninstall cancelled."
        exit 0
    fi
fi

# 逐个尝试删除所有可能的路径
#
# 只删「看起来确实是 Summerwave 安装」的目录。路径虽然写死，测试根与
# 环境仍可能让它指向别处，所以删之前照旧校验一遍：判据是 lib/wave.py，
# 只有安装树有它。判不出来就不删，并说清是哪一条挡住的。
skip_reason() {
    local dir="$1"
    if [[ -z "$dir" ]]; then
        echo "empty path"
    elif [[ "$dir" != /* ]]; then
        echo "not an absolute path"
    else
        case "$dir" in
            /|/usr|/usr/local|/opt|/etc|/bin|/sbin|/System|/Library)
                echo "a system directory" ;;
            "$HOME"|"$HOME"/)
                echo "your home directory" ;;
            *)
                [[ -f "$dir/lib/wave.py" ]] || echo "not a Summerwave install (no lib/wave.py)" ;;
        esac
    fi
}

# ==========================================
# 失败记账：删除要「尽量多删、最后汇总」
# ==========================================
#
# 任何一个目标删不掉，都不该让后面的目标失去机会 —— 但也不能因此假装成功：
# 没删掉的记进清单，收尾时按「2 = 权限不足 / 3 = 部分失败」退出，清单写 stderr。
# 直接在循环里裸放 `rm -rf` 时，`set -e` 会让第一次失败就此退出，退出码是 rm
# 自己的 1，配置目录与 rc 清理根本轮不到。
FAILURE_LIST=()
PERMISSION_FAILURES=0
OTHER_FAILURES=0

mw_remove() {
    # mw_remove <path> [sudo]
    # 失败不中断流程，只记账；返回值恒为 0，调用点不必判断。
    local target="$1" how="${2:-}" err=""

    if [[ "$how" == "sudo" ]]; then
        echo "🌊 Removing $target (with sudo)..."
        # 只收 rm 的 stderr，sudo 的密码提示走 /dev/tty，交互不受影响。
        if LC_ALL=C sudo rm -rf -- "$target" 2>&1; then
            return 0
        fi
        # 走到这里基本都是提权失败（拿不到密码、没有终端、sudo 不可用）。
        PERMISSION_FAILURES=$((PERMISSION_FAILURES + 1))
        FAILURE_LIST+=("$target (sudo failed)")
        echo -e "\033[1;31m🌊 Error: could not remove $target (sudo failed).\033[0m" >&2
        echo "🌊   Run this in a terminal with a password available: sudo rm -rf $target" >&2
        return 0
    fi

    echo "🌊 Removing $target..."
    # 错误文本收进变量再判断：权限问题与其它失败要给不同的退出码与下一步，
    # 而判断必须落在 C locale 的英文报错上，否则换个语言就认不出来。
    if ! err="$(LC_ALL=C rm -rf -- "$target" 2>&1)"; then
        case "$err" in
            *"Permission denied"*|*"Operation not permitted"*)
                PERMISSION_FAILURES=$((PERMISSION_FAILURES + 1))
                FAILURE_LIST+=("$target (permission denied)")
                echo -e "\033[1;31m🌊 Error: permission denied while removing $target.\033[0m" >&2
                echo "🌊   Remove it yourself with: sudo rm -rf $target" >&2
                ;;
            *)
                OTHER_FAILURES=$((OTHER_FAILURES + 1))
                FAILURE_LIST+=("$target (could not be removed)")
                echo -e "\033[1;31m🌊 Error: could not remove $target.\033[0m" >&2
                echo "🌊   $err" >&2
                echo "🌊   Remove it yourself with: sudo rm -rf $target" >&2
                ;;
        esac
    fi
    return 0
}

for DIR in "${PREFIXES[@]}"; do
    if [ ! -d "$DIR" ]; then
        continue
    fi
    REASON="$(skip_reason "$DIR")"
    if [[ -n "$REASON" ]]; then
        echo -e "\033[33m🌊 Skipping $DIR: $REASON.\033[0m" >&2
        echo "🌊 Nothing was deleted there. If you are sure, remove it yourself." >&2
        continue
    fi
    # 如果是系统级目录，需要 sudo
    if [[ "$DIR" == "$HOME" || "$DIR" == "$HOME"/* ]]; then
        mw_remove "$DIR"
    else
        mw_remove "$DIR" sudo
    fi
done

# 清理 PATH 配置。要处理四种写法：
#   1. MacWave 4.2.x 及更早：`# MacWave` 注释行 + 紧随其后的 export PATH
#   2. 更早的版本：只有一行 export PATH，没有注释行
#   3. MacWave 4.3 起推荐给 POSIX shell 的：`eval "$(.../lib/wave shellenv)"`
#   4. MacWave 4.3 起推荐给 csh / tcsh 的：`if ( "$PATH" !~ *".../lib"* ) setenv PATH ...`
#
# 判据只有一条：**这一行必须指向本机 Summerwave 安装目录**。别人的配置一句都不动 ——
# 以前的 sed 兜底是 `/export PATH=".*macwave\//d`，任何含「macwave/」的行都会删，
# 连 `/opt/macwave-other` 和用户自己写的注释都算在内。
#
# 用纯 bash 实现而不是 python3：卸载时自带解释器刚被删掉，PATH 上可能已经没有
# python3 了 —— 那时再靠 Python 过滤，要么整段失败、要么退回子串匹配的老路。
# 一份实现同时管「正常」与「兜底」两种情况，不会两边漂移。

# 参与匹配的目录 = 写死的安装根。
RC_DIRS=()
mw_add_rc_dir() {
    local dir="$1" existing
    [[ -n "$dir" ]] || return 0
    for existing in ${RC_DIRS[@]+"${RC_DIRS[@]}"}; do
        [[ "$existing" == "$dir" ]] && return 0
    done
    RC_DIRS+=("$dir")
}

for _rc_dir in ${PREFIXES[@]+"${PREFIXES[@]}"}; do
    mw_add_rc_dir "$_rc_dir"
done

# 这一行是否提到了某个本机安装目录。家目录下的安装目录在 rc 里可能写成
# `~` 或 `$HOME`（install.sh 打印的就是这两种）；含空格时还会带一层引号。
mw_line_refs_install() {
    local line="$1" dir rel
    for dir in ${RC_DIRS[@]+"${RC_DIRS[@]}"}; do
        case "$line" in
            *"$dir"/*) return 0 ;;
        esac
        if [[ "$dir" == "$HOME"/* ]]; then
            rel="${dir#"$HOME"/}"
            case "$line" in
                *"~/$rel"/*|*'$HOME'/"$rel"/*) return 0 ;;
                *"~/\"$rel\""/*|*'$HOME'/"\"$rel\""/*) return 0 ;;
            esac
        fi
    done
    return 1
}

mw_line_is_ours() {
    local line="$1" ltrim
    # 旧版标记行：整行相等才算。子串匹配会误删用户自己的 `# MacWave mirror`。
    # 这里的 MacWave 是**旧安装写进 ~/.bashrc 的字面量**，不能跟着品牌改 ——
    # 改了它就再也清不掉旧机器上那行。
    [[ "$line" == "# MacWave" ]] && return 0
    # 注释行一律不动（除非上面那条整行相等的标记行）。
    ltrim="${line#"${line%%[![:space:]]*}"}"
    case "$ltrim" in
        \#*) return 1 ;;
    esac
    # 其余的判据是「像不像我们给的 PATH 条目」+「指不指向本机安装目录」。
    mw_line_refs_install "$line" || return 1
    case "$line" in
        *export[[:space:]]PATH=*) return 0 ;;
        *setenv[[:space:]]PATH*) return 0 ;;
        *lib/wave*shellenv*) return 0 ;;
    esac
    return 1
}

mw_clean_rc() {
    local rc="$1" tmp line changed=0
    [[ -f "$rc" ]] || return 0
    # 临时文件放在 rc 同目录：跨文件系统 rename 会失败，而同目录又是同一权限。
    tmp="$rc.macwave.$$"
    if ! : > "$tmp" 2>/dev/null; then
        echo "🌊 Warning: cannot write next to $rc; its PATH entries were left in place." >&2
        return 0
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        if mw_line_is_ours "$line"; then
            changed=1
            continue
        fi
        printf '%s\n' "$line" >> "$tmp"
    done < "$rc"
    if [[ "$changed" -eq 0 ]]; then
        rm -f "$tmp"
        return 0
    fi
    # rc 常是指向 dotfiles 仓库的符号链接：写临时文件再 `cat >` 回写，
    # 不能用 mv 或 sed -i —— 那会把链接换成普通文件，链接就断了。
    if cat "$tmp" > "$rc" 2>/dev/null; then
        echo "🌊 Removed Summerwave PATH entries from $rc"
    else
        echo "🌊 Warning: could not update $rc; its PATH entries were left in place." >&2
    fi
    rm -f "$tmp"
    return 0
}

for RC_FILE in "$HOME/.zshrc" "$HOME/.zprofile" \
               "$HOME/.bashrc" "$HOME/.bash_profile" "$HOME/.bash_login" \
               "$HOME/.profile" \
               "$HOME/.tcshrc" "$HOME/.cshrc" "$HOME/.login"; do
    mw_clean_rc "$RC_FILE"
done

# .pkg 装法不写任何 rc 文件：它把路径放在 /etc/paths.d 与 /etc/manpaths.d
# （macOS 自己的机制，path_helper 读）。这两个也要清 —— 否则卸载之后
# PATH 上还留着一个空目录，而 `man wave` 会报 "No manual entry"。
# 系统目录（属于 root），所以走 mw_remove 的 sudo 分支；失败会记进 FAILURE_LIST。
for SYS_PATH_FILE in "$SYS_ROOT/etc/paths.d/summerwave" \
                     "$SYS_ROOT/etc/manpaths.d/summerwave"; do
    [[ -f "$SYS_PATH_FILE" ]] || continue
    mw_remove "$SYS_PATH_FILE" sudo
done

echo ""
if [[ ${#FAILURE_LIST[@]} -eq 0 ]]; then
    echo "🌊 Summerwave has been uninstalled."
    echo "🌊 Please restart your terminal to apply changes."
else
    echo -e "\033[1;31m🌊 Summerwave is only partially removed.\033[0m" >&2
    echo "🌊 The following items could not be removed:" >&2
    for _item in "${FAILURE_LIST[@]}"; do
        echo "🌊   $_item" >&2
    done
    echo "🌊 Everything else was removed. Restart your terminal to apply the PATH change." >&2
    echo "🌊 Fix the cause above, then run the uninstaller again." >&2
fi

# ========== 删除自身脚本 ==========
# 只有「脚本确实来自一个文件」时才有自己可删。用文档推荐的
# `/bin/bash -c "$(curl ...)"` 运行时，$0 是解释器路径（无参数）或 `--`（带参数），
# 直接 rm 会把 /bin/bash 删掉，所以这里逐条排除后再按内容确认一次。
if [[ -f "$0" && "$0" != "$BASH" && "$0" != --* ]] \
   && grep -q "Summerwave Uninstaller" "$0" 2>/dev/null; then
    # 删自己失败不影响「有没有卸干净」，不能让它盖掉下面的退出码。
    rm -f "$0" || true
fi

# 0 = 卸载完成（包括「本来就没装」）；2 = 权限不足；3 = 部分失败（清单已在上面）。
# 3 优先于 2：一旦有非权限类失败，光提权也解决不了，用户需要看完整清单。
if [[ "$OTHER_FAILURES" -gt 0 ]]; then
    exit 3
fi
if [[ "$PERMISSION_FAILURES" -gt 0 ]]; then
    exit 2
fi
exit 0
