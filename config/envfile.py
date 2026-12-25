#!/usr/bin/env python3

# envfile.py
# 用户级环境变量文件：`SUMMERWAVE_*_DOMAIN` 等设置写在这里，命令行自己会读。
#
# 为什么需要：镜像地址与凭据以前只活在 shell 环境里。终端里当然没问题，但**从
# Finder 启动的图形界面拿不到任何 shell 变量** —— WaveUI 双击就是这样起来的，
# 于是它在用户机器上永远看不到镜像地址，全部退回官方默认（国内常常连不上）。
#
# 位置（用户级，不需要 sudo）：
#   macOS   ~/Library/Application Support/Summerwave/env.sh
#   Linux   ${XDG_CONFIG_HOME:-~/.config}/summerwave/env.sh
#
# 为什么是 shell 语法而不是 JSON：install.sh 与自更新脚本是 shell，写它就是一行
# heredoc；用户想手工看也不用装工具。读取用 configpaths.read_state_values 的同一套
# 解析（只认 `KEY='value'` / `KEY="value"` / `KEY=value`，不执行文件）。
#
# 优先级：**真正的环境变量 > 这个文件 > 内置默认值**。apply() 只补空缺，不覆盖 ——
# 一次 `SUMMERWAVE_API_DOMAIN=… wave install jq` 仍然按那一行的值走。
#
# 权限 0600：里面可能有带用户名密码的镜像地址，别的用户不该读到。

import os
import stat
import sys
from pathlib import Path

import configpaths
import platforminfo

FILE_NAME = "env.sh"

# 认得的键：全部 SUMMERWAVE_*_DOMAIN + pip 索引 + 额外的根证书。
# 白名单而不是「什么都收」：这个文件会被 CLI 读成环境变量，能写进来的键就等于能
# 改 CLI 的行为（例如将来某个 PYTHON* 变量），多一个都得想清楚。
import envcompat
import envvar

KINDS = envvar.kinds()


def allowed_keys():
    keys = {envvar.name(kind) for kind in KINDS}
    keys.add(envvar.PIP_INDEX)
    keys.add(envvar.CACERT)
    # 旧名也认：手写过 `MACWAVE_CACERT=…` 的那份文件不该被当成「不是 Summerwave
    # 管的键」而拒读。写入时统一用新名（见 set_value 的调用方），所以旧名只进不出。
    keys.update(twin for key in list(keys) for twin in envcompat.twins(key))
    return keys


def config_dir():
    host = platforminfo.host_os_name()
    if host == "macos":
        return Path.home() / "Library" / "Application Support" / "Summerwave"
    xdg = os.environ.get("XDG_CONFIG_HOME")
    # An explicit XDG_CONFIG_HOME is an absolute path outside HOME: under a test root
    # it must be mapped inside too, or the file lands in the real home (and every
    # later process reads test leftovers from there).
    if xdg:
        base = configpaths.rooted(Path(xdg))
    else:
        base = Path.home() / ".config"
    return base / "summerwave"


def path():
    return config_dir() / FILE_NAME


# -------------------- 读写 --------------------

def read():
    """{键: 值}；文件不存在时是空字典（不是错误 —— 大多数人一开始就没有这个文件）。"""
    target = path()
    values = configpaths.read_state_values(target)
    allowed = allowed_keys()
    return {key: value for key, value in values.items() if key in allowed}


def _render(values):
    lines = ["# Summerwave settings, read by every wave command.",
             "# Real environment variables win over the values here.",
             "# Edit with `wave mirror set <name> <value>` if you want them validated."]
    for key in sorted(values):
        # 单引号：值里出现空格、$ 或反斜杠时不会被 shell 解释
        escaped = str(values[key]).replace("'", "'\\''")
        lines.append(f"{key}='{escaped}'")
    return "\n".join(lines) + "\n"


def write(values):
    """原子替换整份文件，权限 0600。失败返回错误信息（调用方转成一句人话）。"""
    target = path()
    scratch = target.with_name(target.name + ".tmp")
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        scratch.write_text(_render(values), encoding="utf-8")
        os.chmod(scratch, stat.S_IRUSR | stat.S_IWUSR)
        scratch.replace(target)
    except OSError as error:
        try:
            scratch.unlink()
        except OSError:
            pass
        return str(error)
    return ""


def set_value(key, value):
    if key not in allowed_keys():
        return f"{key} is not a setting Summerwave manages"
    values = read()
    values[key] = value
    return write(values)


def unset_value(key):
    values = read()
    if key not in values:
        return None            # 本来就没有：调用方据此说「没有可删的」
    del values[key]
    return write(values)


# -------------------- 生效 --------------------

def apply(environ=None):
    """把文件里的值补进环境变量（已有的不动）。返回真正补上的键列表。

    在 lib/wave.py 分发之前调用一次：之后的每个模块（含 bash 子脚本、curl）都从
    环境变量读地址，一处生效，全部覆盖 —— 与 `--proxy` 的做法相同。
    """
    environ = os.environ if environ is None else environ
    applied = []
    for key, value in read().items():
        if environ.get(key):
            continue
        environ[key] = value
        applied.append(key)
    return applied


if __name__ == "__main__":
    print(f"🌊 This module is used by wave; the file is {path()}", file=sys.stderr)
    sys.exit(0)
