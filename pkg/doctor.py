#!/usr/bin/env python3

# doctor.py

# `wave doctor` —— 只读体检：把安装树里「已经坏了、但平时没人会发现」的地方找出来。
#
# 为什么需要：真出问题时用户看到的是下游症状 —— `jq: command not found`、
# `dyld: Library not loaded`、`wave uninstall x` 说「没装」。原因可能是一周前一次
# 被打断的安装，而那时没有任何东西提醒过。这里把这几种状态集中检查一遍。
#
# 设计上的三条：
#
#   1. **只读**。不修、不删、不改字节。每条发现后面给出该跑哪条 `wave` 命令 ——
#      与 `brew doctor` 学到的最有用的一点：发现的价值在于「下一步做什么」。
#   2. **退出码 = 发现的问题数**，0 表示全绿。可以进脚本、进 CI。
#   3. **拿不准就说拿不准**。唯一需要外部工具的判断记成 note，不当成坏包。
#
# 位置无关性（MacWave 4.x 的 `wave transfer` / `transfer.sh --check`）不再检查：0.1.0 起
# 重定位只在打包时做（scripts/relocate_rpath.py），运行时没有可查的偏差来源。

import os
import sys

from configpaths import bin_dir, sbin_dir, load_prefix, payload_root
from receipt import read_note
import silent

RED_BOLD = '\033[1;31m'
GREEN = '\033[32m'
YELLOW = '\033[33m'
RESET = '\033[0m'

PREFIX = load_prefix()
# 0.1.0 起：PAYLOAD 是解开的包（<根>/Shore/<名>/<版本>），BIN_DIR 只放链接。
PAYLOAD = payload_root()
BIN_DIR = bin_dir()
SBIN_DIR = sbin_dir()
DOWNLOAD_TMP = PREFIX / "downloads" / "tmp"
COMPONENTS = ("cli", "config", "lib", "net", "pkg", "surfboard")
TREE_MARKER = ".is_a_tree"


# -------------------- 发现 --------------------

class Finding:
    """一条发现。severity 只有两档：problem 计入退出码，note 只是提醒。"""

    def __init__(self, check, text, fix="", severity="problem"):
        self.check = check
        self.text = text
        self.fix = fix
        self.severity = severity

    def line(self):
        return f"{self.text} — {self.fix}" if self.fix else self.text


def _installed_dirs():
    """[(包名, 版本)]，按名字排序。看 Shore/<名>/<版本> 这一层。"""
    if not PAYLOAD.is_dir():
        return []
    pairs = []
    for name in sorted(os.listdir(str(PAYLOAD))):
        package = PAYLOAD / name
        if not package.is_dir():
            continue
        for version in sorted(os.listdir(str(package))):
            if (package / version).is_dir():
                pairs.append((name, version))
    return pairs


def _highest(versions):
    from versioncompare import get_max_version
    return get_max_version(versions)


def _package_dirs():
    """Shore/ 下的包目录名字 —— 不看里面有没有版本目录。"""
    if not PAYLOAD.is_dir():
        return []
    return [name for name in sorted(os.listdir(str(PAYLOAD)))
            if (PAYLOAD / name).is_dir()]


def _preview(items):
    """前三条 + 总数：发现里点名几个就够，别把整屏刷满。"""
    if len(items) <= 3:
        return ", ".join(items)
    return f"{', '.join(items[:3])}, … ({len(items)} total)"


def _archives_in_use():
    """收据里记下的产物文件名 —— downloads/tmp 里这些归档仍然有主。"""
    names = set()
    for name, version in _installed_dirs():
        note = read_note(PAYLOAD / name / version)
        file_name = ((note or {}).get("bottle") or {}).get("file")
        if file_name:
            names.add(file_name)
    return names


# -------------------- 检查项 --------------------

