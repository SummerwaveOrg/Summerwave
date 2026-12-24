#!/usr/bin/env python3

# linker.py

# 软件包的软链接管理。0.1.0 的布局（见 configpaths）：
#   binary -> ../Shore/{名称}/{版本号}/{名称}
#   tree   -> ../Shore/{名称}/{版本号}/bin/{名称}   （安装目录里有 .is_a_tree）
#   tree 的其余命令（dtc 的 fdtget、testdisk 的 photorec…）各链一条。
# 链接全部落在 <根>/bin/（PATH 里唯一的目录），包与依赖同构地放在 Shore/ 下，
# 靠 Note 里的 requested 区分 —— 所以这里不用再分「包目录」与「依赖目录」。
#
# 每个可执行文件有两条链接：
#   - 不带版本号 {命令}        —— 跟随最高版本，安装/卸载会自动改指，`wave link` / `unlink` 管它；
#   - 带版本号   {命令}@{版本} —— 每个已装版本各一条，`{命令}@{版本}` 永远可以直接调用，
#                                 不受 `wave unlink` 与 `--no-link` 影响。
# 早期装的包可以用 `wave link` 补上不带版本号的链接，`wave relink` 补上缺的链接。

import os
import sys

import common
import indexcache
import silent


# -------------------- 颜色定义 --------------------

RED_BOLD = '\033[1;31m'
GREEN = '\033[32m'
YELLOW = '\033[33m'
RESET = '\033[0m'


# -------------------- 配置加载 --------------------

from configpaths import (
    assert_inside_entry,
    internal_state_dir,
    load_prefix,
    require_safe_token,
    bin_dir,
    sbin_dir,
    pkg_dir,
    payload_root,
)


PREFIX = load_prefix()
# 0.1.0 起分成两处：PAYLOAD 是解开的包（<根>/Shore/<名>/<版本>），BIN_DIR 只放链接。
PAYLOAD = payload_root()
BIN_DIR = bin_dir()
SBIN_DIR = sbin_dir()
TREE_MARKER = ".is_a_tree"
SUDO_MARKER = ".needs_sudo"


# -------------------- 版本库 --------------------

try:
    from versioncompare import get_max_version
except ModuleNotFoundError as error:
    # 区分「自己的模块找不到」和「它依赖的第三方库找不到」：后者是环境问题，
    # 报成「模块不可用」会把人往错误方向带（实际是 packaging 没装）。
    if error.name == "versioncompare":
        print(f"{RED_BOLD}🌊 Error: 'versioncompare' module is not available.{RESET}")
    else:
        print(f"{RED_BOLD}🌊 Error: Missing Python dependency '{error.name}'.{RESET}")
        print(f"{RED_BOLD}🌊 Install the required packages and try again:{RESET}")
        print(f"{YELLOW}   python3 -m pip install --user requests packaging rich{RESET}")
        print(f"{YELLOW}   (Homebrew's Python needs --break-system-packages){RESET}")
    sys.exit(1)


# -------------------- 安装状态查询 --------------------

def installed_versions(name):
    # Shore/{名称}/ 下的版本号列表（名称即 `wave list` 显示的那个）
    name = require_safe_token(name, "package name")
    versions = []
    package = PAYLOAD / name
    if not package.is_dir():
        return versions

    for entry in package.iterdir():
        if entry.is_dir() and entry.name:
            versions.append(entry.name)
    return versions


def installed_packages():
    # Shore/ 下有版本目录的名字，按字母序
    names = set()
    if not PAYLOAD.is_dir():
        return []

    for entry in PAYLOAD.iterdir():
        if entry.is_dir() and any(child.is_dir() for child in entry.iterdir()):
            names.add(entry.name)
    return sorted(names)


def is_tree_package(name, version):
    # 整树软件包的标记：安装时由 depsmanager.sh 写在包目录根下（.is_a_tree）
    return (pkg_dir(name, version) / TREE_MARKER).is_file()


def is_sudo_package(name, version):
    # 需要 root 的包：安装时由 depsmanager.sh 写在包目录根下（.needs_sudo）。
    # 链接落在 <根>/sbin/，而不是 <根>/bin/。
    return (pkg_dir(name, version) / SUDO_MARKER).is_file()


