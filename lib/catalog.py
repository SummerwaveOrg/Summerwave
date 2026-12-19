#!/usr/bin/env python3

# catalog.py
# 本地索引的取件、校验与两条命令（`wave catalog` / `wave index`）。
#
# 索引在服务器上是几百个文件，而客户端几乎每次都要「一堆包的描述 + 版本」。
# scripts/build_catalog.py 把它投影成一个文件，这里负责取回来存进本地快照
# （config/indexcache.py 管位置与原子替换），让 Browse 页从「几百次请求」变成一次。
#
# 三档降级，任何一档失败都只是慢一点，不会让命令失败：
#   1. 快照新鲜            → 直接读，不发请求
#   2. 快照过期 / 不存在    → 一次条件请求：304 就只更新 mtime，200 就原子替换
#   3. 请求失败            → 有旧快照就用旧的（标 stale），没有就返回 None，
#                            调用方退回逐文件取件

import hashlib
import json
import os
import sys

RED_BOLD = '\033[1;31m'
GREEN = '\033[32m'
YELLOW = '\033[33m'
RESET = '\033[0m'

import common
import domains
import errorcode
import flags
import indexcache
import steplog
import tls

try:
    import requests
except ImportError:
    print(f"{RED_BOLD}🌊 Error: 'requests' library is not installed.{RESET}")
    sys.exit(1)

# 取件结果。字符串直接进 `wave index --json`，叫法固定下来 GUI 才好分支。
UPDATED = "updated"
UNCHANGED = "not-modified"
FAILED = "failed"

DEFAULT_TIMEOUT = 30


# -------------------- 取件 --------------------

def _get(url, timeout, etag_value=""):
    # 返回 (status, text, etag)。异常都收成本地元组里的 status=None ——
    # 取快照是「加速手段」，任何网络问题都不该让命令以异常收场。
    headers = {}
    if etag_value:
        headers["If-None-Match"] = etag_value
    try:
        response = requests.get(url, timeout=timeout, headers=headers or None,
                                **tls.request_kwargs())
    except Exception as error:
        return None, tls.hints(error, url, fallback=str(error)), ""
    if response.status_code == 304:
        return 304, "", response.headers.get("ETag", "")
    if response.status_code != 200:
        return response.status_code, "", ""
    return 200, response.text, response.headers.get("ETag", "")


def _expected_digest(timeout):
    # 校验文件很小；拿不到就当「没有校验文件」，由调用方决定放不放行。
    status, text, _etag = _get(domains.catalog_sha256_url(), timeout)
    if status != 200:
        return ""
    first = (text or "").strip().split()[0] if (text or "").strip() else ""
    return first if len(first) == 64 else ""


def refresh(budget=None, force=False, timeout=None):
    """把快照刷新一次。返回 {"status", "detail", "bytes"}，不抛异常。

    force=True 时不带 If-None-Match：`wave index refresh` 是用户明确要「重新取一份」。
    """
    timeout = timeout or DEFAULT_TIMEOUT
    url = domains.catalog_url()
    etag_value = "" if force else indexcache.etag()

    status, text, new_etag = _get(url, timeout, etag_value)
    if isinstance(text, list):
        # 网络/证书失败：text 是给用户看的解释行
        return {"status": FAILED, "detail": text[0], "hints": text, "bytes": 0}
    if status == 304:
        indexcache.touch()
        return {"status": UNCHANGED, "detail": "the index has not changed", "bytes": 0}
    if status != 200:
        return {"status": FAILED, "detail": f"HTTP {status} for {domains.redact_url(url)}",
                "hints": [], "bytes": 0}

    expected = _expected_digest(timeout)
    if expected:
        actual = hashlib.sha256(text.encode("utf-8")).hexdigest()
        if actual != expected:
            # 传输损坏（半个文件、代理插了错误页）。宁可继续用旧快照。
            return {"status": FAILED,
                    "detail": f"the catalog does not match catalog.sha256 "
                              f"({actual[:12]}… != {expected[:12]}…)",
                    "hints": ["retry; if it keeps happening the mirror is serving a "
                              "broken copy"], "bytes": len(text)}

    if not indexcache.store(text, new_etag):
        return {"status": FAILED,
                "detail": "the catalog cannot be written (unreadable JSON, or the "
                          "install tree is not writable)",
                "hints": [], "bytes": len(text)}

    return {"status": UPDATED, "detail": f"{len(text)} bytes", "bytes": len(text)}


