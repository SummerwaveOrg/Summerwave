#!/usr/bin/env python3

# indexcache.py
# 本地索引快照（catalog.json）：保存在哪、怎么读、怎么原子替换。
#
# 服务器上把整棵索引投影成**一个**文件（scripts/build_catalog.py），客户端下下来
# 存在 <根>/var/cache/index/ 里，之后 search / info / latest / catalog 全部本地读。
# 一次取件（约 400 KB），换掉「回答一个问题取三份文件」。
#
# 本模块**不发网络请求**：取件与校验在 lib/catalog.py。分开是为了让每个查询方都能
# 「读不到就退回逐文件取件」，而不必在纯查询路径上承担联网的副作用与延迟。

import json
import os
import time
import tomllib
from pathlib import Path

import configpaths
import platforminfo

# 目录结构与服务器那份保持一致（同一次生成的 catalog.json + 校验文件）
CATALOG_NAME = "catalog.json"
SHA_NAME = "catalog.sha256"
ETAG_NAME = "catalog.etag"
ALIASES_NAME = "aliases"
TMP_SUFFIX = ".tmp"

# 客户端认得的最高 schema。比自己高的快照一律当「读不懂」处理：新版生成端可能
# 改了字段含义，拿旧代码去解释它比没有快照更危险。
SCHEMA = 1

# 六小时。索引一天最多变两三次，过期太久会让 `wave latest` 对着昨天的快照说
# 「已最新」；而有 304 兜底（见 lib/catalog.py），过期只是多一次几百字节的往返。
DEFAULT_MAX_AGE = 6 * 60 * 60


# -------------------- 位置 --------------------

def cache_dir(prefix=None):
    # <根>/var/cache/index —— 跟着安装树走。它是一份可以随时重建的副本，不是配置，
    # 所以不进 ~/Library 也不进 XDG：树删了它就该跟着消失。
    return (prefix or configpaths.load_prefix()) / "var" / "cache" / "index"


def catalog_path(prefix=None):
    return cache_dir(prefix) / CATALOG_NAME


def sha_path(prefix=None):
    return cache_dir(prefix) / SHA_NAME


def etag_path(prefix=None):
    return cache_dir(prefix) / ETAG_NAME


def aliases_path(prefix=None):
    return cache_dir(prefix) / ALIASES_NAME


# -------------------- 读 --------------------

def load(prefix=None):
    # 返回解析后的文档；文件不在、读不动、不是 JSON、schema 比认得的新，都返回 None。
    # 调用方只看 None/非 None：所有失败都走同一条「退回逐文件取件」的路。
    try:
        text = catalog_path(prefix).read_text(encoding="utf-8")
    except OSError:
        return None
    try:
        document = json.loads(text)
    except ValueError:
        return None
    if not isinstance(document, dict):
        return None
    schema = document.get("schema")
    if not isinstance(schema, int) or schema > SCHEMA:
        return None
    if not isinstance(document.get("packages"), dict):
        return None
    return document


def age(prefix=None):
    # 快照多少秒前写入；没有文件时 None（不是 0 —— 「不存在」和「刚写的」要分开）
    try:
        return max(0.0, time.time() - catalog_path(prefix).stat().st_mtime)
    except OSError:
        return None


def is_fresh(max_age=DEFAULT_MAX_AGE, prefix=None):
    if max_age is None:
        return False
    seconds = age(prefix)
    return seconds is not None and seconds < max_age


def etag(prefix=None):
    try:
        return etag_path(prefix).read_text(encoding="utf-8").strip()
    except OSError:
        return ""


# -------------------- 写 --------------------

def touch(prefix=None):
    # 服务器回 304 时调用：内容没变，但「刚刚核对过」是事实。更新 mtime 之后
    # max_age 内的下一次查询不必再发一次条件请求。
    try:
        os.utime(catalog_path(prefix), None)
        return True
    except OSError:
        return False


def store(text, etag_value="", prefix=None):
    # 先校验再落盘：写进一个解析不了的文件，等于把「有快照」变成「有坏快照」，
    # 每个查询方都得自己再防一次。
    try:
        document = json.loads(text)
    except ValueError:
        return False
    if not isinstance(document, dict) or not isinstance(document.get("packages"), dict):
        return False
    if document.get("schema") != SCHEMA:
        return False

    directory = cache_dir(prefix)
    target = catalog_path(prefix)
    scratch = target.with_name(target.name + TMP_SUFFIX)
    try:
        directory.mkdir(parents=True, exist_ok=True)
        scratch.write_text(text, encoding="utf-8")
        # rename 是原子的：同一时刻正在读的进程要么看到旧文件、要么看到新文件，
        # 不会看到半个 —— 服务器上当初也用了同一招（build_catalog.py）。
        scratch.replace(target)
        if etag_value:
            etag_path(prefix).write_text(etag_value + "\n", encoding="utf-8")
        else:
            # 没给 ETag 就说不上「已核对」：删掉旧值，下次老老实实整取
            discard_etag(prefix)
        return True
    except OSError:
        # 树不可写（非管理员用系统级安装）不该让任何命令失败：缓存是加速手段，
        # 不是功能。这里清掉临时文件就走。
        try:
            scratch.unlink()
        except OSError:
            pass
        return False