def link_dirs():
    return (BIN_DIR, SBIN_DIR)


def link_dir_for(name, version):
    return SBIN_DIR if is_sudo_package(name, version) else BIN_DIR


def _require_sudo_write(name):
    # sudo 包的目标是 root:wheel，sbin 也是 root 可写；非 root 直接给提示，
    # 不要让 PermissionError 以 traceback 的形式冒出来。
    if os.geteuid() == 0:
        return
    if SBIN_DIR.exists() and os.access(str(SBIN_DIR), os.W_OK):
        # 测试树/自定义安装根可能仍是当前用户可写；按实际情况放行。
        return
    print(f"{RED_BOLD}🌊 Error: {name} is a sudo package; use sudo.{RESET}")
    print(f"{YELLOW}🌊   sudo {PREFIX}/bin/wave link {name}{RESET}")
    sys.exit(1)


def link_target(name, version, bin_name=None):
    # 链接应当指向哪个相对路径（相对 <根>/bin）。形态由安装目录里的标记决定，
    # 索引里的 install 字段只在安装那一刻用，这里不重新读索引。
    # bin_name 只在整树包链接「其余命令」时才与包名不同。
    bin_name = bin_name or name
    if is_tree_package(name, version):
        return f"../{PAYLOAD.name}/{name}/{version}/bin/{bin_name}"
    return f"../{PAYLOAD.name}/{name}/{version}/{bin_name}"


def extra_bin_names(name, version):
    # 整树包 bin/ 下除主命令之外的可执行文件名。与 surfboard/depsmanager.sh
    # 装完那一刻做的事保持一致：那边是当场逐条 ln，这边给 `wave link` 补链用。
    if not is_tree_package(name, version):
        return []

    bin_dir = pkg_dir(name, version) / "bin"
    if not bin_dir.is_dir():
        return []

    names = []
    for entry in sorted(bin_dir.iterdir()):
        if not entry.is_file() or not os.access(entry, os.X_OK):
            continue
        if entry.name == name:
            continue
        names.append(entry.name)
    return names


def _link_owner(link_name):
    # bin/{链接名} 属于哪个包、指向哪个版本（不校验名字，调用方自己处理输入）。
    #
    # 整树包的附属命令（git-upload-pack、fdtget 这种）链接名**不是**包名，
    # 只看名字会把它当成「一个没链接的包」；目标路径里的 ../Shore/{名}/{版本}/
    # 那两段才是权威。
    for directory in link_dirs():
        link = directory / link_name
        if not link.is_symlink():
            continue
        target = os.readlink(link)
        if os.path.basename(target) != link_name:
            continue
        owner = _owner_from_target(target)
        if owner is not None:
            return owner
    return None


def _owner_from_target(target):
    # 目标形如 ../Shore/{名}/{版本}/{命令} 或 ../Shore/{名}/{版本}/bin/{命令}：
    # 认「Shore 之后那两段」。整树包的附属命令链接名不是包名，只能靠这里认。
    parts = os.path.dirname(target).split(os.sep)
    for index, part in enumerate(parts):
        if part != PAYLOAD.name:
            continue
        if index + 2 >= len(parts):
            return None
        name, version = parts[index + 1], parts[index + 2]
        return (name, version) if name and version else None
    return None


def linked_version(name):
    # bin/{名称} 当前指向哪个版本；没链接、或指向别的名字时返回 None
    name = require_safe_token(name, "package name")
    owner = _link_owner(name)
    return owner[1] if owner and owner[0] == name else None


def is_dangling(name):
    # bin/{名称} 是不是指向一个已经不存在的版本（已卸载，或目录被手动删掉）
    version = linked_version(name)
    return version is not None and version not in installed_versions(name)


def unversioned_links():
    # bin/ 与 sbin/ 下所有不带版本号的软链接（带版本号的链接名里一定有 @）
    names = []
    for directory in link_dirs():
        if not directory.is_dir():
            continue
        for entry in directory.iterdir():
            # 点开头的不是我们建的链接：macOS 打出来的 ._xxx（AppleDouble）会跟着
            # 整树包一起落进 bin/，而 `unlink --all` 拿去交给 require_safe_token 会被
            # 判成非法包名，于是整条命令报错退出。
            if entry.name.startswith("."):
                continue
            if entry.is_symlink() and "@" not in entry.name:
                # bin/wave -> ../lib/wave 是客户端入口，不是软件包链接；
                # 把它当成包名交给 `unlink --all` 会删掉 wave 自己。
                if _owner_from_target(os.readlink(entry)) is None:
                    continue
                names.append(entry.name)
    return sorted(set(names))


