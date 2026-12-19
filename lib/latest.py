#!/usr/bin/env python3

# latest.py
# `wave latest` —— 看某个（或所有）软件包有没有更新。只报告，不下载任何东西。

import concurrent.futures as futures
import os
import sys

# -------------------- 颜色定义 --------------------

RED_BOLD = '\033[1;31m'
GREEN = '\033[32m'
YELLOW = '\033[33m'
ORANGE = '\033[38;5;197m'
RESET = '\033[0m'

# -------------------- 依赖与配置 --------------------

from configpaths import bin_dir, load_prefix, payload_root, require_safe_token
import catalog
import domains
import errorcode
import flags
import indexcache
import platforminfo
import tls
from suggest import closest_name
import steplog

try:
    import requests
except ImportError:
    print(f"{RED_BOLD}🌊 Error: 'requests' library is not installed.{RESET}")
    sys.exit(1)

PREFIX = load_prefix()
# 0.1.0 起：PAYLOAD 是解开的包（<根>/Shore/<名>/<版本>），BIN_DIR 只放链接。
PAYLOAD = payload_root()
BIN_DIR = bin_dir()

# 并发取版本清单。装了几十个包时逐个串行会让「看一眼有没有更新」变成等半分钟。
MAX_WORKERS = 8

UPDATE = "update available"
CURRENT = "up to date"
AHEAD = "local is newer"
MISSING = "not installed"
UNKNOWN = "not in the index"
NO_LIST = "no version list"
READ_FAIL = "cannot read the index"

# `--json` 用的机器可读状态。**只加不改**：GUI 按这些值分支，改字符串等于破坏契约。
STATUS_CODES = {
    UPDATE: "update-available",
    CURRENT: "up-to-date",
    AHEAD: "local-is-newer",
    MISSING: "not-installed",
    UNKNOWN: "not-in-index",
    NO_LIST: "no-version-list",
    READ_FAIL: "index-unreadable",
}


# -------------------- 查询 --------------------

def headers(url):
    # 与 pkg/pkginstaller.py 一致：只有 api.github.com 需要 token（缓解未认证限流）
    from pkginfohelper import github_api_headers
    return github_api_headers(url)


def _snapshot(timeout=None):
    """一份可用的本地快照；彻底没有时返回 None。

    有了它，「看一眼有没有更新」是本地查表：几百个包各取一份版本清单要几十秒，
    读一个文件只要几毫秒。没有就照旧逐文件取 —— 这层降级是**必须**的，因为
    快照是加速手段，不是功能前提。
    """
    # 超时跟调用方共用：网络不通时快照这一跳先等一遍、逐文件取件再等一遍，
    # 用户会以为命令卡死了。
    document, source = catalog.ensure(
        timeout=timeout.request_timeout if timeout is not None else None)
    return None if source == "missing" else document


def fetch_names(arch, timeout):
    """索引里的全部包名，一行一个。列不出来时返回 None，调用方退回「按已装的名字直接查」。"""
    document = _snapshot(timeout)
    if document is not None:
        names = indexcache.names(document)
        if names:
            return names

    url = domains.index_list_url()
    try:
        response = requests.get(url, timeout=timeout.request_timeout,
                                headers=headers(url), **tls.request_kwargs())
    except Exception as error:
        steplog.detail(f"package list failed: {error}")
        return None
    if response.status_code != 200:
        steplog.detail(f"package list HTTP {response.status_code}")
        return None
    return [name for name in domains.listing_names(response.text, dirs_only=True) if name]


