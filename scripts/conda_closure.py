#!/usr/bin/env python3

# conda_closure.py
# 解析 conda-forge 上一个包的依赖闭包，把每条依赖的索引记录写好、产物下齐。
#
# 为什么需要：conda 包的 `depends` 是一组带版本约束的名字，而 Summerwave 的每棵
# 树只放一个包 —— 依赖要各自成为一条 kind=deps 的记录，各有自己的产物。
# 手工做这件事（cmake 有 10 条直接依赖、闭包二十几条）既慢又容易漏，漏了的表现是
# `prepare_bottle` 报 "not provided by staging tree: @rpath/libssl.3.dylib"。
#
# 形态：**只准备、不打包**。它写记录 + 下产物，之后照旧
# `prepare_bottle.py --kind pkg --name <包>` 打目标包。分开是因为依赖只在
# relocate 时用到，从来不单独出 bottle（除了第一次要上传它们的产物）。
#
# 用法：
#   python3 scripts/conda_closure.py --name cmake --version 4.5.1 \
#       --infosource /tmp/cb/index --cache /tmp/cb/cache
#   python3 scripts/conda_closure.py --name cmake --dry-run
#
# 已存在于 infosource 里且满足约束的记录会被**复用**（不下载、不改写）：索引是
# 事实来源，工具不该因为「顺手」就把别人写好的记录换成自己的。

import argparse
import json
import os
import sys
import urllib.request
from pathlib import Path

API = "https://api.anaconda.org/package/conda-forge"
MIRROR = "https://mirrors.ustc.edu.cn/anaconda/cloud/conda-forge"
CHANNEL = "https://conda.anaconda.org/conda-forge"

def conda_subdir(arch, os_name="macos"):
    """把我们的标签翻成 conda 的 subdir。

    macOS 上：`amd64` 在 conda 里叫 `osx-64`（不是 `osx-amd64`）；Linux 上：
    `amd64` 是 `linux-64`、`arm64` 是 `linux-aarch64`。词表差异很隐蔽：写错的表现是
    「一个包都找不到」，看起来像 API 出问题。
    """
    table = {
        "macos": {"arm64": "osx-arm64", "amd64": "osx-64"},
        "linux": {"arm64": "linux-aarch64", "amd64": "linux-64"},
    }
    return table.get(os_name, table["linux"]).get(arch, arch)


# 虚拟包：由内核 / 系统 / 架构提供，永远不成为真实依赖。一律以双下划线开头 ——
# 逐个列举必然漏（`__win` 就是这样撞出来的 404）。
VIRTUAL_PREFIX = "__"


# -------------------- 版本约束 --------------------

def _expand_wildcard(want):
    """`23.*` → [(">=", "23"), ("<", "24")]；`1.2.*` → [(">=", "1.2"), ("<", "1.3")]。

    conda 的通配版本不是「等于 `23.*` 这个字符串」—— 直接按字符串比会对不上任何
    真实版本（zig 的 `libcxx 23.*` 就这样报过 "no libcxx satisfying '23.*'"）。
    """
    head = want[:-2]
    parts = head.split(".")
    try:
        parts[-1] = str(int(parts[-1]) + 1)
    except ValueError:
        return [("==", want)]
    return [(">=", head), ("<", ".".join(parts))]


def parse_constraint(text):
    """`>=1.0.8,<2.0a0` → [(op, "1.0.8"), (op, "2.0a0")]。认不出时返回 []。"""
    parts = []
    for piece in text.split(","):
        piece = piece.strip()
        for op in (">=", "<=", "==", "!=", ">", "<"):
            if piece.startswith(op):
                value = piece[len(op):].strip()
                if value.endswith(".*"):
                    parts.extend(_expand_wildcard(value))
                else:
                    parts.append((op, value))
                break
        else:
            if piece.endswith(".*"):
                parts.extend(_expand_wildcard(piece))
            elif piece:
                parts.append(("==", piece))
    return parts


def _key(text):
    """把 conda 版本号换成可比较的元组。

    只做本用途需要的部分：数字段按整数比，`1.0a0` 这类预发布后缀降级到比正版小。
    不引 packaging —— 它是客户端运行时依赖，构建脚本不该再多背一个。
    """
    main, _, suffix = text.partition("a") if "a" in text.split("_")[0] else (text, "", "")
    numbers = []
    for piece in main.replace("-", ".").split("."):
        digits = "".join(ch for ch in piece if ch.isdigit())
        numbers.append(int(digits) if digits else 0)
    while len(numbers) < 4:
        numbers.append(0)
    return (tuple(numbers), 0 if suffix else 1)