def ensure(max_age=indexcache.DEFAULT_MAX_AGE, force=False, timeout=None):
    """取一份可用的快照。返回 (document 或 None, 来源)。

    来源是 "cache" / "refreshed" / "stale"（旧快照 + 刷新失败）/ "missing"。
    None 表示彻底没有：调用方必须自己退回逐文件取件，不能当成「索引是空的」。
    """
    if not force and indexcache.is_fresh(max_age):
        document = indexcache.load()
        if document is not None:
            return document, "cache"

    result = refresh(force=force, timeout=timeout)
    document = indexcache.load()
    if result["status"] in (UPDATED, UNCHANGED) and document is not None:
        return document, "refreshed"
    if document is not None:
        # 刷新失败但旧快照读得动：几百个包的一览比「什么都查不到」有用，
        # 过期这件事由 `wave index` 明说。
        return document, "stale"
    return None, "missing"


# -------------------- 别名 --------------------
#
# 别名声明在 `_<包名>@common` 的 `aliases:` 字段里，经 build_catalog 投影进快照的
# meta。没有快照（或快照里没有声明）时退回索引根目录的 `ALIASES.toml` 文件
# （全大写；`<别名> <包名>` 一行一条，build_versions_index 生成），这样默认源也能解析。

def _timeout_value(timeout):
    return timeout.request_timeout if hasattr(timeout, "request_timeout") else timeout


def fetch_aliases(timeout=None):
    """读索引根的 ALIASES.toml 文件，返回 {别名: 包名}；不存在或读不到时返回 {}。

    读到就顺手写进本地缓存（indexcache.store_aliases），这样没有 catalog 快照时
    离线的 list / uninstall 也能认出别名。
    """
    url = f"{domains.api_domain()}/ALIASES.toml"
    try:
        response = requests.get(url, timeout=_timeout_value(timeout),
                                **tls.request_kwargs())
    except Exception:
        return {}
    if response.status_code != 200:
        return {}
    indexcache.store_aliases(response.text)
    return indexcache.parse_aliases(response.text)


def _snapshot_document(timeout=None):
    document, source = ensure(timeout=_timeout_value(timeout))
    return document if source != "missing" else None


def fetch_index_names(timeout=None):
    """索引里的全部包名；读不到时返回 []。给「没有快照时真实包名优先」用。"""
    url = domains.index_list_url()
    headers = {}
    if "api.github.com" in url:
        token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
        if token:
            headers["Authorization"] = f"Bearer {token}"
    try:
        response = requests.get(url, timeout=_timeout_value(timeout),
                                headers=headers or None, **tls.request_kwargs())
    except Exception:
        return []
    if response.status_code != 200:
        return []
    return [name for name in domains.listing_names(response.text, dirs_only=True) if name]


def resolve_alias(name, timeout=None):
    """把用户输入的别名解析成规范包名；不是别名就原样返回。"""
    document = _snapshot_document(timeout)
    if document is not None:
        return indexcache.resolve_alias(name, document)
    mapping = fetch_aliases(timeout) or indexcache.load_aliases()
    if not mapping:
        return name
    folded = name.casefold()
    mapped = None
    if name in mapping:
        mapped = mapping[name]
    else:
        for alias, package in mapping.items():
            if alias.casefold() == folded:
                mapped = package
                break
    if mapped is None:
        return name
    # 真实包名优先于别名：没有快照时也要先问一次索引名字清单，
    # 不能让手写/过期的 ALIASES 把同名真实包带偏。
    names = fetch_index_names(timeout)
    for candidate in names:
        if candidate == name:
            return candidate
    for candidate in names:
        if candidate.casefold() == folded:
            return candidate
    return mapped


def aliases_by_package(timeout=None):
    """包名 → 别名列表（给搜索匹配别名用）。"""
    document = _snapshot_document(timeout)
    if document is not None:
        return indexcache.alias_table(document)
    mapping = fetch_aliases(timeout) or indexcache.load_aliases()
    table = {}
    for alias, package in mapping.items():
        table.setdefault(package, []).append(alias)
    return table


# -------------------- 命令：wave catalog --------------------