def fetch_versions(package_name, arch, timeout):
    """返回 (版本号列表, 错误说明)。404 时版本列表为空、错误说明为 HTTP 404。"""
    document = _snapshot(timeout)
    if document is not None:
        found = indexcache.versions(package_name, arch, document)
        if found:
            return sorted(found), None, None

    url = domains.index_list_url(package_name)
    steplog.detail(f"GET {domains.redact_url(url)}")
    try:
        response = requests.get(url, timeout=timeout.request_timeout,
                                headers=headers(url), **tls.request_kwargs())
    except Exception as error:
        # 分类结论放在 problem 里、下一步单独带回去：调用方印的是
        # 「证书过期（notAfter: …）」或「这是网络问题」，而不是一句 SSL error。
        explained = tls.explain(error, url)
        if explained is None:
            return [], str(error)[:120], None
        return [], explained[0], explained[1]
    if response.status_code != 200:
        return [], f"HTTP {response.status_code}", None

    # 只收**本机这个平台**的记录。以前这里把 `name.split("@")[1]` 原样当版本号，
    # 于是 `_7zz@26.06.linux-amd64` 的标签也进了版本列，`wave latest` 在 macOS 上
    # 报出「26.06 → 26.06.linux-amd64 可更新」这种假更新（2026-12-03 实测）。
    # arch 参数一直是收着的、没人用 —— 现在用上了（传进来的就是 arm64 / amd64）。
    tag = platforminfo.bottle_tag(arch)
    versions = []
    for name in domains.listing_names(response.text):
        if name.endswith("@common") or "@" not in name:
            continue
        suffix = name.split("@", 1)[1]
        if not suffix.endswith("." + tag):
            continue
        versions.append(suffix[: -(len(tag) + 1)])
    return versions, None, None


def highest(versions):
    from versioncompare import sort_versions
    if not versions:
        return None
    return sort_versions(versions)[0]


def installed_versions(bin_name):
    bin_name = require_safe_token(bin_name, "package name")
    package = PAYLOAD / bin_name
    if not package.is_dir():
        return []
    found = [entry.name for entry in package.iterdir() if entry.is_dir()]
    from versioncompare import sort_versions
    return sort_versions(found)


def linked_version(bin_name):
    # bin/<名称> 指向 ../Shore/<名称>/<版本>/…；没链接或指向别处时返回 None
    bin_name = require_safe_token(bin_name, "package name")
    link = BIN_DIR / bin_name
    if not link.is_symlink():
        return None
    parts = os.path.dirname(os.readlink(link)).split(os.sep)
    if PAYLOAD.name not in parts:
        return None
    index = parts.index(PAYLOAD.name)
    if index + 2 >= len(parts) + 1:
        return None
    name = parts[index + 1] if index + 1 < len(parts) else ""
    version = parts[index + 2] if index + 2 < len(parts) else ""
    return version if name == bin_name and version else None


def installed_bin_names(only_requested=True):
    """装过的名字（`Shore/` 下每个有版本目录的名字）。

    only_requested（默认）只返回**用户显式装过**的，跳过被带进来的依赖。
    0.1.0 起包与依赖在布局上同构（`Shore/<名>/<版本>/`），两者的区别只剩
    收据 Note 里的 `requested` 字段。不过滤的后果是：`wave upgrade --all`
    会把 gettext / libcxx / zlib 当成软件包去升级，而它们根本不在包索引里 ——
    表现是一串「no package named 'icu'」，用户以为索引坏了。

    没有 Note 的版本目录（老安装、手工改过）按「用户装的」保留：宁可多试一次，
    也不要让人装好的东西从 `--all` 的视野里凭空消失。
    """
    import receipt

    if not PAYLOAD.is_dir():
        return []
    names = set()
    for entry in PAYLOAD.iterdir():
        if not entry.is_dir():
            continue
        versions = [child for child in entry.iterdir() if child.is_dir()]
        if not versions:
            continue
        if only_requested:
            notes = [receipt.read_note(version) for version in versions]
            if all(note is not None and note.get("requested") is False for note in notes):
                continue
        names.add(entry.name)
    return sorted(names)


# -------------------- 包名解析 --------------------

def resolve_package_name(bin_name, names):
    # 安装树里用的是 bin_name，索引里的是包名，两者不一定相同（choma -> ChOma）。
    # 名字清单已经在手，先精确、再忽略大小写，都不中就当它同名 —— 查不到会显示 UNKNOWN。
    if not names:
        return bin_name
    if bin_name in names:
        return bin_name
    folded = bin_name.casefold()
    for candidate in names:
        if candidate.casefold() == folded:
            return candidate
    return bin_name


# -------------------- 组装每一行 --------------------

