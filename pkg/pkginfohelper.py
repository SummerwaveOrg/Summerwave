#!/usr/bin/env python3

# pkginfohelper.py
# 处理 wave 的 list / search / info 命令。

import json
import os
import sys
import platform

# -------------------- 颜色定义 --------------------

RED_BOLD = '\033[1;31m'
GREEN = '\033[32m'
YELLOW = '\033[33m'
RESET = '\033[0m'

# -------------------- 配置加载 --------------------

from configpaths import bin_dir, sbin_dir, load_prefix, payload_root, require_safe_token
import catalog
import common
import domains
import errorcode
import indexcache
import indexrecord
import platforminfo
import flags
import steplog
import tls
from suggest import closest_name


def github_api_headers(url):
    # 与 pkg/pkginstaller.py 一致：有 token 就只给 api.github.com 带上，
    # 缓解未认证 60 次/小时的限流。
    if "api.github.com" not in url:
        return {}
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if not token:
        return {}
    return {"Authorization": f"Bearer {token}"}

PREFIX = load_prefix()
# 0.1.0 起：所有解开的包与依赖都在 <根>/Shore/<名>/<版本>。
PAYLOAD = payload_root()

# -------------------- 依赖库检查 --------------------

try:
    import requests
except ImportError:
    print(f"{RED_BOLD}🌊 Error: 'requests' library is not installed.{RESET}")
    sys.exit(1)

try:
    from versioncompare import sort_versions
except ModuleNotFoundError as error:
    if error.name == "versioncompare":
        print(f"{RED_BOLD}🌊 Error: 'versioncompare' module is not available.{RESET}")
    else:
        print(f"{RED_BOLD}🌊 Error: Missing Python dependency '{error.name}'.{RESET}")
        print(f"{RED_BOLD}🌊 Install the required packages and try again:{RESET}")
        print(f"{YELLOW}   python3 -m pip install --user requests packaging rich{RESET}")
        print(f"{YELLOW}   (Homebrew's Python needs --break-system-packages){RESET}")
    sys.exit(1)


# -------------------- 辅助函数 --------------------

def get_arch():
    machine = platform.machine().lower()
    if machine in ["arm64", "aarch64"]:
        return "arm64"
    elif machine in ["x86_64", "amd64"]:
        return "amd64"
    else:
        print(f"{RED_BOLD}🌊 Error: Unknown Arch!{RESET}")
        sys.exit(1)


def _snapshot(budget=None):
    # 一份可用的本地快照，彻底没有时返回 None —— 调用方据此退回逐文件取件。
    # 过期（默认六小时）时 catalog.ensure() 会先试一次条件请求：服务器说没变就
    # 只更新 mtime，说变了就原子替换，连不上就用旧的。三种情况都不该让命令失败。
    # 超时与本次命令共用一套：网络不通时不该先等 30 秒、再去逐文件取件时再等一遍。
    document, source = catalog.ensure(timeout=_to(budget or _fallback()))
    return None if source == "missing" else document


def _snapshot_versions(pkg_name, arch, budget=None):
    # 本地快照里这个包在本平台的版本（不需要网络）。没有快照就返回 None，
    # 调用方退回逐文件取件 —— 「没有快照」与「快照里没有这个包」必须分开。
    document = _snapshot(budget)
    if document is None:
        return None
    entry = indexcache.find(pkg_name, document)
    if entry is None:
        return None
    return sorted(indexcache.versions(pkg_name, arch, document))


def fetch_remote_versions(pkg_name, arch, budget=None):

    # 通过索引列出可安装版本，返回所有可安装版本号列表。
    # 有本地快照（见 config/indexcache.py）就先读它：一次取件之后
    # `wave info` / `search` / `catalog` 全是本地查表。
    # 没有快照时照旧：默认走 GitHub API 读 infosource，设了索引镜像时读镜像
    # 自己的清单（见 domains.index_list_url）。

    pkg_name = require_safe_token(pkg_name, "package name")
    cached = _snapshot_versions(pkg_name, arch, budget)
    if cached:
        return cached

    api_url = domains.index_list_url(pkg_name)
    try:
        resp = requests.get(api_url, timeout=_to(budget or _fallback()),
                            headers=github_api_headers(api_url),
                            **tls.request_kwargs())
        if resp.status_code != 200:
            return []
        # 索引里同一个版本有 macos/linux × arm64/amd64 四条记录，而「可安装版本」
        # 只该列出本机能装的那一份 —— 不过滤就会把同一个版本号显示四遍。
        wanted = "." + platforminfo.bottle_tag(arch)
        versions = []
        for fname in domains.listing_names(resp.text):
            if fname.endswith("@common") or "@" not in fname:
                continue
            if not fname.endswith(wanted):
                continue
            version = platforminfo.strip_bottle_tag(fname.split("@", 1)[1])
            if version not in versions:
                versions.append(version)
        return versions
    except Exception:
        return []