def as_document(document):
    """给 GUI 的浏览页：一个包一条，版本只列本机能装的。"""
    import platforminfo
    from pkginstaller import detect_arch
    arch = detect_arch()
    suffix = "." + platforminfo.bottle_tag(arch)

    packages = []
    for name, entry in sorted((document.get("packages") or {}).items()):
        tags = [tag for tag in (entry.get("versions") or {}) if tag.endswith(suffix)]
        packages.append({
            "name": name,
            "description": (entry.get("meta") or {}).get("des", ""),
            "kind": (entry.get("meta") or {}).get("kind", ""),
            "latest": entry.get("latest", ""),
            "versions": sorted((platforminfo.strip_bottle_tag(tag) for tag in tags),
                               reverse=True),
        })
    return {
        "schema": document.get("schema", indexcache.SCHEMA),
        "generated_at": document.get("generated_at", ""),
        "packages": packages,
    }


def render(document, source):
    generated = document.get("generated_at") or "unknown"
    names = sorted((document.get("packages") or {}))
    print(f"🌊 {len(names)} package(s) in the index (generated {generated}, via {source})")
    for entry in as_document(document)["packages"]:
        versions = ", ".join(entry["versions"][:3]) or "-"
        description = entry["description"] or ""
        if len(description) > 56:
            description = description[:55] + "…"
        print(f"🌊 {entry['name']:<20} {versions:<18} {description}")


def split_arguments(input_string, command):
    """返回 (位置参数, 是否 --json, 是否 --refresh)。超时交给 common.parse()。"""
    words = input_string.split()[2:]
    position = 0
    operands = []
    as_json = False
    force = False
    while position < len(words):
        word = words[position]
        position += 1
        if word == "-" or not word.startswith("-"):
            operands.append(word)
            continue
        if word.startswith("--"):
            name = flags.flag_name(word)
            if name in ("--max-time", "--connect-timeout", "--content-time"):
                if "=" not in word and position < len(words):
                    position += 1
            elif name == "--json":
                as_json = True
            elif name == "--refresh":
                force = True
            elif name == "--verbose":
                pass
            else:
                steplog.fail(f"illegal option {name} for `wave {command}`",
                             hint=[f"run `wave {command} --help` to see the options"],
                             usage=True)
            continue
        for letter in flags.short_cluster(word) or "":
            if letter == "v":
                continue
            if letter == "h":
                continue
            steplog.fail(f"illegal option -{letter} for `wave {command}`",
                         hint=[f"run `wave {command} --help` to see the options"],
                         usage=True)
    return operands, as_json, force


def _timeout_for(input_string):
    budget = common.parse(input_string).timeouts
    budget.start()
    return budget


def handle_catalog(input_string):
    """`wave catalog`：把索引的一览整份打出来（默认内容，--json 给 GUI）。"""
    operands, as_json, force = split_arguments(input_string, "catalog")
    for word in operands:
        steplog.fail(f"wave catalog takes no argument, got {word!r}",
                     hint=["wave catalog", "wave catalog --json",
                           "wave info <package> for a single package"])
    _timeout_for(input_string)

    document, source = ensure(force=force)
    if document is None:
        steplog.fail("cannot read the package index",
                     hint=["check the network and any --proxy setting, then retry",
                           "if you are behind a mirror, ask for its catalog.json"],
                     code=errorcode.NETWORK)
        return 1

    if as_json:
        print(json.dumps(as_document(document), indent=2, ensure_ascii=False))
        return 0

    render(document, source)
    if source == "stale":
        # 说清楚「这份是旧的」：用户看到的版本号可能比服务器落后
        print(f"{YELLOW}🌊 This list is a cached copy and the refresh failed.{RESET}")
    return 0


# -------------------- 命令：wave index --------------------

ACTIONS = ("status", "refresh", "clear")


def index_status():
    seconds = indexcache.age()
    document = indexcache.load()
    payload = {
        "path": str(indexcache.catalog_path()),
        "exists": document is not None,
        "age_seconds": int(seconds) if seconds is not None else None,
        "fresh": indexcache.is_fresh(),
        "max_age_seconds": indexcache.DEFAULT_MAX_AGE,
        "schema": indexcache.SCHEMA,
    }
    if document is not None:
        payload["generated_at"] = document.get("generated_at", "")
        payload["index_commit"] = document.get("index_commit", "")
        payload["packages"] = len(document.get("packages") or {})
    return payload