def build_row(display_name, latest, problem):
    installed = installed_versions(display_name)
    linked = linked_version(display_name)
    # 「当前」= 已装的最高版本。真正在跑的是不带版本号的那个链接，
    # 两者不一致时单独附注 —— 常见情况一致，输出不该为此长出噪音。
    current = installed[0] if installed else None

    from versioncompare import safe_parse_pkg_version as version_key

    # 「名字不在索引里」和「名字在、但没给它出清单」是两件事，提示完全不同。
    # 这里先按 404 一律记成 UNKNOWN，由调用方在手上有名字清单时改判成 NO_LIST。
    if problem is not None:
        status = UNKNOWN if problem == "HTTP 404" else READ_FAIL
        return {"name": display_name, "current": current, "linked": linked,
                "latest": None, "status": status, "problem": problem}

    if latest is None:
        return {"name": display_name, "current": current, "linked": linked,
                "latest": None, "status": NO_LIST, "problem": None}

    if current is None:
        status = MISSING
    elif version_key(current) < version_key(latest):
        status = UPDATE
    elif version_key(current) == version_key(latest):
        status = CURRENT
    else:
        status = AHEAD

    return {"name": display_name, "current": current, "linked": linked,
            "latest": latest, "status": status, "problem": None}


# -------------------- 输出 --------------------

STATUS_COLOR = {
    UPDATE: YELLOW,
    CURRENT: GREEN,
    AHEAD: ORANGE,
    MISSING: YELLOW,
    UNKNOWN: RED_BOLD,
    NO_LIST: RED_BOLD,
    READ_FAIL: RED_BOLD,
}

DASH = "—"


def render(rows, arch):
    name_width = max(len(row["name"]) for row in rows)
    current_width = max(len(row["current"] or DASH) for row in rows)
    latest_width = max(len(row["latest"] or DASH) for row in rows)

    for row in rows:
        name = f"{GREEN}{row['name']:<{name_width}}{RESET}"
        current = f"{row['current'] or DASH:<{current_width}}"
        color = STATUS_COLOR.get(row["status"], "")
        latest = row["latest"] or DASH

        if row["latest"] is None:
            marker = " " * (latest_width + 2)
        elif row["status"] == CURRENT:
            marker = f"{GREEN}= {latest:<{latest_width}}{RESET}"
        elif row["status"] == AHEAD:
            marker = f"{ORANGE}← {latest:<{latest_width}}{RESET}"
        else:
            marker = f"{YELLOW}→ {latest:<{latest_width}}{RESET}"

        note = ""
        if row["linked"] and row["linked"] != row["current"]:
            note = f"   (linked: {row['linked']})"

        print(f"🌊 {name}  {current}  {marker}  {color}{row['status']}{RESET}{note}")


def as_document(rows):
    """`--json` 的形状。字段名与 WaveUI 的约定一致：name / installed / latest / status。

    多带 `linked` 与 `problem`：前者是「真正在跑的那个版本」，后者是读不出来的原因
    （`problem` 只在失败时出现）。GUI 用不到可以忽略，但它们没法从别处推出来。
    """
    document = []
    for row in rows:
        item = {
            "name": row["name"],
            "installed": row["current"],
            "latest": row["latest"],
            "status": STATUS_CODES.get(row["status"], row["status"]),
            "linked": row["linked"],
        }
        if row["problem"]:
            item["problem"] = row["problem"]
        document.append(item)
    return document


def emit(rows, arch, as_json):
    if as_json:
        import json
        print(json.dumps(as_document(rows), indent=2, ensure_ascii=False))
        return
    render(rows, arch)


def summarize(rows):
    outdated = [row["name"] for row in rows if row["status"] == UPDATE]
    total = len(rows)

    if not outdated:
        print(f"\n{GREEN}🌊 All {total} package(s) are up to date.{RESET}")
        return 0

    print(f"\n{YELLOW}🌊 {len(outdated)} of {total} package(s) have an update. "
          f"Run: wave upgrade <name>{RESET}")
    return len(outdated)


# -------------------- 参数 --------------------

ACCEPTED_HELP = [
    f"{GREEN}wave latest <name>{RESET}     show the current and the newest version of one package",
    f"{GREEN}wave latest --all{RESET}      the same for every installed package",
    "optional: --max-time=<时长>   -v/--verbose",
]