def check_prefix():
    """安装根存在、可写 —— 「装不上包」最常见的原因是这里。"""
    findings = []
    if not PREFIX.is_dir():
        return [Finding("prefix", f"install root {PREFIX} is missing",
                        "run the installer again (lib/install.sh)")]
    if not os.access(str(PREFIX), os.W_OK):
        findings.append(Finding("prefix", f"install root {PREFIX} is not writable",
                                "fix the permissions of that directory, or run "
                                "'sudo <prefix>/lib/wave doctor'"))
    return findings


def check_tree():
    """六个组件目录齐不齐 —— 缺一个就是半装状态，wave 会 ImportError。"""
    missing = [name for name in COMPONENTS if not (PREFIX / name).is_dir()]
    if not missing:
        return []
    return [Finding("tree", f"component(s) missing from the install tree: {', '.join(missing)}",
                    "run 'wave selfupdate' to repair the install tree")]


def check_installed():
    """每个 Shore/<名>/<版本>/ 里真的有那个可执行文件吗。"""
    findings = []
    for name, version in _installed_dirs():
        directory = PAYLOAD / name / version
        note = read_note(directory)
        if note is not None and not note.get("requested", True):
            # 依赖树：里面的东西是库与自己的 bin/，不保证有同名可执行文件。
            continue
        if (directory / TREE_MARKER).is_file():
            target = directory / "bin" / name
        else:
            target = directory / name
        if target.exists():
            continue
        findings.append(Finding("installed", f"{name}@{version} has no {target.name}",
                                f"wave reinstall {name}@{version}"))
    for name, version in _installed_dirs():
        if version.endswith(".bak"):
            findings.append(Finding("installed", f"leftover backup directory Shore/{name}/{version}",
                                    "delete it once you are sure the package works"))
    # 版本目录一个都没有：装到一半被打断，parent 目录留下来成了空壳。
    # `_installed_dirs()` 只看 <名>/<版本>，所以这类目录以前是隐形的。
    for name in _package_dirs():
        package = PAYLOAD / name
        if any((package / entry).is_dir() for entry in os.listdir(str(package))):
            continue
        findings.append(Finding("installed",
                                f"empty package directory Shore/{name} left behind "
                                "by an interrupted install",
                                f"rm -rf '{package}' once no wave process is running"))
    return findings


def _under_base(path):
    """已经 realpath 过的路径还在安装树里吗。"""
    root = os.path.realpath(str(PREFIX))
    return path == root or path.startswith(root + os.sep)


def check_unwaved():
    """装在树里、却不是 wave 放进去的东西 —— 仿 `brew doctor` 的 unbrewed。

    wave 放东西只有两种样子：bin/、sbin/ 里一条指向树内的软链接（Shore/<名>/<版本>/…
    或 lib/wave 这种）；以及 Shore/<名>/<版本>/ 里的一份 Note 收据 —— 装包必定留。
    对不上的就是外来物：用户手搬进来的可执行文件、指向树外的链接、手工解压的包目录。

    只提醒（note）：用户自己放的东西未必是错的，只是 wave 不认识它。
    """
    findings = []
    foreign = []
    for directory, label in ((BIN_DIR, "bin"), (SBIN_DIR, "sbin")):
        if not directory.is_dir():
            continue
        for entry in sorted(os.listdir(str(directory))):
            path = directory / entry
            if path.is_symlink():
                target = os.path.realpath(str(path))
                if not os.path.exists(target):
                    continue        # 悬空链接归 links 那条
                if _under_base(target):
                    continue
                foreign.append(f"{label}/{entry}")
            else:
                foreign.append(f"{label}/{entry}")
    if foreign:
        noun = "entry" if len(foreign) == 1 else "entries"
        findings.append(Finding("unwaved",
                                f"{len(foreign)} bin/sbin {noun} not created by wave: "
                                f"{_preview(foreign)}",
                                "rm them if you did not put them there",
                                severity="note"))

    stray = []
    for name in _package_dirs():
        package = PAYLOAD / name
        versions = [entry for entry in os.listdir(str(package))
                    if (package / entry).is_dir()]
        if not versions:
            continue            # 空壳目录归 installed 那条
        if any(read_note(package / version) is not None for version in versions):
            continue
        stray.append(f"Shore/{name}")
    if stray:
        noun = "directory" if len(stray) == 1 else "directories"
        findings.append(Finding("unwaved",
                                f"{len(stray)} Shore/ package {noun} without a receipt "
                                f"(Note), not installed by wave: {_preview(stray)}",
                                "rm -rf them if wave did not install them",
                                severity="note"))
    return findings


