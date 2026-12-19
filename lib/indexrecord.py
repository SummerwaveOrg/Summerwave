#!/usr/bin/env python3

# indexrecord.py
# 索引记录的字段解析 —— 只此一份。
#
# 记录是 `key: "value"` 的 YAML 子集：@common 与版本记录同一种格式，版本记录多
# sha256 / file / url / min_os / relocated / install 与 deps。`deps` 是一段
# 缩进的引号串：第一项跟在 `deps:` 后面，其余各行各一个。
#
# 为什么单独成模块：这个解析器有两个使用者 ——
#   * 客户端（`pkg/pkginfohelper.py`）读**单个**记录回答 `wave info`；
#   * 生成端（`scripts/build_catalog.py`）把**整棵树**投影成 `catalog.json`。
# 两份实现必然漂：一边加了字段另一边不知道，表现是「CLI 显示对、GUI 缺字段」。
# 放在 lib/ 而不是 pkg/ 是因为它不依赖 requests / tls / flags —— 生成端跑在
# 服务器上，那里不一定装了客户端的那些三方库。

import re

# info 与图形界面要展示的标量字段。没列进来的（build_number 之类）不解析：
# 「索引里到底写了什么」仍然可以看 --raw 的原文。
SCALARS = ("des", "hom", "lic", "aut", "bin_name",
           "sha256", "file", "url", "min_os", "relocated", "install",
           "kind", "channel", "selfupdate", "selfupdate_reason")

# 引号列表（第一项跟在字段名后面，其余各行各一条）：deps 在版本记录里，
# aliases 在 @common 里（别名只用于输入解析，不改包名/安装目录/链接名）。
LIST_KEYS = ("deps", "aliases")

_SCALAR_RE = {key: re.compile(rf'^{key}:\s*"([^"]*)"', re.M) for key in SCALARS}
_LIST_RE = {key: re.compile(rf'^{key}:\s*"([^"]*)"', re.M) for key in LIST_KEYS}


def parse_fields(text):
    """把一份索引记录解析成字典。认不出的字段忽略，不抛异常。"""
    fields = {}
    for key, pattern in _SCALAR_RE.items():
        match = pattern.search(text)
        if match:
            fields[key] = match.group(1)

    for key, pattern in _LIST_RE.items():
        match = pattern.search(text)
        if not match:
            continue
        items = [match.group(1)] if match.group(1) else []
        for line in text[match.end():].splitlines():
            stripped = line.strip()
            if len(stripped) >= 2 and stripped.startswith('"') and stripped.endswith('"'):
                items.append(stripped[1:-1])
            elif stripped:
                break
        fields[key] = items
    return fields