def _snapshot_meta(pkg_name, budget=None):
    document = _snapshot(budget)
    if document is None:
        return None
    entry = indexcache.find(pkg_name, document)
    if entry is None:
        return None
    return indexcache.meta(pkg_name, document)


def _snapshot_record(pkg_name, arch, version, budget=None):
    document = _snapshot(budget)
    if document is None:
        return None
    return indexcache.versions(pkg_name, arch, document).get(version)


def parse_record_fields(text):
    # 解析只有一份实现（lib/indexrecord.py）：客户端读单条记录，生成端
    # （scripts/build_catalog.py）把整棵树投影成 catalog.json，两边共用。
    return indexrecord.parse_fields(text)


def fetch_remote_info(pkg_name, arch, budget=None, want_text=False):

    # 从数据仓库拉取 @common 文件，返回 (解析后的字段, 原文)。
    # 有本地快照时只回字段（原文是 None）：几百个包的浏览不该一次取几百个文件。
    #
    # 原文要留着：`wave info --raw` 输出的就是它 —— 想知道「作者名为什么是这样」时，
    # 看格式化之后的几行没有意义，得看索引里到底写了什么。
    # 拉不到时返回 (None, None)，调用方据此区分「没这条记录」和「有记录但没字段」。

    pkg_name = require_safe_token(pkg_name, "package name")
    # --raw 要的是索引里的原文，快照里只留了字段 —— 那种情况直接走网络。
    if not want_text:
        cached = _snapshot_meta(pkg_name, budget)
        if cached is not None:
            return cached, None
    common_url = f"{domains.api_domain()}/{pkg_name}/_{pkg_name}@common"
    try:
        resp = requests.get(common_url, timeout=_to(budget or _fallback()),
                            **tls.request_kwargs())
        if resp.status_code != 200:
            return None, None
    except Exception:
        return None, None

    return parse_record_fields(resp.text), resp.text


def _index_names(budget=None):
    # 索引里的全部包名；拿不到时返回 None —— 调用方据此区分
    # 「名字确实不在索引里」与「索引 / 网络读不到」，别把后者说成前者。
    document = _snapshot(budget)
    if document is not None:
        return indexcache.names(document)
    api_url = domains.index_list_url()
    try:
        resp = requests.get(api_url, timeout=_to(budget or _fallback()),
                            headers=github_api_headers(api_url),
                            **tls.request_kwargs())
        if resp.status_code != 200:
            return None
    except Exception:
        return None
    return [name for name in domains.listing_names(resp.text, dirs_only=True) if name]


def fetch_version_record(pkg_name, arch, version, budget=None):

    # 读某个版本的记录，返回解析后的字段（拉不到时返回空字典）。
    #
    # 与 fetch_remote_info 分开：min_os / url / file / sha256 / deps 写在版本记录
    # 而不是 @common，因为同一个包的不同版本可以指向不同载荷、要求不同系统版本。
    # info 只取「最新版」那一份；图形界面靠它显示依赖与下载地址。

    pkg_name = require_safe_token(pkg_name, "package name")
    version = require_safe_token(version, "version")
    cached = _snapshot_record(pkg_name, arch, version, budget)
    if cached is not None:
        return cached
    version_url = (f"{domains.api_domain()}/{pkg_name}/"
                   f"_{pkg_name}@{version}.{platforminfo.bottle_tag(arch)}")
    try:
        resp = requests.get(version_url, timeout=_to(budget or _fallback()),
                            headers=github_api_headers(version_url),
                            **tls.request_kwargs())
        if resp.status_code != 200:
            return {}
    except Exception:
        return {}

    return parse_record_fields(resp.text)