# -------------------- 链接操作 --------------------

def _replace_symlink(directory, link_name, target):
    # 建立或重指一条链接；已存在（含悬空链接）先删掉再建。
    # 这个链接由我们自己按固定形状生成（相对路径，永远指向 bin/ 下），不来自产物，
    # 所以它不可能越界 —— 与「包自带的符号链接必须检查目标」那条规则（见
    # SECURITY.md）是两回事。产物里的链接由解压产生，需要在解压后单独遍历检查。
    link = directory / link_name
    assert_inside_entry(link, directory, "link path")
    if link.is_symlink() or link.exists():
        link.unlink()
    link.symlink_to(target)
    return link


def _link_commands(name, version):
    # 一个版本要链出去的全部命令：主命令 name，加整树包 bin/ 下的其余可执行文件。
    return [name] + extra_bin_names(name, version)


def _create_versioned_links(name, version, target_dir):
    # 带版本号的链接：{命令}@{版本}。每个已装版本各一条，永远可用。
    for bin_name in _link_commands(name, version):
        if "@" in bin_name:
            continue
        _replace_symlink(target_dir, f"{bin_name}@{version}",
                         link_target(name, version, bin_name))


def create_link(name, version):
    # 建立或重指 bin/{名称}（sudo 包是 sbin/{名称}），连同带版本号的链接。
    name = require_safe_token(name, "package name")
    version = require_safe_token(version, "package version")
    target_dir = link_dir_for(name, version)
    if target_dir == SBIN_DIR:
        _require_sudo_write(name)
    target_dir.mkdir(parents=True, exist_ok=True)

    # 改分类（旧版本在 bin、新版本声明 sudo）时，先清掉另一个目录里指向本包的所有链接。
    # 不能只看主命令：整树包的 fdtget、git-upload-pack 这些附属命令也要跟着搬。
    # 带版本号的旧链接只清「同包同版本」那一条 —— 其它版本的链接还要留着。
    for directory in link_dirs():
        if directory == target_dir or not directory.is_dir():
            continue
        for stale in directory.iterdir():
            if not stale.is_symlink():
                continue
            target = os.readlink(stale)
            if "@" in stale.name:
                if _owner_from_target(target) == (name, version):
                    stale.unlink()
                continue
            if os.path.basename(target) != stale.name:
                continue
            owner = _owner_from_target(target)
            if owner and owner[0] == name:
                stale.unlink()

    # 安装/重装是「我要这个命令」，之前 unlink 的意图作废（不然装完还是没链接）。
    _forget_unlinked(name)

    commands = _link_commands(name, version)
    # 整树包里的其余命令也各链一条，否则 dtc/testdisk 这类装完只剩主命令可用
    for bin_name in commands:
        _replace_symlink(target_dir, bin_name, link_target(name, version, bin_name))

    # 新版本不再提供的附属命令（例如 python3 3.15.2 里 pip 装的 pyinstaller、
    # pygmentize）：不摘掉的话，它们会一直指向旧版本目录；旧版本一删就成了死链。
    keep = set(commands)
    installed = set(installed_versions(name))
    for directory in link_dirs():
        if not directory.is_dir():
            continue
        for entry in directory.iterdir():
            if not entry.is_symlink():
                continue
            target = os.readlink(entry)
            owner = _owner_from_target(target)
            if owner is None or owner[0] != name:
                continue
            if "@" in entry.name:
                # 版本目录已经不在的带版本链接：同一条规则，别让它继续悬着。
                if (owner[1] not in installed
                        and os.path.basename(target) == entry.name.partition("@")[0]):
                    assert_inside_entry(entry, directory, "link path")
                    entry.unlink()
                continue
            if os.path.basename(target) != entry.name or entry.name in keep:
                continue
            assert_inside_entry(entry, directory, "link path")
            entry.unlink()

    _create_versioned_links(name, version, target_dir)

    return target_dir / name


