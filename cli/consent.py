#!/usr/bin/env python3

# consent.py
# 非交互环境下「用户已经同意了吗」的唯一答案。
#
# 装东西时有三处会问人：min_os 声明高于本机、`--skip-ssl` 的安全询问、`-X`
# 要删旧版本。以前三处对「问不了」的处理各不相同 —— 一处拒绝、一处当成同意、
# 一处全删。同一个处境（没有终端）给出三种答案，脚本与图形界面就无从预期。
#
# 现在只有一条规则：
#
#   · 显式说了 `-y / --yes` → 三处都按「同意」处理；
#   · 问不到人（`-s`、`--json-progress`、没有 tty）又没有 `--yes` → 三处都按
#     「拒绝」处理，并且**往安全的方向拒绝**（不装、不跳校验、不删旧版本）。
#
# 第二条与 `-X` 的老行为相反（以前静默模式下直接全删）。理由：`-X` 表达的是
# 「删旧版本」，不是「我确认要删这三个具体版本」；而静默模式下的删除是不可撤销的。
# 依赖「静默 + 自动全删」的脚本加一个 `--yes` 即可恢复。

import silent
import progressjson

# 两个方向的事先表态，都由 cli/common.py 解析、lib/wave.py 在分发前设好。
#   --yes  所有询问答「是」，不提问（脚本与图形界面用）
#   --no   所有询问答「不」，不提问（脚本要「一定不许降级」时用）
# 两者互斥，同时在命令行里出现由 common.parse() 报错。
_ASSUMED = False
_REFUSED = False


def configure(value, refuse=False):
    """主程序在分发前调用一次；handler 内部不再各自解析命令行。"""
    global _ASSUMED, _REFUSED
    _ASSUMED = bool(value)
    _REFUSED = bool(refuse)


def assumed():
    """用户是否用 `-y / --yes` 事先同意了所有询问。"""
    return _ASSUMED


def refused():
    """用户是否用 `--no` 事先拒绝了所有询问。

    与「问不到人」的区别：那是**没有答复**，这是**明确说不**。两者在实现上都
    落到「不装 / 不降级」，但消息不同 —— 前者要提示加 `--yes`，后者不该再劝。
    """
    return _REFUSED


def can_ask():
    """这一轮到底有没有可能问到人。

    `-s` 时输出已经指向 /dev/null，`--json-progress` 时终端被事件流占着，
    两者都不能指望读到一个答复 —— 所以它们与「没有 tty」是同一件事。
    """
    return not (silent.is_silent() or progressjson.enabled())


def yes_flag_spellings():
    """报错里给用户照抄的写法。只有一处，免得各消息里写法走散。"""
    return "-y / --yes"