def reject_flag(flag):
    steplog.fail(f"illegal option {flag} for `wave latest`",
                 hint=ACCEPTED_HELP,
                 usage=True)


def split_arguments(input_string):
    """返回 (是否 --all, [包名...], 是否 --verbose)。

    超时不在这里取：它由 common.parse() 统一解析，见 resolve_timeout()。
    """
    words = input_string.split()[2:]
    everything = False
    names = []
    verbose = False
    as_json = False

    position = 0
    while position < len(words):
        word = words[position]
        position += 1

        if word == "-" or not word.startswith("-"):
            # 单独一个 - 之后全是名字，与 install 的约定一致
            if word != "-":
                names.append(word)
            continue

        if word.startswith("--"):
            flag = flags.flag_name(word)
            has_value = "=" in word
            if flag == "--max-time":
                # 值由 common.parse() 读；这里只是跳过它，别当成包名
                if not has_value and position < len(words):
                    position += 1
            elif flag == "--all":
                everything = True
            elif flag == "--json":
                as_json = True
            elif flag == "--verbose":
                verbose = True
            else:
                reject_flag(flag)
            continue

        # -av 这类合并短选项
        for letter in flags.short_cluster(word):
            if letter == "a":
                everything = True
            elif letter == "v":
                verbose = True
            else:
                reject_flag(f"-{letter}")

    return everything, names, verbose, as_json


def resolve_timeout(input_string):
    """latest 也认三档超时 —— 与 install 同一个解析入口（cli/common.py）。"""
    import common
    budget = common.parse(input_string).timeouts
    budget.start()
    return budget


def collect_rows(pairs, arch, timeout):
    """把 (显示名, 包名) 列表查成 rows。并发，但单个包时保持串行 ——
    「一个包的失败信息」比省那点时间重要。"""
    def task(pair):
        display_name, package_name = pair
        versions, problem, advice = fetch_versions(package_name, arch, timeout)
        return build_row(display_name, highest(versions), problem), advice

    if len(pairs) == 1:
        results = [task(pairs[0])]
    else:
        with futures.ThreadPoolExecutor(max_workers=min(MAX_WORKERS, len(pairs))) as pool:
            results = list(pool.map(task, pairs))
    rows = [row for row, _advice in results]
    advice = results[0][1] if len(results) == 1 else None
    return rows, advice


def installed_pairs(arch, timeout):
    """已装包 → (显示名, 包名)。没有装任何东西时返回空列表。"""
    targets = installed_bin_names()
    if not targets:
        return [], None
    index_names = fetch_names(arch, timeout)
    packages = [resolve_package_name(bin_name, index_names) for bin_name in targets]
    return list(zip(targets, packages)), index_names


# -------------------- 入口 --------------------

def handle_latest(input_string):
    everything, names, verbose, as_json = split_arguments(input_string)
    steplog.set_verbose(verbose)
    timeout = resolve_timeout(input_string)

    from pkginstaller import detect_arch
    arch = detect_arch()

    if everything and names:
        steplog.fail("wave latest takes either a package name or --all, not both",
                     hint=["wave latest <name>", "wave latest --all"])

    if not everything and not names:
        steplog.fail("Missing package name.",
                     hint=["wave latest <name>", "wave latest --all"])

    if everything:
        # 名称清单一次就够：既用来把 bin_name 对到包名，也用来解释查不到的那些
        pairs, index_names = installed_pairs(arch, timeout)
        if not pairs:
            if as_json:
                print("[]")
            else:
                print("🌊 No packages installed yet.")
            return 0
        targets = [display for display, _package in pairs]
        packages = [package for _display, package in pairs]
    else:
        raw = names[0]
        if "@" in raw:
            steplog.fail(f"wave latest reports the newest version; drop the '@{raw.partition('@')[2]}'",
                         hint=[f"wave latest {raw.partition('@')[0]}",
                               f"wave info {raw}"])
        package_name = require_safe_token(raw, "package name")
        package_name = catalog.resolve_alias(package_name, timeout)
        targets = [package_name]
        packages = [package_name]
        index_names = None

    pairs = list(zip(targets, packages))
    rows, advice = collect_rows(pairs, arch, timeout)

    if not everything:
        # 单个包：查不到就是错，先把话说清楚，不必先打一行全是破折号的表
        row = rows[0]
        if row["status"] in (UNKNOWN, NO_LIST, READ_FAIL) and not as_json:
            report_failure(row, arch, timeout, advice)
        emit(rows, arch, as_json)
        return 0

    # --all：名字清单在手，可以分清「索引里没这个名字」和「有名字但没出清单」。
    # 这两种都只能显示成一行，但说法不同 —— 前者要提示拼写，后者指向镜像的清单。
    folded = {name.casefold() for name in index_names or []}
    for row in rows:
        if row["status"] == UNKNOWN and row["name"].casefold() in folded:
            row["status"] = NO_LIST

    emit(rows, arch, as_json)
    if not as_json:
        summarize(rows)
    return 0