def satisfies(version, constraints):
    for op, want in constraints:
        left, right = _key(version), _key(want)
        if op == ">=" and not left >= right:
            return False
        if op == "<=" and not left <= right:
            return False
        if op == ">" and not left > right:
            return False
        if op == "<" and not left < right:
            return False
        if op == "==" and not left == right:
            return False
        if op == "!=" and left == right:
            return False
    return True


# -------------------- 取 conda-forge 的元数据 --------------------

_CACHE = {}


def fetch_package(name):
    """读一个包的元数据，进程内只读一次。

    闭包里同一个包会被反复问到（ncurses 被 readline 与 cmake 各问一次、libcxx 被
    十几个包问到），每次重新走一遍 api.anaconda.org 既慢又容易撞超时。
    网络抖动重试三次：这个 API 偶发 30 秒无响应。
    """
    if name in _CACHE:
        return _CACHE[name]
    url = f"{API}/{name}"
    last = None
    for attempt in range(3):
        try:
            with urllib.request.urlopen(url, timeout=45) as response:
                _CACHE[name] = json.load(response)
                return _CACHE[name]
        except Exception as error:                 # noqa: BLE001
            last = error
            if attempt < 2:
                import time
                time.sleep(3)
    sys.exit(f"🌊 Error: cannot read {url}: {last}")


def candidates(document, arch, os_name="macos"):
    """某个包在 osx-arm64（或指定架构）上的全部版本，版本高的在前。"""
    subdir = conda_subdir(arch, os_name)
    files = [f for f in document.get("files", [])
             if f.get("attrs", {}).get("subdir") in (subdir, "noarch")]
    # 同一个版本可能有多个 build，取 build number 最大的那个。
    # 版本必须按**数值**比，不能按字符串：字符串序里 "1.6.1" 排在 "1.25.2" 后面，
    # 于是 skopeo 会「最新版」拿到 1.6.1（2026-12-04 实测）。
    files.sort(key=lambda f: (_key(f.get("version", "")),
                              f.get("attrs", {}).get("build_number", 0)))
    seen, ordered = set(), []
    for item in reversed(files):
        version = item.get("version", "")
        if version in seen:
            continue
        seen.add(version)
        ordered.append(item)
    return ordered


UNSTABLE_MARKERS = ("dev", "rc", "alpha", "beta", "pre")


def _unstable(version):
    lowered = version.lower()
    return any(marker in lowered for marker in UNSTABLE_MARKERS)


def pick(document, constraints, arch, prefer=(), os_name="macos"):
    """满足约束的最高**稳定**版本；没有稳定版才退回预发布；都没有返回 None。

    稳定版优先不是洁癖：conda-forge 上 `libcxx >=22` 会命中 `24.0.0.dev2`，
    那是给 CI 试的构建，拿它当用户机器上的 C++ 运行库不合适。
    """
    # 先看「索引里已经有产物的版本」：同一个包在 arm64 上装的是 1.22.2，amd64 就不该
    # 跳到刚上传、镜像还没有的 1.22.3。跨架构版本一致也让用户的 @版本 写法通用。
    if prefer:
        for item in candidates(document, arch, os_name):
            version = item.get("version", "")
            if version in prefer and satisfies(version, constraints):
                return item

    fallback = None
    for item in candidates(document, arch, os_name):
        version = item.get("version", "")
        if not satisfies(version, constraints):
            continue
        if _unstable(version):
            fallback = fallback or item
            continue
        return item
    return fallback


# -------------------- 记录 --------------------

def record_path(infosource, name, version, arch, os_name="macos"):
    return infosource / name / f"_{name}@{version}.{os_name}-{arch}"


def existing_versions(infosource, name, arch, os_name="macos"):
    return sorted(p.name for p in (infosource / name).glob(f"_{name}@*.{os_name}-{arch}"))