def linked_bin_names(name):
    # bin/ 与 sbin/ 下所有指回 {名称}@{版本} 这个包的命令（含主命令与其余命令）
    names = []
    for directory in link_dirs():
        if not directory.is_dir():
            continue
        for entry in directory.iterdir():
            if not entry.is_symlink() or "@" in entry.name:
                continue
            target = os.readlink(entry)
            if os.path.basename(target) != entry.name:
                continue
            owner = _owner_from_target(target)
            if owner and owner[0] == name:
                names.append(entry.name)
    return sorted(set(names))


def remove_package_links(name):
    """摘掉这个包全部不带版本号的链接：主命令，以及整树包每个附属命令。

    卸载只删「链接名 == 包名」那一条是不够的 —— 整树包还挂着 git-upload-pack、
    fdtdump 这类链接，它们指向的 `bin/<名>@<版本>/` 一删就成了死链：
    命令变成 command not found，`linkquery -a` 还会把它们报成孤儿。
    """
    name = require_safe_token(name, "package name")
    if any(is_sudo_package(name, version) for version in installed_versions(name)):
        _require_sudo_write(name)
    removed = []
    for directory in link_dirs():
        for link_name in linked_bin_names(name):
            link = directory / link_name
            if not (link.is_symlink() or link.exists()):
                continue
            assert_inside_entry(link, directory, "link path")
            link.unlink()
            removed.append(link_name)
    return removed


def remove_versioned_links(name, version):
    """摘掉 `bin/{链接名}@{版本}` 这一类链接（安装时与不带版本号的一起建）。

    整树包的每个可执行文件各有一条（`git-upload-pack@2.56.1`），链接名不等于包名，
    只能靠目标路径里的 `{包名}/{版本}` 段认领。卸载只删主命令那一条会留下这些，
    random_test 的「bin/ 没有残留」就是这么红的。
    """
    name = require_safe_token(name, "package name")
    version = require_safe_token(version, "package version")

    removed = []
    for directory in link_dirs():
        if not directory.is_dir():
            continue
        for entry in directory.iterdir():
            if not entry.is_symlink():
                continue
            # 不带版本号的那一条归 refresh_link 管：还有旧版本时它要降指过去，
            # 一条不剩时才该消失。在这里删掉会把「卸载 2.0 后降到 1.0」变成「没链接」。
            if "@" not in entry.name:
                continue
            target = os.readlink(entry)
            # 链接名去掉 @版本 后缀要与目标文件同名，避免把别的包的同名链接删掉。
            if os.path.basename(target) != entry.name.partition("@")[0]:
                continue
            owner = _owner_from_target(target)
            if owner == (name, version):
                assert_inside_entry(entry, directory, "link path")
                entry.unlink()
                removed.append(entry.name)
    return removed


def remove_link(name):
    name = require_safe_token(name, "package name")
    if any(is_sudo_package(name, version) for version in installed_versions(name)):
        _require_sudo_write(name)
    removed = False
    for directory in link_dirs():
        link = directory / name
        if not (link.is_symlink() or link.exists()):
            continue
        assert_inside_entry(link, directory, "link path")
        link.unlink()
        removed = True
    return removed


def link_package(name, requested_version=None):
    # 把某个已安装的软件包链接到指定版本（默认最高版本），返回版本号；没装返回 None
    versions = installed_versions(name)
    if not versions:
        return None

    version = requested_version
    if not version or version == "latest":
        version = get_max_version(versions)
    elif version not in versions:
        return None

    create_link(name, version)
    return version


# -------------------- 命令解析 --------------------

def _unlinked_file():
    # `wave unlink` 记下的「这个名字我不要链接」。没有状态目录（开发目录）时返回 None ——
    # 那种情况本来也没有可撤销的意图，重新补链是对的。
    state_dir = internal_state_dir()
    return (state_dir / "unlinked") if state_dir else None


def read_unlinked():
    path = _unlinked_file()
    if not path or not path.is_file():
        return set()
    return {line.strip() for line in path.read_text(encoding="utf-8").splitlines() if line.strip()}