def handle_outdated(input_string):
    """`wave outdated`：只报「有新版」的已装包。

    与 `wave latest --all` 同一个查询，区别只有两点：默认把 up-to-date 的滤掉，
    以及空结果不是沉默而是明确一句（GUI 要能确定「确实都最新」）。
    `--all` 保留全部行（想连「已最新」一起看时用）。
    """
    everything, names, verbose, as_json = split_arguments(input_string)
    if names:
        steplog.fail("wave outdated takes no package name",
                     hint=["wave outdated", "wave outdated --json", "wave latest <name>"])
    steplog.set_verbose(verbose)
    timeout = resolve_timeout(input_string)

    from pkginstaller import detect_arch
    arch = detect_arch()

    pairs, index_names = installed_pairs(arch, timeout)
    if not pairs:
        if as_json:
            import json
            print(json.dumps([], indent=2))
        else:
            print("🌊 Nothing is installed yet.")
        return 0

    rows, _advice = collect_rows(pairs, arch, timeout)
    # 「索引里没这个名字」「有名字但没出清单」这两种要分清（与 --all 同一套判据）
    folded = {name.casefold() for name in index_names or []}
    for row in rows:
        if row["status"] == UNKNOWN and row["name"].casefold() in folded:
            row["status"] = NO_LIST

    if not everything:
        rows = [row for row in rows if row["status"] == UPDATE]

    if not rows:
        if as_json:
            print("[]")
        else:
            print("🌊 Everything is up to date.")
        return 0

    emit(rows, arch, as_json)
    return 0


def report_failure(row, arch, timeout, advice=None):
    """单个包查不到时，把原因说到能直接动手的程度。"""
    name = row["name"]
    index_names = fetch_names(arch, timeout)

    if index_names is not None:
        folded = {candidate.casefold() for candidate in index_names}
        if name.casefold() not in folded:
            close = closest_name(name, index_names)
            hint = []
            if close:
                hint.append(f"did you mean `{close}`?  try: wave latest {close}")
            hint.append("search the index by part of the name: wave search <词>")
            steplog.fail(f"{name} is not in the index", hint=hint,
                 code=errorcode.NOT_FOUND)
        # 名字在清单里，却读不到它的版本清单 —— 问题在清单本身，不在拼写
        steplog.fail(f"the index has no version list for {name}",
                     response=row["problem"] or "empty list",
                     hint=["if every package is like this, the mirror has no versions "
                           "lists yet (see docs/MIRROR-SETUP.md)"],
                 code=errorcode.NOT_FOUND)

    # 连名字清单都拿不到：只能是网络 / 证书 / 地址问题，别再猜包名。
    # 证书问题的那几行（过期、自签、链不完整、主机名）由 fetch_versions 带回来。
    steplog.fail(f"cannot read the version list for {name}",
                 response=row["problem"] or "empty list",
                 hint=advice or "check the network and any --proxy setting, then retry",
                 code=errorcode.NETWORK)


def main():
    try:
        handle_latest("wave latest " + " ".join(sys.argv[1:]))
    except KeyboardInterrupt:
        print()
        sys.exit(130)


if __name__ == "__main__":
    main()