def write_record(infosource, name, item, deps, arch, kind, os_name="macos"):
    directory = infosource / name
    directory.mkdir(parents=True, exist_ok=True)
    filename = item["basename"].split("/", 1)[-1]
    body = (f'sha256: "{item["sha256"]}"\n'
            f'file: "{filename}"\n'
            f'url: "{CHANNEL}/{item["basename"]}"\n')
    # 契约（CONTRACT.md）：同一个字段跨行只声明一次，后面的行把引号对齐到第一行。
    # conda 的 depends 里同一个名字可能写两遍（readline 就列了两条 ncurses），去重。
    for index, dep in enumerate(dict.fromkeys(deps)):
        prefix = "deps: " if index == 0 else "      "
        body += f'{prefix}"{dep}"\n'
    body += 'relocated: "loader_path"\n'
    record_path(infosource, name, item["version"], arch, os_name).write_text(body, encoding="utf-8")

    common = directory / f"_{name}@common"
    if not common.is_file():
        meta = item.get("attrs", {})
        key = "bin_name" if kind == "pkg" else "dep_name"
        common.write_text(
            f'kind: "{kind}"\n'
            f'des: "{meta.get("summary") or (name + " (conda-forge build)")}"\n'
            f'hom: "{meta.get("home") or "https://conda-forge.org"}"\n'
            f'lic: "{meta.get("license") or "unknown"}"\n'
            f'aut: "{meta.get("author") or "conda-forge"}"\n'
            f'{key}: "{name}"\n', encoding="utf-8")


# -------------------- 下载 --------------------

def download(name, item, cache, arch):
    # 缓存名必须是 `{包名}@{版本}.{arch}-{上游文件名}`：prepare_bottle 按这个约定找，
    # 对不上就自己回上游直连。从文件名切包名是错的 —— `ca-certificates-…` 切出 "ca"、
    # `c-ares-…` 切出 "c"，于是这两个包会被重复下载一遍。
    cache.mkdir(parents=True, exist_ok=True)
    filename = item["basename"].split("/", 1)[-1]
    target = cache / f'{name}@{item["version"]}.{arch}-{filename}'
    if target.is_file() and target.stat().st_size == item["size"]:
        return target, "cached"
    partial = target.with_name(target.name + ".part")
    url = f'{MIRROR}/{item["basename"]}'
    try:
        with urllib.request.urlopen(url, timeout=120) as response, partial.open("wb") as out:
            while True:
                chunk = response.read(1 << 20)
                if not chunk:
                    break
                out.write(chunk)
    except Exception as error:                     # noqa: BLE001
        partial.unlink(missing_ok=True)
        return None, f"download failed: {error}"
    partial.replace(target)
    return target, "downloaded"


# -------------------- 主流程 --------------------

def resolve(name, arch, version="", infosource=None, os_name="macos"):
    """返回 [(name, version, item, deps)]，从目标包自己开始，按拓扑序（依赖在前）。"""
    document = fetch_package(name)
    if not document.get("files"):
        sys.exit(f"🌊 Error: conda-forge has no package {name!r}")
    if version:
        item = pick(document, [("==", version)], arch, os_name=os_name)
        if item is None:
            sys.exit(f"🌊 Error: no {name} {version} for {arch}")
    else:
        item = candidates(document, arch, os_name)[0]

    resolved, order, visiting = {}, [], set()

    def walk(item, depth, package_name):
        key = (package_name, item["version"])
        if key in resolved or key in visiting:
            return
        visiting.add(key)
        deps = []
        for raw in item.get("attrs", {}).get("depends") or []:
            # conda 的依赖串有三种写法：
            #   `name >=1.0,<2.0a0`      版本区间
            #   `name 3.54.1 h34a968b_101`  精确版本 + build 串（无操作符）
            #   `name`                    不约束
            # 空格后面可能跟着一个 build 串，那不是版本表达式 —— 不切掉它，
            # `==3.54.1 h34a968b_101` 会被当成一个版本号，然后「找不到」。
            pieces = raw.split()
            dep_name = pieces[0]
            if dep_name.startswith(VIRTUAL_PREFIX):
                continue
            # conda 的 metapackage（`_openmp_mutex`、`_libgcc_mutex` …）是给 solver 读的，
            # 包里只有一个 0 字节占位文件，运行时没有它 —— 写成 deps 记录只会得到一棵
            # 空树（还会和真库同名冲突：`_openmp_mutex/lib/libgomp.so.1` 是 0 字节）。
            if dep_name.startswith("_"):
                continue
            constraint = pieces[1] if len(pieces) > 1 else ""
            constraints = parse_constraint(constraint)
            document = fetch_package(dep_name)
            prefer = set()
            if infosource is not None:
                # 不限架构：目的是「与别的架构已经发布的那一版对齐」。
                prefer = {p.name.split("@")[1].split(".macos-")[0].split(".linux-")[0]
                          for p in (Path(infosource) / dep_name).glob(f"_{dep_name}@*.*-*")}
            dep_item = pick(document, constraints, arch, prefer, os_name)
            if dep_item is None:
                sys.exit(f"🌊 Error: no {dep_name} satisfying {constraint!r} for {arch}")
            walk(dep_item, depth + 1, dep_name)
            deps.append(f'{dep_name}@{dep_item["version"]}')
        visiting.discard(key)
        resolved[key] = deps
        order.append((package_name, item["version"], item, deps))

    walk(item, 0, name)
    return order