def _write_unlinked(names):
    path = _unlinked_file()
    if not path:
        return
    if names:
        path.write_text("\n".join(sorted(names)) + "\n", encoding="utf-8")
    elif path.is_file():
        path.unlink()


def _remember_unlinked(name):
    names = read_unlinked()
    names.add(name)
    _write_unlinked(names)


def _forget_unlinked(name):
    names = read_unlinked()
    if name in names:
        names.discard(name)
        _write_unlinked(names)


def relink_missing(packages=None):
    """把树里新出现的命令补链到 bin/，只补缺的，不动已有的。

    为什么需要它：`pip install black` 会把脚本写进
    `Shore/python3/<版本>/bin/`，而 PATH 上只有 `<根>/bin` 一个目录 ——
    那条命令就永远找不到。这里的规则与安装那一刻相同（见 create_link）：
    整树包 bin/ 下每个可执行文件都该有一条不带版本号的链接。

    只补缺的，是因为已有链接可能指向另一个版本（重指是 `wave link` 的事）。
    `wave unlink` 明确说「不要」的那些名字也跳过 —— 否则用户撤掉的链接
    会被一条 pip 命令悄悄装回来。
    """
    refused = read_unlinked()
    created = []
    for name in (packages or installed_packages()):
        versions = installed_versions(name)
        if not versions:
            continue

        # 带版本号的链接：每个已装版本都补齐（`{命令}@{版本}` 永远可调用）。
        # 它们不以 created 计数/报告：`relink` 的输出沿用「不带版本号链接」的语义。
        for one in versions:
            target_dir = link_dir_for(name, one)
            if not target_dir.is_dir() and not os.access(str(target_dir.parent), os.W_OK):
                continue
            if target_dir.is_dir() and not os.access(str(target_dir), os.W_OK):
                continue
            target_dir.mkdir(parents=True, exist_ok=True)
            for bin_name in _link_commands(name, one):
                if "@" in bin_name:
                    continue
                link = target_dir / f"{bin_name}@{one}"
                if link.is_symlink() or link.exists():
                    continue
                assert_inside_entry(link, target_dir, "link path")
                link.symlink_to(link_target(name, one, bin_name))

        version = linked_version(name)
        if version not in versions:
            version = get_max_version(versions)

        target_dir = link_dir_for(name, version)
        for bin_name in _link_commands(name, version):
            if "@" in bin_name or bin_name in refused:
                continue
            link = target_dir / bin_name
            if link.is_symlink() or link.exists():
                continue
            assert_inside_entry(link, target_dir, "link path")
            link.symlink_to(link_target(name, version, bin_name))
            created.append(bin_name)
    return created


def handle_relink_command(input_string=""):
    targets = input_string.split()[2:]
    created = relink_missing(targets or None)

    if not created:
        silent.say(f"{YELLOW}🌊 Nothing to relink: every command in the tree is already linked.{RESET}")
        return
    silent.say(f"{GREEN}🌊 Relinked {len(created)} command(s): {', '.join(created)}{RESET}")


def parse_targets(input_string):
    # 形如 "wave link ffmpeg@latest -a"；返回 (是否 --all, [目标...])
    words = input_string.split()[2:]

    everything = False
    targets = []
    for word in words:
        if word in ("-a", "--all"):
            everything = True
        elif not word.startswith("-"):
            targets.append(word)
    return everything, targets


# -------------------- wave link --------------------

def handle_link_command(input_string=""):
    everything, targets = parse_targets(input_string)

    if everything:
        targets = installed_packages()
        if not targets:
            print(f"{YELLOW}🌊 No packages installed, nothing to link.{RESET}")
            sys.exit(0)

    if not targets:
        print(f"{RED_BOLD}🌊 Error: Nothing to link. Use 'wave link <name>@latest' or 'wave link --all'.{RESET}")
        sys.exit(1)

    linked = 0
    for target in targets:
        name, _, version = target.partition("@")
        if not installed_versions(name):
            name = indexcache.resolve_alias(name)

        versions = installed_versions(name)
        if not versions:
            print(f"{YELLOW}🌊 Warning: {name} is not installed, skipping.{RESET}")
            continue

        chosen = version
        if not chosen or chosen == "latest":
            chosen = get_max_version(versions)
        elif chosen not in versions:
            print(f"{YELLOW}🌊 Warning: {name}@{chosen} is not installed, skipping.{RESET}")
            continue

        previous = linked_version(name)
        create_link(name, chosen)
        _forget_unlinked(name)

        if previous == chosen:
            silent.say(f"🌊 {name} is already linked to {chosen}")
        elif previous:
            silent.say(f"🌊 {name}: re-linked from {previous} to {chosen}")
        else:
            silent.say(f"🌊 {name}: linked to {chosen}")
        linked += 1

    if linked:
        silent.say(f"{GREEN}🌊 Linked {linked} package(s).{RESET}")
    else:
        print(f"{YELLOW}🌊 Nothing was linked.{RESET}")
    sys.exit(0)


