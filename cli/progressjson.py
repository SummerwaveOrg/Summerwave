#!/usr/bin/env python3

# progressjson.py
# `--json-progress`：把 install / upgrade / reinstall 的过程写成 NDJSON 事件流。
#
# 用途只有一个 —— 让图形界面（WaveUI）和别的程序能跟着过程走，而不是解析
# emoji 文本。人读的终端输出不受影响：不给这个旗标时本模块完全不起作用。
#
# 输出契约（一行一个 JSON 对象，stdout）：
#
#   {"event":"plan","steps":["download","verify and install",...]}
#   {"event":"step","name":"download","status":"start"}
#   {"event":"progress","step":"download","done":1048576,"total":2826544,"percent":37}
#   {"event":"package","name":"jq","status":"start"|"ok"|"failed"}
#   {"event":"done","package":"jq","version":"1.8.2","bin":"jq","linked":true}
#   {"event":"error","message":"...","hint":["..."]}
#
# 三条约定：
#
#   1. **stdout 上只有 NDJSON。** 人读的输出在开启时整体丢弃（fd 层指向
#      /dev/null），否则「混进一行 🌊 Linked ...」就足以让解析器失败。事件本身
#      写在开启时 dup 出来的私有 fd 上，所以不受这次重定向影响。
#   2. **stderr 不动。** 意外的 traceback 仍然落在 stderr，调用方可以直接显示，
#      不必假装它是结构化事件。
#   3. **退出码仍是结论。** 最后一个事件之后进程退出；`error` 事件不替代退出码。
#
# 与 --raw / -s 的关系：三个都只是「换呈现」，不改变安装行为。同时给时
# --json-progress 优先 —— 它是最窄的一种输出（只有 JSON），其余两种的产物
# 都会被它盖掉。

import json
import os
import sys


_enabled = False
_sink = None


def enabled():
    return _enabled


def enable():
    """打开事件流：保存真正的 stdout，再把 fd 1 指到 /dev/null。"""
    global _enabled, _sink
    if _enabled:
        return
    # dup 出来的 fd 指向原来的终端/管道。之后 fd 1 被重定向，但这一份不受影响。
    saved_fd = os.dup(1)
    _sink = os.fdopen(saved_fd, "w", buffering=1)
    sys.stdout.flush()
    devnull = os.open(os.devnull, os.O_WRONLY)
    os.dup2(devnull, 1)
    os.close(devnull)
    _enabled = True


def event(kind, **fields):
    """写一个事件；未开启时什么也不做（调用点因此不需要到处加 if）。"""
    if not _enabled or _sink is None:
        return
    payload = {"event": kind}
    for key, value in fields.items():
        if value is not None:
            payload[key] = value
    try:
        _sink.write(json.dumps(payload, ensure_ascii=False) + "\n")
        _sink.flush()
    except (OSError, ValueError):
        # 读端已经关掉（GUI 被强杀）不该让安装因此失败。
        pass


def plan(steps):
    event("plan", steps=list(steps))


def step(name, status="start"):
    event("step", name=name, status=status)


def progress(name, done, total):
    percent = None
    if total:
        percent = min(100, done * 100 // total)
    event("progress", step=name, done=done, total=total or None, percent=percent)


def package(name, status):
    event("package", name=name, status=status)


def done(package_name, version, bin_name=None, linked=None):
    event("done", package=package_name, version=version, bin=bin_name, linked=linked)


def error(message, hint=None, extra=None, code=None):
    # code 是机器可读的失败分类（lib/errorcode.py）。GUI 按它分支，不匹配文案 ——
    # 文案会跟着翻译与措辞改动，码只加不改。
    if isinstance(hint, (list, tuple)):
        hint = [str(item) for item in hint]
    elif hint is not None:
        hint = [str(hint)]
    event("error", message=str(message), hint=hint, detail=extra, code=code)


if __name__ == "__main__":
    print("This module is not meant to be run directly.")
    sys.exit(1)