def collapse_versions(order):
    """同一个包在闭包里出现多个版本时只留最高的那个，并把引用改过去。

    为什么必须做：stage 里同时摆 `Shore/libzlib/1.2.13/lib/libz.1.dylib` 与
    `Shore/libzlib/1.3.2/lib/libz.1.dylib` 时，重定位看到「同名两份」会拒绝出包
    （gnupg 就这么撞上过）。conda 的 solver 也只装一个版本。
    """
    best = {}
    for name, version, item, _deps in order:
        if name not in best or _key(version) > _key(best[name][1]):
            best[name] = (name, version, item, _deps)
    dropped = [(n, v, best[n][1]) for n, v, _i, _d in order if v != best[n][1]]
    if dropped:
        for name, old, new in sorted(set(dropped)):
            print(f"🌊 note   {name}: {old} → {new}（闭包里只留一个版本）")
    result = []
    for name, version, item, deps in order:
        if version != best[name][1]:
            continue
        rebuilt = []
        for ref in deps:
            dep_name, _, dep_version = ref.partition("@")
            rebuilt.append(f"{dep_name}@{best[dep_name][1] if dep_name in best else dep_version}")
        result.append((name, version, item, rebuilt))
    return result


def _same_version_builds(name, version, arch, skip_basename, os_name="macos"):
    document = fetch_package(name)
    subdir = conda_subdir(arch, os_name)
    found = [f for f in document.get("files", [])
             if f.get("version") == version
             and f.get("attrs", {}).get("subdir") == subdir
             and f.get("basename") != skip_basename]
    found.sort(key=lambda f: f.get("attrs", {}).get("build_number", 0), reverse=True)
    return found


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Resolve a conda-forge dependency closure into index records.")
    parser.add_argument("--name", required=True)
    parser.add_argument("--version", default="", help="default: latest")
    parser.add_argument("--arch", default="arm64", choices=("arm64", "amd64"))
    parser.add_argument("--os", default="macos", choices=("macos", "linux"),
                        help="target platform (conda subdir family)")
    parser.add_argument("--infosource", default="", help="where to write records")
    parser.add_argument("--cache", default="", help="download payloads here")
    parser.add_argument("--dry-run", action="store_true", help="print the closure only")
    parser.add_argument("--skip-self", action="store_true",
                        help="do not write a record for the root package itself")
    args = parser.parse_args(argv)

    order = collapse_versions(resolve(args.name, args.arch, args.version, args.infosource,
                                      os_name=args.os))
    if args.dry_run or not args.infosource:
        print(f"🌊 {len(order)} package(s) in the closure (dependencies first):")
        for name, version, item, deps in order:
            print(f"   {name}@{version}  {item['size']:>10} B  deps={len(deps)}")
        return 0

    infosource = Path(args.infosource)
    cache = Path(args.cache) if args.cache else None
    written = reused = 0
    for name, version, item, deps in order:
        is_root = name == args.name and version == order[-1][1] if args.version else name == args.name
        if is_root and args.skip_self:
            continue
        if record_path(infosource, name, version, args.arch, args.os).is_file():
            print(f"🌊 reuse  {name}@{version}（记录已存在）")
            reused += 1
            continue
        if cache is None:
            write_record(infosource, name, item, deps, args.arch,
                         "pkg" if is_root else "deps", args.os)
            print(f"🌊 record {name}@{version}（未下载）")
            written += 1
            continue
        target, status = download(name, item, cache, args.arch)
        if target is None and "404" in status:
            # 镜像常常落后于 conda-forge 的 repodata：最新那个 build 官方有、镜像
            # 还没有（zlib 1.3.2 的 _4 就是这样）。同版本的旧 build 内容等价，
            # 换一个能下到的即可。
            for alternative in _same_version_builds(name, version, args.arch,
                                                    item["basename"], args.os):
                target, status = download(name, alternative, cache, args.arch)
                if target is not None:
                    print(f"🌊 note   {name}@{version}: 换用 {alternative['basename'].split('/')[-1]}")
                    item = alternative
                    break
        if target is None:
            print(f"🌊 FAIL   {name}@{version}: {status}")
            continue
        write_record(infosource, name, item, deps, args.arch,
                     "pkg" if is_root else "deps", args.os)
        print(f"🌊 {status:<10} {name}@{version}  {item['size']:>10} B → {target.name}")
        written += 1
    print(f"🌊 done: {written} written, {reused} reused")
    return 0


if __name__ == "__main__":
    sys.exit(main())