# -------------------- wave unlink --------------------

def handle_unlink_command(input_string=""):
    everything, targets = parse_targets(input_string)

    if everything:
        targets = unversioned_links()
        if not targets:
            print(f"{YELLOW}🌊 No unversioned links found, nothing to unlink.{RESET}")
            sys.exit(0)

    if not targets:
        print(f"{RED_BOLD}🌊 Error: Nothing to unlink. Use 'wave unlink <name>' or 'wave unlink --all'.{RESET}")
        sys.exit(1)

    unlinked = 0
    for target in targets:
        raw_name = target.partition("@")[0]
        name = raw_name if installed_versions(raw_name) else indexcache.resolve_alias(raw_name)
        # 整树包的其余命令也一起摘掉，不然 bin/ 里会留下没人认领的软链
        removed = remove_package_links(name)
        if removed:
            _remember_unlinked(name)
            silent.say(f"🌊 {', '.join(removed)}: unlinked")
            unlinked += 1
        else:
            print(f"{YELLOW}🌊 Warning: {name} has no unversioned link, skipping.{RESET}")

    if unlinked:
        silent.say(f"{GREEN}🌊 Unlinked {unlinked} package(s).{RESET}")
    else:
        print(f"{YELLOW}🌊 Nothing was unlinked.{RESET}")
    sys.exit(0)


# -------------------- wave linkquery --------------------

NOT_LINKED = "(not linked)"

# 行首的 "🌊 " 在终端占三列，而 len("🌊 ") 只有 2 —— 算宽度时按 3 来。
LINK_PREFIX_WIDTH = 3


def _link_rows(rows):
    """把 (名字, 版本) 排成 `名字 => 版本`，按终端宽度自动决定一列还是两列。

    名字与版本各自按本次输出里最长的补齐，`=>` 才对得齐；补出来的尾部空格由
    common.list_columns 在行尾剪掉。
    """
    if not rows:
        return []

    # "(not linked)" 也占一列版本，否则它会把右边那列顶歪。
    name_width = max(len(name) for name, _ in rows)
    version_width = max(len(version) for _, version in rows)
    cells = [f"{name:<{name_width}} => {version:<{version_width}}" for name, version in rows]
    return common.fit_columns(cells, prefix_width=LINK_PREFIX_WIDTH)


def _link_notice(message, raw, colour):
    """坏链接的提示。--raw 时进 stderr、不带 🌊 与颜色 —— stdout 要留给可解析的行。"""
    if raw:
        print(message, file=sys.stderr)
    else:
        print(f"{colour}🌊 {message}{RESET}")