def check_missed():
    """收据里记着的命令，在 bin/、sbin/ 里已经走不通了。

    `installed` 那条看的是版本目录的结构（那个同名可执行文件在不在）；这条看的是
    **收据**：Note 的 commands 写了几条命令，每条都该有一条解析得到文件的链接。
    用户把某个可执行文件挪走 —— 挪的是 bin/ 里的链接还是 Shore/ 里的实体 —— 都会
    先在这里对不上号。只认记了 commands 的收据（0.1.0 起）；没链接过的（--no-link）
    不算缺。
    """
    findings = []
    for name, version in _installed_dirs():
        note = read_note(PAYLOAD / name / version)
        if note is None or not note.get("requested", True):
            continue
        if note.get("linked") is False:
            continue
        commands = [command for command in (note.get("commands") or [])
                    if command and not command.startswith(".")]
        gone = [command for command in commands
                if not (os.path.exists(str(BIN_DIR / command))
                        or os.path.exists(str(SBIN_DIR / command)))]
        if not gone:
            continue
        noun = "command" if len(gone) == 1 else "commands"
        findings.append(Finding("missed",
                                f"{name}@{version} records {len(gone)} {noun} gone from "
                                f"bin/: {_preview(gone)}",
                                f"wave reinstall {name}@{version}",
                                severity="note"))
    return findings


def _link_owner(path):
    """这条链接指向的 (包名, 版本)；不属于任何包时返回 None。

    整树包的附属命令（macho_dump、git-upload-pack…）链接名不是包名，
    只拿链接名去问 `wave link` 会得到「不是已装的包」—— 必须从目标路径认领。
    """
    from linker import _owner_from_target
    return _owner_from_target(os.readlink(str(path)))


def _link_fix(owner):
    if owner is None:
        return ""
    name = owner[0]
    package = PAYLOAD / name
    installed = package.is_dir() and any(child.is_dir() for child in package.iterdir())
    # 包还在：重新 link 最高版本（顺手摘掉新版不再提供的旧命令链接）。
    # 包已经没了：链接只能删掉，unlink 会按归属一次清干净。
    return f"wave link {name}" if installed else f"wave unlink {name}"


def check_links():
    """bin/ 与 sbin/ 里的悬空链接，以及该有却没有的不带版本号链接。"""
    findings = []
    if not BIN_DIR.is_dir():
        if _installed_dirs():
            findings.append(Finding("links", "the bin/ directory is missing",
                                    "wave link --all"))
        return findings

    linked = {}
    for directory, label in ((BIN_DIR, "bin"), (SBIN_DIR, "sbin")):
        if not directory.is_dir():
            continue
        for entry in sorted(os.listdir(str(directory))):
            path = directory / entry
            if not path.is_symlink():
                continue
            if not os.path.exists(str(path)):
                findings.append(Finding("links", f"{label}/{entry} points at something that is gone",
                                        _link_fix(_link_owner(path))))
                continue
            if "@" in entry:
                continue
            linked[entry] = os.readlink(str(path))

    by_name = {}
    for name, version in _installed_dirs():
        note = read_note(PAYLOAD / name / version)
        if note is not None and not note.get("requested", True):
            # 依赖树不要求有不带版本号的链接：它进 PATH 的东西由依赖它的包决定。
            continue
        by_name.setdefault(name, []).append(version)
    for name, versions in sorted(by_name.items()):
        if name in linked:
            continue
        findings.append(Finding("links", f"{name} is installed but has no unversioned link",
                                f"wave link {name}"))
    return findings