# -------------------- list --------------------

# 固定两列（与 `brew list` 一致）；排版规则本身在 cli/common.py，与 linkquery 共用。
LIST_COLUMNS = 2


def handle_list(budget=None, raw=False, as_json=False):

    # 直接扫描 <根>/Shore 目录下的子目录，列出所有已安装的包
    # （每个包是一个 <包名> 目录，下面再分版本）。
    #
    # --raw 是给脚本用的：一行一个、不带 🌊、不做竖列对齐。
    # 空列表时它也一个字符都不输出 —— 「没有包」由退出码和空输出表达，
    # 插入一行说明文字会让 `wave list --raw | xargs` 拿到一个假包名。
    # --json 给图形界面：每个包只出现一次，已装版本收进数组（一个包可以装多版）。

    installed = {}
    if PAYLOAD.exists():
        for package in sorted(PAYLOAD.iterdir()):
            if not package.is_dir():
                continue
            versions = sorted(entry.name for entry in package.iterdir() if entry.is_dir())
            if versions:
                installed[package.name] = versions

    # 别名只从本地读（list 保持不发请求）：优先 catalog 快照，没有就退回上次取到的
    # aliases 缓存文件（`wave install <别名>` 时会写入）。
    alias_table = indexcache.alias_table(indexcache.load())
    aliases_of = {name: alias_table[name] for name in installed if alias_table.get(name)}

    if as_json:
        packages = []
        for name, versions in installed.items():
            entry = {"name": name, "installed": versions}
            if aliases_of.get(name):
                entry["aliases"] = aliases_of[name]
            packages.append(entry)
        payload = {"packages": packages}
        print(json.dumps(payload, indent=2, ensure_ascii=False))
        return

    def annotation(name):
        found = aliases_of.get(name)
        if not found:
            return ""
        label = "alias" if len(found) == 1 else "aliases"
        return f" ({label}: {', '.join(found)})"

    entries = [f"{name}@{version}{annotation(name)}"
               for name, versions in installed.items() for version in versions]

    if raw:
        # --raw 给脚本用：保留真实安装名（与 status --raw 同形），别名不进脚本输出。
        for name, versions in installed.items():
            for version in versions:
                print(f"{name}@{version}")
        return

    if not entries:
        print("🌊 No packages installed yet.")
        return

    for line in common.list_columns(entries, columns=LIST_COLUMNS):
        print(f"🌊 {line}")


# -------------------- search --------------------

def handle_search(query, budget=None, all_packages=False, as_json=False):

    # 远程搜索索引里的所有包名，匹配查询词。
    # 默认走 GitHub API 读 infosource，设了索引镜像时读镜像自己的清单。
    # 清单只有一份（平台标签在记录名里），所以这里不需要知道架构。
    # all_packages=True 时不看查询词，直接列全部（图形界面的「浏览」页用）。

    document = _snapshot(budget)
    if document is not None:
        names = indexcache.names(document)
        return _emit_search(names, query, all_packages, as_json,
                            indexcache.alias_table(document))

    api_url = domains.index_list_url()

    try:
        resp = requests.get(api_url, timeout=_to(budget or _fallback()),
                            headers=github_api_headers(api_url),
                            **tls.request_kwargs())
        if resp.status_code != 200:
            print(f"{RED_BOLD}🌊 Error: Cannot fetch package list.{RESET}")
            # 用镜像时 api_url 里带凭据，直接打印等于把密码写进终端记录
            print(f"{RED_BOLD}🌊 URL: {domains.redact_url(api_url)}{RESET}")
            sys.exit(1)
    except Exception as e:
        # 证书失败要分类说，别只甩一句 SSL error；认不出才原样打印
        explained = tls.explain(e, api_url)
        if explained is None:
            print(f"{RED_BOLD}🌊 Error: {e}{RESET}")
        else:
            print(f"{RED_BOLD}🌊 Error: {explained[0]}{RESET}")
            for index, line in enumerate(explained[1]):
                prefix = "🌊 Next      " if index == 0 else "🌊           "
                print(f"{RED_BOLD}{prefix}{line}{RESET}")
        sys.exit(1)

    names = [name for name in domains.listing_names(resp.text, dirs_only=True) if name]
    alias_table = {}
    for alias, package in catalog.fetch_aliases(budget).items():
        alias_table.setdefault(package, []).append(alias)
    return _emit_search(names, query, all_packages, as_json, alias_table)