def report_all_links(raw=False):
    """`linkquery -a`：按**包名**逐个报，而不是按 bin/ 里的条目名。

    整树包会给树里的每个可执行文件各建一条链接（git 的 git-upload-pack、
    dtc 的 fdtget…）。拿这些名字去 bin/ 里找 {名字}@{版本} 目录永远找不到，
    于是每台装了 git / dtc / testdisk 的机器上 `linkquery -a` 都会吐一片
    「is not linked」并以 1 退出 —— 而链接其实好得很。名单取自 bin/，才是包。

    `--raw` 给的是**完整链接表**：每一条不带版本号的链接一行 `名字@版本`，
    含整树包的附属命令，不含没链接的包。与 `wave list --raw` 同一种形状。
    """
    if not unversioned_links():
        if not raw:
            print(f"{YELLOW}🌊 No unversioned links found.{RESET}")
        sys.exit(0)

    # 退出码只表达「有坏链接」：一个装好但没链接的包只是状态，不是错误 ——
    # 用户可以自己决定要不要 link 它，脚本也不该因此判定这台机器有问题。
    missing = 0
    rows = []
    linked = []
    packages = set(installed_packages())

    for name in installed_packages():
        version = linked_version(name)
        if version is None:
            rows.append((name, NOT_LINKED))
        elif version not in installed_versions(name):
            _link_notice(f"Error: {name} points to {name}@{version}, which is not installed.",
                         raw, RED_BOLD)
            missing += 1
        else:
            rows.append((name, version))
            linked.append((name, version))

    # 反过来也要查：链接还在、包目录没了（手删 bin，或卸载漏删链接）。只按包名
    # 走一遍永远发现不了这种 —— 而它正是「昨天还好好的命令今天 command not found」。
    for link_name in unversioned_links():
        if link_name in packages:
            continue  # 主命令已经在上面按包报过了
        owner = _link_owner(link_name)
        if owner is None:
            _link_notice(f"Warning: bin/{link_name} is not a link Summerwave made.",
                         raw, YELLOW)
            missing += 1
        elif owner[0] not in packages or owner[1] not in installed_versions(owner[0]):
            _link_notice(f"Error: {link_name} points to {owner[0]}@{owner[1]}, "
                         f"which is not installed.", raw, RED_BOLD)
            missing += 1
        else:
            linked.append((link_name, owner[1]))

    if raw:
        for link_name, version in linked:
            print(f"{link_name}@{version}")
    else:
        for line in _link_rows(rows):
            print(f"🌊 {line}")

    sys.exit(1 if missing else 0)


def handle_linkquery_command(input_string=""):
    # 查询不带版本号的链接当前指向哪个版本：wave linkquery ffmpeg -> 🌊 ffmpeg => 9.0
    everything, targets = parse_targets(input_string)
    raw = "--raw" in input_string.split()

    # 裸 `wave linkquery` 与 `--all` 同义：这个命令不带参数时，想问的就是「全都
    # 指向哪儿」。报「缺包名」等于让用户再敲一次 -a，没有第二种可能想表达的意思。
    if everything or not targets:
        report_all_links(raw)

    missing = 0
    rows = []
    for target in targets:
        raw_name = target.partition("@")[0]
        name = raw_name if installed_versions(raw_name) else indexcache.resolve_alias(raw_name)
        version = linked_version(name)
        if version is None:
            # 整树包的附属命令：名字不是包，但链接确实是 Summerwave 建的。
            # 说它「is not linked」是假话，还会让人以为坏了。
            owner = _link_owner(name)
            if owner is None:
                rows.append((name, NOT_LINKED))
                missing += 1
            elif owner[1] not in installed_versions(owner[0]):
                _link_notice(f"Error: {name} points to {owner[0]}@{owner[1]}, "
                             f"which is not installed.", raw, RED_BOLD)
                missing += 1
            else:
                rows.append((name, f"{owner[0]}@{owner[1]}"))
        elif version not in installed_versions(name):
            _link_notice(f"Error: {name} points to {name}@{version}, which is not installed.",
                         raw, RED_BOLD)
            missing += 1
        else:
            rows.append((name, version))

    if raw:
        for name, version in rows:
            if version != NOT_LINKED:
                print(f"{name}@{version}")
    else:
        for line in _link_rows(rows):
            print(f"🌊 {line}")

    sys.exit(1 if missing else 0)


# -------------------- 直接运行 --------------------

def main():
    words = sys.argv[1:]
    if words and words[0] == "link":
        handle_link_command("wave link " + " ".join(words[1:]))
    elif words and words[0] == "unlink":
        handle_unlink_command("wave unlink " + " ".join(words[1:]))
    elif words and words[0] == "linkquery":
        handle_linkquery_command("wave linkquery " + " ".join(words[1:]))

    print(f"{RED_BOLD}🌊 Error: Unknown argument.{RESET}")
    print("🌊 Usage: linker.py link <name>@latest | link --all | unlink <name> | unlink --all | linkquery <name>")
    sys.exit(1)


if __name__ == "__main__":
    main()