def check_dependencies():
    """Shore/ 里没有一个 .depped_* 标记的依赖树（没人引用它了）。"""
    findings = []
    for owner, entry in _installed_dirs():
        version_dir = PAYLOAD / owner / entry
        marks = [name for name in os.listdir(str(version_dir))
                 if name.startswith(".depped_")]
        if marks:
            continue
        note = read_note(version_dir)
        if note is None or note.get("requested", True):
            # 没有收据、或用户显式装的：都不该按「没人引用的依赖」报出来。
            continue
        findings.append(Finding("dependencies",
                                f"Shore/{owner}/{entry} is not referenced by anything",
                                f"wave uninstall {owner} (then it is removed with the "
                                f"package that pulled it in)"))
    return findings


def check_arch():
    """Shore/ 里的东西是不是本机架构的产物。

    唯一会大面积触发的情形：**把 Mac 从 Intel 搬到 Apple Silicon（或反过来）之后，
    整棵 /opt/macwave 被一起搬了过来**。路径与架构无关，所以 `wave` 还在原地、
    `wave list` 也照常列出来 —— 但包全是 amd64 的，在 arm64 上要么靠 Rosetta 跑，
    要么直接 `Bad CPU type in executable`。症状离原因很远，所以在这里点出来。

    收据（Note）里记着装的时候的架构（pkg/receipt.py 的 write_note），比看 Mach-O
    头省事，也不需要 otool。没有收据的老条目跳过：那是 MacWave 1.0 之前留下的树，不归这条管。
    """
    from platforminfo import arch_of

    host = arch_of()
    if host not in ("arm64", "amd64"):
        return []          # 认不出本机架构就不猜（见文件头第 3 条）

    stale = []
    for name, version in _installed_dirs():
        note = read_note(PAYLOAD / name / version)
        if note is None:
            continue
        built = note.get("arch")
        if built and built != host:
            stale.append(f"{name}@{version} ({built})")
    if not stale:
        return []

    preview = ", ".join(stale[:3])
    if len(stale) > 3:
        preview += f", … ({len(stale)} total)"
    return [Finding("arch",
                    f"{len(stale)} package(s) were installed for a different CPU "
                    f"({preview}); this machine is {host}",
                    "wave reinstall -a",
                    )]


def check_downloads():
    """下载暂存目录里的残渣。只是提醒：install/uninstall 会自己清理 .partial。"""
    if not DOWNLOAD_TMP.is_dir():
        return []
    entries = sorted(os.listdir(str(DOWNLOAD_TMP)))
    findings = []

    partials = [name for name in entries if name.endswith(".partial")]
    if partials:
        findings.append(Finding("downloads",
                                f"{len(partials)} unfinished download(s) in downloads/tmp",
                                "they are removed automatically once they are 7 days old",
                                severity="note"))

    # extract_<pid>/ 是解压用的暂存目录，正常路径结束时会删掉；只有进程被强杀才留下。
    extracts = [name for name in entries
                if name.startswith("extract_") and (DOWNLOAD_TMP / name).is_dir()]
    if extracts:
        noun = "directory" if len(extracts) == 1 else "directories"
        findings.append(Finding("downloads",
                                f"{len(extracts)} leftover extraction {noun} in "
                                f"downloads/tmp: {_preview(extracts)}",
                                "rm -rf them once no wave process is running",
                                severity="note"))

    # 下载完成、但没有任何收据还引用它的归档：装到一半或装完又卸了。
    installed_files = _archives_in_use()
    archives = [name for name in entries
                if not name.startswith(".")
                and not name.endswith(".partial")
                and name not in installed_files
                and (DOWNLOAD_TMP / name).is_file()]
    if archives:
        findings.append(Finding("downloads",
                                f"{len(archives)} downloaded archive(s) in downloads/tmp "
                                f"that no installed package uses: {_preview(archives)}",
                                "rm them once no wave process is running",
                                severity="note"))
    return findings