def _emit_search(names, query, all_packages, as_json, alias_table=None):

    matched_via = {}
    if all_packages:
        matches = list(names)
    else:
        query_lower = query.lower()
        matches = []
        for name in names:
            if query_lower in name.lower():
                matches.append(name)
                continue
            for alias in (alias_table or {}).get(name, ()):
                if query_lower in alias.lower():
                    matches.append(name)
                    matched_via[name] = alias
                    break

    if as_json:
        payload = {"query": query, "all": all_packages, "packages": matches}
        print(json.dumps(payload, indent=2, ensure_ascii=False))
        return

    if not matches:
        print(f"🌊 No packages found matching '{query}'")
        return

    if all_packages:
        print(f"🌊 All {len(matches)} package(s) in the index:")
    else:
        print(f"🌊 Found {len(matches)} package(s) matching '{query}':")
    for pkg in matches:
        alias = matched_via.get(pkg)
        suffix = f" (alias: {alias})" if alias else ""
        print(f"🌊 - {pkg}{suffix}")


# -------------------- status --------------------
#
# `wave status` 是「本机装了什么的完整清单」：只读本地（收据 + 目录），**不发请求**。
# 与 `wave list` 的分工：list 只回答「装了什么、什么版本」，给人看一眼；
# status 还要回答「装在哪、多大、什么时候装的、是用户装的还是被依赖带进来的、
# 谁依赖它」—— 这些是图形界面（WaveUI）画详情页需要的。
#
# 为什么单独一条命令而不是给 list 加旗标：list 的输出形状（两列、--raw 一行一个）
# 已经被脚本依赖，往里塞十几个字段会让两种用途互相牵制。

STATUS_KIND_PACKAGE = "pkg"
STATUS_KIND_DEPENDENCY = "dep"


def _dir_size(path):
    # 目录体积。几百 MB 的树走一遍大约 0.4 秒，比另存一份索引更划算，
    # 也避免「索引与实际磁盘不一致」。
    total = 0
    for root, _dirs, files in os.walk(path):
        for name in files:
            try:
                total += os.path.getsize(os.path.join(root, name))
            except OSError:
                continue
    return total


def _linked_version(payload_root_path, name):
    # 不带版本号的链接指向哪个版本：读出链接目标，再相对 payload 根取第二段。
    # 链接可能是 <根>/Shore/<名>/<版本>/<可执行文件>（binary）或
    # <根>/Shore/<名>/<版本>/bin/<可执行文件>（tree），两种都归到 <版本>。
    for directory in (bin_dir(), sbin_dir()):
        link = directory / name
        try:
            if not link.is_symlink():
                continue
            target = link.resolve()
        except OSError:
            continue
        try:
            parts = target.relative_to(payload_root_path.resolve()).parts
        except ValueError:
            continue
        return parts[1] if len(parts) >= 2 else None
    return None


def _installing_user(version_dir, note):
    """谁装的：收据里的字段优先；旧收据没有它时退回目录属主。

    旧版本的收据没有 installed_by_user（0.1.5 才加），但文件的属主就是当时
    写它的用户，所以 owner 是一个可靠的近似 —— 比显示「未知」有用得多。
    """
    user = (note or {}).get("installed_by_user")
    if user:
        return str(user)
    try:
        import pwd
        return pwd.getpwuid(version_dir.stat().st_uid).pw_name
    except (ImportError, KeyError, OSError):
        return None


