#!/usr/bin/env python3

# envcompat.py
# 环境变量的旧名字与新名字互为别名。历史上出现过三个前缀：
#   SUMMERWAVE_*   现在（品牌叫 Summerwave）
#   MACWAVE_*      合并前的 macOS 侧（仓库仍是 SummerwaveOrg，路径仍是 /opt/macwave）
#   LINUXWAVE_*    合并前的 Linux 侧（同样的域名变量，只是前缀不同）
#
# 为什么要兼容而不是直接改掉：这些变量是**对外的**接口 —— 用户的 .zshrc、
# 企业镜像地址、CI 脚本、镜像站自己的同步脚本都写着旧名。改名只改代码不改别人的
# 机器，结果就是「升级完镜像地址不生效」，而且不报错，只是悄悄退回官方源。
#
# 规则只有一条：**新的赢，旧的补齐**。优先级 SUMMERWAVE_ > MACWAVE_ > LINUXWAVE_。
#   三个都没设   → 都不设（默认值由 net/domains.py 给）
#   只有旧名     → 补出新名（新代码读新名，旧代码读旧名，行为一致）
#   只有新名     → 补出两个旧名（还在读旧名的模块 / 子脚本照旧工作）
#   好几个都设了 → 取优先级最高的那个值，其余前缀下的同名键跟着它走
#
# 调用点（顺序要紧）：
#   lib/wave.py        在 import configerror **之前** —— 它一上来就要读测试根
#   lib/wave.py        envfile.apply() **之后** —— 用户设置文件里可能写的是旧名
#   lib/install.sh     任何取值之前 —— 装机脚本是 curl 下来直接执行的，没有 Python
#
# 约束：只依赖标准库。这条路径上不允许 import 项目里别的东西（同 envvar.py）。

import os

# 从新到旧。顺序就是优先级：前面那个非空值说了算。
PREFIXES = ("SUMMERWAVE_", "MACWAVE_", "LINUXWAVE_")


def split(key):
    """`MACWAVE_API_DOMAIN` → (`API_DOMAIN`, `MACWAVE_`)；不是这三个前缀之一时返回 None。"""
    for prefix in PREFIXES:
        if key.startswith(prefix) and len(key) > len(prefix):
            return key[len(prefix):], prefix
    return None


def twins(key):
    """同一个键基名在其它前缀下的写法（不含 key 自己）。不认识的键返回空列表。"""
    parts = split(key)
    if parts is None:
        return []
    base, _prefix = parts
    return [prefix + base for prefix in PREFIXES if prefix + base != key]


def apply(environ=None):
    """把三个前缀下的同名键对齐（新的赢，旧的补齐）。返回真正被填上的新名列表。

    `environ` 可传入字典，测试用；默认是 os.environ。
    """
    environ = os.environ if environ is None else environ

    # 先按「键基名」收集每一组：{base: {prefix: value}}。拍快照再写 ——
    # 边遍历边改 os.environ 会报 "dictionary changed size during iteration"。
    groups = {}
    for key in list(environ):
        parts = split(key)
        if parts is None:
            continue
        base, prefix = parts
        value = environ.get(key) or ""
        if not value:
            continue
        groups.setdefault(base, {})[prefix] = value

    filled = []
    for base, found in groups.items():
        winner = next((found[p] for p in PREFIXES if p in found), None)
        if winner is None:
            continue
        for prefix in PREFIXES:
            name = prefix + base
            # 已经是这个值就跳过（别把「本来就一致」记成一次改动）
            if environ.get(name) == winner:
                continue
            was_set = bool(environ.get(name))
            environ[name] = winner
            # 只有新名算「这次新增的事实」；旧名是给老读者补的，不回报。
            if prefix == PREFIXES[0] and not was_set:
                filled.append(name)
    return filled


if __name__ == "__main__":
    for changed in apply():
        print(changed)