def handle_index(input_string):
    """`wave index [status|refresh|clear]`：本地快照的体检与维护。"""
    operands, as_json, _force = split_arguments(input_string, "index")
    action = operands[0] if operands else "status"
    if action not in ACTIONS:
        steplog.fail(f"unknown action {action!r} for `wave index`",
                     hint=[f"wave index {name}" for name in ACTIONS])
    if len(operands) > 1:
        steplog.fail(f"wave index takes one action, got {len(operands)}",
                     hint=[f"wave index {name}" for name in ACTIONS])
    _timeout_for(input_string)

    if action == "clear":
        removed = indexcache.discard()
        if as_json:
            print(json.dumps({"removed": removed}, indent=2))
        else:
            print(f"🌊 Removed {removed} cached file(s)." if removed
                  else "🌊 Nothing was cached.")
        return 0

    if action == "refresh":
        result = refresh(force=True)
        status = result["status"]
        payload = {"status": status, "detail": result["detail"]}
        payload.update(index_status())
        if as_json:
            print(json.dumps(payload, indent=2, ensure_ascii=False))
        elif status == FAILED:
            print(f"{RED_BOLD}🌊 Error: cannot refresh the local index: "
                  f"{result['detail']}{RESET}")
            for line in result.get("hints") or []:
                print(f"🌊 Next      {line}")
        else:
            print(f"🌊 Local index {status} ({result['detail']}).")
        return 0 if status != FAILED else 1

    payload = index_status()
    if as_json:
        print(json.dumps(payload, indent=2, ensure_ascii=False))
        return 0

    if not payload["exists"]:
        print("🌊 No local index yet.")
        print("🌊 Next      wave index refresh")
        return 0

    print(f"🌊 Path      {payload['path']}")
    print(f"🌊 Packages  {payload['packages']}")
    print(f"🌊 Generated {payload.get('generated_at') or 'unknown'}")
    print(f"🌊 Age       {payload['age_seconds']}s "
          f"({'fresh' if payload['fresh'] else 'stale'}, "
          f"revalidated after {payload['max_age_seconds']}s)")
    return 0


# -------------------- 命令：wave update --------------------

def handle_update(input_string):
    """`wave update`：把本地索引刷新一次（不是更新 wave 自己，那是 selfupdate）。

    为什么要一条独立命令：`wave index refresh` 说得准确，但没人猜得到；
    而 `wave update` 是大家在包管理器里习惯的那个词。两者的区别必须在名字上
    就分得清 —— 刷新索引不动安装树，`wave selfupdate` 才会换掉 wave 本身。

    也**不**顺手升级已装的包：那是 `wave upgrade`。自动做会让人以为「更新一下
    索引」结果改了系统里的东西。
    """
    operands, as_json, _force = split_arguments(input_string, "update")
    for word in operands:
        steplog.fail(f"wave update takes no argument, got {word!r}",
                     hint=["wave update", "wave update --json",
                           "wave upgrade upgrades installed packages",
                           "wave selfupdate updates wave itself"])
    _timeout_for(input_string)

    result = refresh(force=True)
    status = result["status"]
    payload = {"status": status, "detail": result["detail"]}
    payload.update(index_status())

    if as_json:
        print(json.dumps(payload, indent=2, ensure_ascii=False))
        return 0 if status != FAILED else 1

    if status == FAILED:
        # 刷新失败不该抹掉旧快照 —— 说明清楚仍然可以用，只是内容旧了
        print(f"{RED_BOLD}🌊 Error: cannot refresh the index: {result['detail']}{RESET}")
        for line in result.get("hints") or []:
            print(f"🌊 Next      {line}")
        if payload.get("packages"):
            print(f"{YELLOW}🌊 The cached copy from {payload.get('generated_at') or 'an earlier run'} "
                  f"is still usable, just older.{RESET}")
        return 1

    if status == UPDATED:
        print(f"{GREEN}🌊 Index updated: {payload.get('packages', 0)} package(s), "
              f"generated {payload.get('generated_at') or 'unknown'}.{RESET}")
    elif status == UNCHANGED:
        print(f"{GREEN}🌊 Index is already up to date "
              f"({payload.get('packages', 0)} package(s)).{RESET}")
    else:
        print(f"🌊 Index {status} ({result['detail']}).")
    print("🌊 Nothing was installed or upgraded; `wave upgrade` does that, "
          "`wave selfupdate` updates wave itself.")
    return 0


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("🌊 This module is used by wave; run `wave catalog` instead.")
    sys.exit(handle_catalog("wave catalog " + " ".join(sys.argv[1:])))