def _installed_at(version_dir, note):
    if note and note.get("installed_at"):
        return note["installed_at"]
    try:
        stamp = version_dir.stat().st_mtime
    except OSError:
        return None
    import datetime
    return datetime.datetime.fromtimestamp(stamp, datetime.timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ")


def build_status():
    """扫描安装树，返回 status 的 JSON 结构（纯本地，不发请求）。"""
    import receipt

    payload_root_path = PAYLOAD
    entries = []

    names = sorted(entry.name for entry in payload_root_path.iterdir() if entry.is_dir()) \
        if payload_root_path.exists() else []

    # 第一遍：读全部收据。分两遍是因为「某个条目算软件包还是依赖」要看别的收据
    # 有没有把它写进 deps —— 单个包的收据里没有反向依赖。
    notes = {}
    dependency_names = set()
    for name in names:
        versions = {}
        for version_dir in sorted((payload_root_path / name).iterdir()):
            if not version_dir.is_dir():
                continue
            note = receipt.read_note(version_dir)
            if note:
                versions[version_dir.name] = note
                for dep in note.get("deps") or []:
                    dependency_names.add(str(dep).split("@", 1)[0])
        notes[name] = versions

    for name in names:
        versions = notes[name]
        version_dirs = sorted(
            entry.name for entry in (payload_root_path / name).iterdir() if entry.is_dir()
        )
        if not version_dirs:
            continue
        ordered = sort_versions(version_dirs)
        newest = ordered[-1]
        note = versions.get(newest) or {}

        if note.get("requested") is True:
            kind = STATUS_KIND_PACKAGE
        elif note:
            kind = STATUS_KIND_DEPENDENCY
        else:
            # 没有收据的旧条目：被别的包写进 deps 的算依赖，其余按软件包显示。
            kind = STATUS_KIND_DEPENDENCY if name in dependency_names else STATUS_KIND_PACKAGE

        bottle = note.get("bottle") or {}
        source = bottle.get("url") or ""
        if source:
            source = domains.redact_url(source)

        linked_version = _linked_version(payload_root_path, name)
        path = payload_root_path / name / newest

        entries.append({
            "name": name,
            "version": newest,
            "versions": ordered,
            "kind": kind,
            "requested": bool(note.get("requested")),
            "installed_at": _installed_at(path, note),
            "arch": note.get("arch"),
            "tree": bool(note.get("tree")),
            "linked": linked_version is not None,
            "linked_version": linked_version,
            "commands": [str(value) for value in (note.get("commands") or [])],
            "deps": [str(value) for value in (note.get("deps") or [])],
            "path": str(path),
            "size_bytes": _dir_size(path),
            "file": bottle.get("file") or "",
            "sha256": bottle.get("sha256") or "",
            "source": source,
            "installed_by": note.get("installed_by"),
            "installed_by_user": _installing_user(path, note),
        })

    return {"prefix": str(PREFIX), "packages": entries}


def handle_status(as_json=False, raw=False):

    # 默认给人看：一行一个 name@version，后面跟「类型 + 安装时间」。
    # --json 给图形界面与脚本；--raw 只打 name@version（与 list --raw 同形）。

    status = build_status()
    entries = status["packages"]

    if as_json:
        print(json.dumps(status, indent=2, ensure_ascii=False))
        return

    if raw:
        for entry in entries:
            print(f"{entry['name']}@{entry['version']}")
        return

    if not entries:
        print("🌊 No packages installed yet.")
        return

    for entry in entries:
        marker = "*" if entry["kind"] == STATUS_KIND_PACKAGE else " "
        installed_at = (entry["installed_at"] or "")[:10]
        print(f"🌊{marker} {entry['name']}@{entry['version']}  {installed_at}")

    print("🌊 * = installed by you; unmarked entries are dependencies")


def handle_status_command(input_string):

    # `wave status [--json|--raw]`。旗标自己解析：status 是只读命令，
    # 与 list 一样不接 -s（它存在的目的就是打印）。

    words = input_string.split()
    rest = words[2:]
    as_json = False
    raw = False
    for word in rest:
        name = flags.flag_name(word)
        if name == "--json":
            as_json = True
        elif name == "--raw":
            raw = True
        elif name.startswith("-") and name != "-":
            description = flags.describe(name)
            if description:
                print(f"{YELLOW}🌊 Warning: {description}; ignored.{RESET}")
            else:
                print(f"{YELLOW}🌊 Warning: unknown flag '{name}' ignored.{RESET}")
    handle_status(as_json=as_json, raw=raw)


# -------------------- info --------------------

# -------------------- info 的输出格式 --------------------
#
# 三条机器可读格式共用一份数据，字段名与 `wave info` 的标签一一对应；
# --raw 例外，它给的是索引里的 @common 原文，用来回答「这个作者名哪来的」。

INFO_FORMATS = ("json", "yaml", "toml", "raw")


def info_fields(pkg_name, remote, installed_versions, available_versions, min_os=None,
                version=None):
    remote = remote or {}
    version = version or {}
    fields = {
        "name": pkg_name,
        "author": remote.get("aut"),
        "description": remote.get("des"),
        "homepage": remote.get("hom"),
        "license": remote.get("lic"),
        "installed": list(installed_versions),
        "available": list(available_versions),
        "latest": available_versions[0] if available_versions else None,
    }
    # 实验性字段：没声明就不出现，让 json / yaml / toml 三种输出保持一致
    if min_os:
        fields["min_os"] = min_os
    # 图形界面/脚本需要的字段。@common 与最新版记录都可能带，版本记录优先 ——
    # 同一个包不同版本的 url/sha256 本来就不同，展示的必须是「最新版」那一份。
    for key in ("bin_name", "url", "file", "sha256"):
        value = version.get(key) or remote.get(key)
        if value:
            fields[key] = value
    deps = version.get("deps")
    if deps is None:
        deps = remote.get("deps")
    if deps is not None:
        fields["deps"] = list(deps)
    if remote.get("aliases"):
        fields["aliases"] = sorted(remote["aliases"])
    return fields


def info_as_json(fields):
    return json.dumps(fields, indent=2, ensure_ascii=False)


def info_as_yaml(fields):
    # 标量一律走 json.dumps：JSON 的字符串写法是合法的 YAML 标量，
    # 这样引号、冒号、换行都不用自己处理。
    lines = []
    for key, value in fields.items():
        if value is None:
            continue
        if isinstance(value, list):
            if not value:
                lines.append(f"{key}: []")
                continue
            lines.append(f"{key}:")
            for item in value:
                lines.append(f"  - {json.dumps(item, ensure_ascii=False)}")
        else:
            lines.append(f"{key}: {json.dumps(value, ensure_ascii=False)}")
    return "\n".join(lines)


def info_as_toml(fields):
    lines = []
    for key, value in fields.items():
        if value is None:
            continue
        if isinstance(value, list):
            rendered = ", ".join(json.dumps(item, ensure_ascii=False) for item in value)
            lines.append(f"{key} = [{rendered}]")
        else:
            lines.append(f"{key} = {json.dumps(value, ensure_ascii=False)}")
    return "\n".join(lines)


def render_info(output_format, pkg_name, remote, record_text,
                installed_versions, available_versions, min_os=None, version=None):
    if output_format == "raw":
        # 索引里没有这条记录时没什么可打印的。打印空行等于让人以为「这条记录是空的」，
        # 而实际原因是「压根没有这条记录」—— 两者要分清楚。
        if record_text is None:
            print(f"{RED_BOLD}🌊 Error: {pkg_name} has no @common record in the index.{RESET}")
            steplog.hint_line(f"{GREEN}wave info {pkg_name} --json{RESET} prints what is available",
                              first=True)
            sys.exit(1)
        return record_text

    fields = info_fields(pkg_name, remote, installed_versions, available_versions,
                         min_os, version)
    if output_format == "json":
        return info_as_json(fields)
    if output_format == "yaml":
        return info_as_yaml(fields)
    return info_as_toml(fields)


def handle_info(pkg_name, output_format=None, budget=None):

    # 先扫描本地 bin 目录，已安装则输出本地信息；
    # 未安装则拉远程 @common 文件。

    # 别名（_<包名>@common 的 aliases 字段）在输入解析这一层就换成规范包名：
    # 之后扫 Shore、读索引、显示 Name 都用规范名，别名不会成为第二个身份。
    pkg_name = catalog.resolve_alias(pkg_name, budget)

    arch = get_arch()

    # 1. 扫描 <根>/Shore/<包名>，找出所有该包的已安装版本
    # （每个版本对应一个 <版本号> 子目录）
    installed_versions = []
    package = PAYLOAD / pkg_name
    if package.is_dir():
        installed_versions = [entry.name for entry in package.iterdir() if entry.is_dir()]

    installed_versions = sort_versions(installed_versions)

    # 2. 拉取远程 @common
    remote, record_text = fetch_remote_info(pkg_name, arch, budget,
                                           want_text=(output_format == "raw"))

    # 3. 拉取远程所有可安装版本
    available_versions = fetch_remote_versions(pkg_name, arch, budget)
    available_versions = sort_versions(available_versions)

    # 3.1 最新版记录：min_os 与图形界面要的 url / file / sha256 / deps 都在这一份里。
    # 拉不到时是空字典，三种格式化输出去掉这些字段，与字段尚未普及的现状一致。
    version_fields = {}
    if available_versions:
        version_fields = fetch_version_record(pkg_name, arch, available_versions[0], budget)
    min_os = version_fields.get("min_os")

    # 3.2 完全查不到：既没装、索引里也没有这条记录与版本记录。之前只打两行
    # 「Name / Installed versions: None」，看起来像「包存在但没装」，
    # 与「压根没有这个包」分不开。
    # 只改人读的输出：--json / --yaml / --toml 是给脚本和图形界面的，结构要保持；
    # --raw 在 render_info 里已经单独报错。
    if output_format is None and not (remote or installed_versions or available_versions):
        names = _index_names(budget)
        if names is None:
            steplog.fail(f"{pkg_name} is not installed, and the index could not be read",
                         hint=["check the network and any --proxy setting, then retry",
                               "list every match for part of a name: wave search <part of a name>"],
                         code=errorcode.NETWORK)
        folded = {name.casefold() for name in names}
        if pkg_name.casefold() not in folded:
            hints = []
            close = closest_name(pkg_name, names)
            if close:
                hints.append(f"did you mean `{close}`?  try: wave info {close}")
            hints.append(f"the name was checked against all {len(names)} package name(s) "
                         f"in the index, so this is not a network or mirror problem")
            hints.append("list every match for part of a name: wave search <part of a name>")
            steplog.fail(f"{pkg_name} is not in the index", hint=hints,
                         code=errorcode.NOT_FOUND)
        steplog.fail(f"the index has no record or version list for {pkg_name}",
                     hint=["if every package is like this, the mirror has not generated "
                           "its versions lists yet (see docs/MIRROR-SETUP.md)"],
                     code=errorcode.NOT_FOUND)

    # 4. 输出
    if output_format:
        text = render_info(output_format, pkg_name, remote, record_text,
                           installed_versions, available_versions, min_os,
                           version_fields)
        if text is not None:
            print(text)
        return

    print(f"🌊 Name:               {pkg_name}")

    if remote:
        print(f"🌊 Author:             {remote.get('aut', 'Unknown')}")
        print(f"🌊 Description:        {remote.get('des', 'No description')}")
        if remote.get("hom"):
            print(f"🌊 Homepage:           {remote.get('hom')}")
        if remote.get("aliases"):
            print(f"🌊 Aliases:            {', '.join(sorted(remote['aliases']))}")

    if installed_versions:
        print(f"🌊 Installed versions: {installed_versions[0]}")
        for ver in installed_versions[1:]:
            print(f"                       {ver}")
    else:
        print("🌊 Installed versions: None")

    if available_versions:
        print(f"🌊 Available versions: {available_versions[0]}")
        for ver in available_versions[1:]:
            print(f"                       {ver}")

    # 实验性（MacWave 4.3 转正）：只在索引真的声明了才打印，缺字段的包与以前一致
    if min_os:
        print(f"🌊 Requires macOS:     {min_os} or later")


# -------------------- 入口 --------------------

def parse_info_arguments(words):
    """返回 (其余参数, 输出格式或 None)。

    四种格式互斥：同时给两个就报错，而不是悄悄挑一个 —— 「哪个生效」不该靠猜。
    """
    import timeouts

    chosen = []
    operands = []
    skip_next = False
    for word in words:
        if skip_next:
            skip_next = False          # 这是上一个超时旗标的值，不是包名
            continue
        if not word.startswith("-"):
            operands.append(word)
            continue
        name = flags.flag_name(word)
        if name.startswith("--") and name[2:] in INFO_FORMATS:
            chosen.append(name[2:])
        elif name in timeouts.FLAG_FIELDS:
            # 三档超时是全局旗标，由 _budget() 处理；这里只是跳过，
            # 不能当成「未知选项」—— 那会让 wave info 与其它命令不一致。
            if "=" not in word:
                skip_next = True       # --max-time 1min 的空格写法
        else:
            print(f"{RED_BOLD}🌊 Error: unknown option {word}{RESET}")
            steplog.hint_line("wave info accepts --json, --yaml, --toml or --raw",
                              first=True)
            sys.exit(1)

    if len(chosen) > 1:
        given = ", ".join(f"--{name}" for name in chosen)
        print(f"{RED_BOLD}🌊 Error: choose one output format, got: {given}{RESET}")
        steplog.hint_line("--json, --yaml, --toml and --raw are mutually exclusive",
                          first=True)
        sys.exit(1)

    return operands, (chosen[0] if chosen else None)


# 这三个命令以前把超时写死成 30 秒：`wave search jq --max-time=2min` 既不生效、
# 也不报错 —— 旗标被静默吞掉是最难查的一类问题。现在与 install 走同一套三档超时。
def _to(value):
    """Budget 或裸秒数都能喂给 requests。"""
    return value.request_timeout if hasattr(value, "request_timeout") else value


def _fallback():
    import timeouts
    return timeouts.Budget().start()


def _budget(input_string):
    import common

    # 三档超时与 install 走同一个入口，所以「值不合法」的报错与退出码也一样
    budget = common.parse(input_string).timeouts
    budget.start()
    return budget


def handle_info_command(input_string):

    # 解析完整输入字符串（如 "wave info ldid"），分派到 list / search / info

    words = input_string.split()
    if len(words) < 2:
        print(f"{RED_BOLD}🌊 Error: Missing subcommand.{RESET}")
        sys.exit(1)

    subcommand = words[1].lower()

    # 只解析一次：三个子命令共用同一条命令行的时限
    budget = _budget(input_string)

    if subcommand == "list":
        # `--raw` 之前，list 一个旗标都不认，多余的字被静默忽略；
        # 现在它有了自己的旗标，拼错也得说出来，否则 `wave list --raww`
        # 会安静地打出普通输出，人以为 -raw 生效了。
        rest = words[2:]
        given = set()
        for word in rest:
            name = flags.flag_name(word)
            if not name.startswith("-") or name == "-":
                continue
            if name in ("--raw", "--json"):
                given.add(name)
                continue
            description = flags.describe(name)
            if description:
                print(f"{YELLOW}🌊 Warning: {description}; ignored.{RESET}")
            else:
                print(f"{YELLOW}🌊 Warning: unknown flag '{name}' ignored.{RESET}")
        handle_list(budget, raw="--raw" in given, as_json="--json" in given)
    elif subcommand == "search":
        # `--all` 不要求关键词（列全部）；`--json` 输出结构化结果。
        # 除旗标外的第一个词是查询词，其余多余的字与以前一样忽略。
        query = ""
        all_packages = False
        as_json = False
        for word in words[2:]:
            name = flags.flag_name(word)
            if name == "--all":
                all_packages = True
            elif name == "--json":
                as_json = True
            elif name.startswith("-") and name != "-":
                description = flags.describe(name)
                if description:
                    print(f"{YELLOW}🌊 Warning: {description}; ignored.{RESET}")
                else:
                    print(f"{YELLOW}🌊 Warning: unknown flag '{name}' ignored.{RESET}")
            elif not query:
                query = word
        if not all_packages and not query:
            print(f"{RED_BOLD}🌊 Error: Missing search query.{RESET}")
            steplog.hint_line(
                f"{GREEN}wave search <keyword>{RESET} or {GREEN}wave search --all{RESET}",
                first=True)
            sys.exit(1)
        handle_search(query, budget, all_packages=all_packages, as_json=as_json)
    elif subcommand == "info":
        # 容忍 <包名>@<版本号> 这种写法；--json 之类的输出格式会被挑出来
        operands, output_format = parse_info_arguments(words[2:])
        pkg_name = operands[0].partition("@")[0] if operands else ""
        if not pkg_name:
            print(f"{RED_BOLD}🌊 Error: Missing package name.{RESET}")
            steplog.hint_line(f"{GREEN}wave info <name> [--json|--yaml|--toml|--raw]{RESET}",
                              first=True)
            sys.exit(1)
        handle_info(pkg_name, output_format, budget)
    else:
        print(f"{RED_BOLD}🌊 Error: Unknown subcommand '{subcommand}'.{RESET}")
        sys.exit(1)


if __name__ == "__main__":
    input_string = " ".join(sys.argv[1:])
    handle_info_command(input_string)