def check_runtime():
    """libexec/ 里的内置运行时还在不在。

    openssl 是**问题**：没有它，`wave selfupdate` 得靠 PATH 上某一份来验签，
    而精简 Linux 容器里可能一份都没有 —— 那时更新会在验签这一步失败。
    curl 只是提醒：普通下载走 requests，只有显式要 HTTP/2 / 协议白名单时才需要它。
    """
    findings = []
    openssl = PREFIX / "libexec" / "openssl"
    if not (openssl.is_file() and os.access(str(openssl), os.X_OK)):
        findings.append(Finding(
            "runtime", f"bundled openssl is missing ({openssl})",
            "run 'wave selfupdate' to restore it; without it the installer and "
            "self-update have to find an openssl on PATH"))
    curl = PREFIX / "libexec" / "curl"
    if not (curl.is_file() and os.access(str(curl), os.X_OK)):
        findings.append(Finding(
            "runtime", f"bundled curl is missing ({curl})",
            "--http-version / --proto* / --tls-* will not work until "
            "'wave selfupdate' restores it", severity="note"))
    return findings


CHECKS = (
    ("prefix", check_prefix, "install root exists and is writable"),
    ("tree", check_tree, "the six component directories are present"),
    ("installed", check_installed, "every package directory has a version with its executable"),
    ("missed", check_missed, "commands a receipt records are still linked"),
    ("links", check_links, "unversioned links exist and point at something"),
    ("unwaved", check_unwaved, "nothing in the tree was put there by anything but wave"),
    ("dependencies", check_dependencies, "no dependency tree is orphaned"),
    ("arch", check_arch, "installed packages match this machine's CPU"),
    ("downloads", check_downloads, "downloads/tmp has no abandoned partials, extracts or archives"),
    ("runtime", check_runtime, "the bundled openssl and curl are present in libexec/"),
)


# -------------------- 输出 --------------------

def _report(findings, raw=False):
    problems = [item for item in findings if item.severity == "problem"]
    if raw:
        for item in findings:
            print(f"{item.severity}\t{item.check}\t{item.line()}")
        return problems

    if not findings:
        print(f"{GREEN}🌊 No problems found in {len(CHECKS)} checks.{RESET}")
        return problems

    for check, _function, _description in CHECKS:
        current = [item for item in findings if item.check == check]
        if not current:
            continue
        print(f"🌊 {check}")
        for item in current:
            colour = RED_BOLD if item.severity == "problem" else YELLOW
            print(f"{colour}🌊   {item.text}{RESET}")
            if item.fix:
                print(f"🌊   fix: {item.fix}")

    notes = len(findings) - len(problems)
    summary = f"{len(problems)} problem(s) found"
    if notes:
        summary += f", {notes} note(s)"
    print()
    print(f"{RED_BOLD}🌊 Doctor: {summary}.{RESET}" if problems
          else f"{YELLOW}🌊 Doctor: no problems, {notes} note(s).{RESET}")
    return problems


# -------------------- 命令入口 --------------------

def handle_doctor(input_string=""):
    words = input_string.split()[2:]

    if "--list-checks" in words:
        for name, _function, description in CHECKS:
            print(f"{name}\t{description}")
        return

    raw = "--raw" in words
    for word in words:
        if word.startswith("-") and word not in ("--raw", "--list-checks"):
            print(f"{RED_BOLD}🌊 Error: unknown flag '{word}'.{RESET}")
            print(f"{RED_BOLD}🌊 Try: wave doctor [--raw] [--list-checks]{RESET}")
            sys.exit(1)

    if not raw:
        silent.say(f"🌊 Examining {PREFIX} ...")

    findings = []
    for name, function, _description in CHECKS:
        selected = [word for word in words if not word.startswith("-")]
        if selected and name not in selected:
            continue
        if not raw:
            silent.say(f"🌊 Checking {name} ...")
        findings.extend(function())

    problems = _report(findings, raw=raw)
    sys.exit(len(problems))


if __name__ == "__main__":
    handle_doctor(" ".join(sys.argv[1:]))