def discard_etag(prefix=None):
    try:
        etag_path(prefix).unlink()
    except OSError:
        pass


def parse_aliases(text):
    # ALIASES.toml：`[aliases]` 表里 `别名 = "包名"` 一行一条。
    # 读不懂（错误页、半个文件、表形状不对）一律当「没有别名」——
    # 它只是输入解析的加速条目，不该让 install / info 这种命令失败。
    try:
        document = tomllib.loads(text or "")
    except (tomllib.TOMLDecodeError, ValueError):
        return {}
    table = document.get("aliases")
    if not isinstance(table, dict):
        return {}
    mapping = {}
    for alias, package in table.items():
        if isinstance(alias, str) and alias and isinstance(package, str) and package:
            mapping.setdefault(alias, package)
    return mapping


def load_aliases(prefix=None):
    # 上次取到的 ALIASES.toml 文件（可选缓存，没有就返回空映射）。
    try:
        text = aliases_path(prefix).read_text(encoding="utf-8")
    except OSError:
        return {}
    return parse_aliases(text)


def store_aliases(text, prefix=None):
    directory = cache_dir(prefix)
    target = aliases_path(prefix)
    scratch = target.with_name(target.name + TMP_SUFFIX)
    try:
        directory.mkdir(parents=True, exist_ok=True)
        scratch.write_text(text, encoding="utf-8")
        scratch.replace(target)
        return True
    except OSError:
        try:
            scratch.unlink()
        except OSError:
            pass
        return False


def discard(prefix=None):
    # 删除整份快照（`wave index clear`）。返回删掉的路径数，0 表示本来就没有。
    removed = 0
    for path in (catalog_path(prefix), etag_path(prefix), sha_path(prefix),
                 aliases_path(prefix)):
        try:
            path.unlink()
            removed += 1
        except OSError:
            pass
    return removed


# -------------------- 查表 --------------------
#
# 下面几个函数把「快照里的形状」讲给调用方听，省得每个使用方自己记
# `<版本>.<os>-<arch>` 这种标签拼法。document 参数可传（一次查询里读多份时不重复
# 解析），不传就现读。


def packages(document=None, prefix=None):
    if document is None:
        document = load(prefix)
    if document is None:
        return {}
    return document.get("packages") or {}


def names(document=None, prefix=None):
    return sorted(packages(document, prefix))


def find(name, document=None, prefix=None):
    # 一个包的条目：{"meta": {...}, "versions": {...}, "latest": "..."}
    return packages(document, prefix).get(name)


def meta(name, document=None, prefix=None):
    entry = find(name, document, prefix)
    return (entry or {}).get("meta") or {}


def versions(name, arch, document=None, prefix=None):
    # 本机能装的版本 → 该版本记录的字段，只含**本平台**那一条。
    # 与 `wave info` 显示的是同一份：索引里同一版本有四种平台标签，不过滤就会
    # 把 1.8.2 显示四遍（这就是 `wave latest` 那个假更新 bug 的形状）。
    entry = find(name, document, prefix)
    if not entry:
        return {}
    suffix = "." + platforminfo.bottle_tag(arch)
    found = {}
    for tag, fields in (entry.get("versions") or {}).items():
        if not tag.endswith(suffix):
            continue
        found[platforminfo.strip_bottle_tag(tag)] = fields or {}
    return found


def latest(name, document=None, prefix=None):
    return (find(name, document, prefix) or {}).get("latest") or ""


def aliases(name, document=None, prefix=None):
    value = meta(name, document, prefix).get("aliases")
    return list(value) if isinstance(value, list) else []


def alias_table(document=None, prefix=None):
    # 规范包名 → 别名列表（只含声明了别名的包）。快照没有时退回 aliases 缓存文件。
    pkgs = packages(document, prefix)
    table = {}
    if pkgs:
        for package_name in sorted(pkgs):
            values = sorted(alias for alias in aliases(package_name, document={"packages": pkgs})
                            if isinstance(alias, str) and alias)
            if values:
                table[package_name] = values
        return table
    for alias, package in load_aliases(prefix).items():
        table.setdefault(package, []).append(alias)
    return {package: sorted(values) for package, values in table.items()}


def resolve_alias(name, document=None, prefix=None):
    # 用户输入的别名 → 规范包名；不是别名就原样返回。
    # 精确包名永远优先：别名不能覆盖一个真实存在的包名。
    pkgs = packages(document, prefix)
    if pkgs:
        if name in pkgs:
            return name
        folded = name.casefold()
        for candidate in pkgs:
            if candidate.casefold() == folded:
                return candidate
        mapping = {}
        for package_name in sorted(pkgs):
            for alias in aliases(package_name, document={"packages": pkgs}):
                if alias not in mapping:
                    mapping[alias] = package_name
    else:
        mapping = load_aliases(prefix)
    if name in mapping:
        return mapping[name]
    folded = name.casefold()
    for alias, package_name in mapping.items():
        if alias.casefold() == folded:
            return package_name
    return name
