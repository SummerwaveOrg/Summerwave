#!/usr/bin/env python3

# shellenv.py
# `wave shellenv` —— 打印把 Summerwave 放进 PATH 的 shell 代码，供 eval 使用。
#
#   eval "$(/opt/macwave/bin/wave shellenv)"   # macOS
#   eval "$(/home/linuxwave/.linuxwave/bin/wave shellenv)"   # Linux
#
# 为什么是命令而不是安装器直接改 rc 文件：
#   - 写进别人的 ~/.zshrc 相当于替用户做了决定，删掉时又得靠字符串匹配去猜 ——
#     猜错就是删掉别人的行（`# Summerwave mirror` 这种注释就曾被误伤）。
#   - Homebrew / MacPorts 都是这个形状：一行 eval 归用户自己管，升级、换目录、
#     卸载都不用去动别人的文件。
#
# 输出只有 shell 语句，不含任何提示语：它会被 eval 执行，多一个字都是错的。
# 语言无关，中英文用户看到的是同一份。
#
# 与 lib/wave 启动器里的同名快速路径必须**逐字一致**（test/cli/shellenv_test.bash 比对）：
# 那一份在 shell 层回答，不启动 Python —— 这一行每次开终端都要跑，实测 Python
# 那条路要 160ms，shell 这条 2ms。

import sys
from pathlib import Path

from configpaths import load_prefix


# 路径里出现这些字符时无法安全嵌进双引号：宁可报错，也不要输出一段会把
# 用户的 PATH 弄坏的 shell 代码。
UNSAFE = set('"$`\\\n\r')


def render(prefix: Path) -> str:
    # PATH 里只需要 bin（命令链接，含 bin/wave -> ../lib/wave）和 sbin（root 命令）。
    # lib/ 不放 PATH：它只放代码与启动器，不是给用户敲的命令目录。
    dirs = [prefix / "bin", prefix / "sbin"]

    for path in dirs:
        bad = UNSAFE & set(str(path))
        if bad:
            raise ValueError(
                f"install path contains {''.join(sorted(bad))!r}, which cannot be "
                f"embedded in a shell string: {path}"
            )

    bin_dir = dirs[0]
    sbin_dir = dirs[1]
    man_dir = prefix / "man"

    # 每个目录单独判断，不能用一个 case 同时守 bin 和 sbin：旧 PATH 里已经有
    # bin、只缺 sbin 时，整段跳过会让 sbin 永远进不来。
    # 仍然保证重复 eval 不堆叠：两个目录都在时什么都不输出。
    #
    # MANPATH 跟着一起发：man 页装在 <prefix>/man/man1，不在系统的搜索路径里。
    # 不发这一句，安装完 `man wave` 只会得到 "No manual entry for wave" —— 手册
    # 装了等于没装。守卫同样按「这个目录已经在 MANPATH 里」来判断。
    return (
        f'_mw_add=""\n'
        f'case ":$PATH:" in\n'
        f'  *":{bin_dir}:"*) ;;\n'
        f'  *) _mw_add="{bin_dir}" ;;\n'
        f'esac\n'
        f'case ":$PATH:" in\n'
        f'  *":{sbin_dir}:"*) ;;\n'
        f'  *) _mw_add="${{_mw_add:+$_mw_add:}}{sbin_dir}" ;;\n'
        f'esac\n'
        f'if [ -n "$_mw_add" ]; then export PATH="$_mw_add${{PATH:+:$PATH}}"; fi\n'
        f'unset _mw_add\n'
        f'case ":${{MANPATH:-}}:" in\n'
        f'  *":{man_dir}:"*) ;;\n'
        f'  *) export MANPATH="{man_dir}${{MANPATH:+:$MANPATH}}" ;;\n'
        f'esac\n'
    )


def handle_shellenv():
    try:
        sys.stdout.write(render(load_prefix()))
    except ValueError as exc:
        sys.stderr.write(f"🌊 Error: {exc}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(handle_shellenv())
