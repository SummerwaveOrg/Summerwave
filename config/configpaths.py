#!/usr/bin/env python3

# configpaths.py
# 安装根与运行时布局。
#
# 安装根是**写死**的，没有配置文件、没有候选目录、也没有优先级：macOS 是
# /opt/macwave，Linux 是 /home/linuxwave/.linuxwave（见 config/platforminfo.py）。
# 以前那条「/opt/macwave_config 优先于 ~/.config/macwave_config」的读取链整个
# 删掉了 —— 一台机器只该有一棵树，装在哪里是产品决定，不是用户配置。
#
# 唯一的例外是测试根：SUMMERWAVE_TEST（同义 SUMMERWAVE_TEST_ROOT；旧名
# MACWAVE_TEST / LINUXWAVE_TEST 及其 _TEST_ROOT 也算）把某个目录当成 /，
# rooted() 负责把写死的绝对路径映射进去。

import os
import stat
import sys
import unicodedata
from pathlib import Path

# 环境变量的名字只有一处（config/envvar.py）。本文件是它的同层邻居，
# 也是「测试根」这条路径上唯一的读取者。
import envcompat
import envvar
import platforminfo


# -------------------- 颜色定义 --------------------

RED_BOLD = '\033[1;31m'
RESET = '\033[0m'


# -------------------- 测试根（隔离） --------------------

def test_root_name():
    """测试根的环境变量名：三个前缀里第一个有值的，每个前缀认 `_TEST` 与 `_TEST_ROOT`。

    `SUMMERWAVE_TEST` / `SUMMERWAVE_TEST_ROOT` 是同义词（旧前缀 MACWAVE_ /
    LINUXWAVE_ 同样两拼）；同一个前缀下 `_TEST` 优先于 `_TEST_ROOT`，与
    envvar.TEST_ROOT 的默认名一致。

    为什么不用 envvar.TEST_ROOT 一个名字：这里是整个程序**最早**被读的东西
    （configerror 一上来就要判「装了没」），早到 envcompat 的别名对齐都可能还没
    跑过。测试脚本与装机脚本都还写着旧名，所以这里自己把这几个名字都看一眼。
    """
    for prefix in envcompat.PREFIXES:
        for suffix in ("TEST", "TEST_ROOT"):
            name = prefix + suffix
            if (os.environ.get(name) or "").strip():
                return name
    return envvar.TEST_ROOT


def _resolve_test_root():
    # 测试根指向一个目录时，程序把这个目录当作 /：所有绝对路径都挂到它
    # 下面，HOME 也搬进去，于是配置目录、安装目录、下载缓存全落在里面，完全不
    # 碰真实系统。没设置时（正常使用）一切照旧。
    raw = (os.environ.get(test_root_name()) or "").strip()
    if not raw:
        return None

    if raw == "~" or raw.startswith("~/"):
        real_home = os.environ.get("HOME") or str(Path.home())
        raw = real_home + raw[1:]

    root = Path(raw)
    if not root.is_absolute():
        root = Path.cwd() / root
    root = root.resolve()
    root.mkdir(parents=True, exist_ok=True)
    return root


TEST_ROOT = _resolve_test_root()

if TEST_ROOT is not None:
    # HOME 一起搬进测试根：~/.local 与 ~/.config 下的东西都该隔离。
    # 子进程（bash 脚本）继承这个 HOME，所以整条链路都在测试根里。
    _real_home = Path(os.environ.get("HOME") or Path.home())
    _test_home = TEST_ROOT / (_real_home.relative_to("/") if _real_home.is_absolute() else "home")
    _test_home.mkdir(parents=True, exist_ok=True)
    os.environ["HOME"] = str(_test_home)
    # 子进程（含 shell 脚本）继承 HOME，也就继承了这份重定向 —— 不必再导出
    # 任何「测试根在哪」的变量：那些脚本自己读（旧名也认，见 test_root_name）。


def rooted(path):
    # 把绝对路径映射到测试根之下；没开测试模式时原样返回。
    # 例如 /opt/macwave → $SUMMERWAVE_TEST/opt/macwave
    path = Path(path)
    if TEST_ROOT is None or not path.is_absolute():
        return path
    return TEST_ROOT / path.relative_to("/")


# -------------------- 代理（--proxy） --------------------
#
# `--proxy` 的解析与「写进环境变量」都搬到 cli/common.py 了：它是公共旗标，
# 必须与三档超时、--skip-ssl 走同一条路径，否则 install 校验、selfupdate 静默忽略。
# 这里不再提供 proxy_value_from / apply_proxy_from_command_line —— 留着它们就等于
# 留了第二条解析路径。

# -------------------- 安装树自带的状态 --------------------
#
# State lives in the tree: <prefix>/var/config.sh. 没有外部配置目录，也没有
# 「系统级优先」—— 安装根本身写死在 config/platforminfo.py，不需要再去两个
# 固定目录里找一个写着路径的 JSON。
#
# 形态用 `.sh` 而不是 JSON：install.sh / selfupdate.sh 是 shell 脚本，写它就一行
# heredoc（不必调 Python、也不必担心 JSON 转义）；Python 侧解析 `KEY='value'` 也
# 只是几行。两种语言都能读，JSON 做不到「shell 侧零成本」。
#
# 内容（都带引号，值里有空格/斜杠也不用转义）：
#
#   MACWAVE_VERSION='4.7.0'
#   MACWAVE_BUILD='328B1519'
#   MACWAVE_INSTALLED_AT='2026-11-26T08:00:00Z'
STATE_DIR_NAME = "var"
STATE_FILE_NAME = "config.sh"


# -------------------- 运行时布局 --------------------
#
# 安装树里「东西放哪」的**唯一来源**。以前 bin/ 与 links/ 的字面量散在七八个
# 模块里各拼一次，改布局要一处一处追；现在调用方一律走下面的函数。
#
# 0.1.0 起只有一处放"解开的软件包"，包与依赖同构：
#
#   <根>/Shore/<名>/<版本>/…            编译好的软件包（Bottle 解开就长这样）
#   <根>/Shore/<名>/<版本>/Note         收据（JSON，见 pkg/receipt.py）
#   <根>/bin/<命令> -> ../Shore/<名>/<版本>/bin/<命令>    PATH 里唯一的目录
#
# 以前是 <根>/bin/<名>@<版本>/ 与 <根>/deps/<依赖名>/<依赖名>@<版本>/ 两处并存，
# 靠目录区分"用户显式装的"与"被带进来的"；现在两者同构，靠 Note 里的 requested
# 字段区分。好处：依赖升级不会在树上长出第三层，卸载只要看一个根。
#
# 下面这几个函数是**唯一**的拼接点：改布局只改这里，调用点不用动。
# （历史上 bin/ 既是"包树"又是 PATH 目录，所以老代码里 BIN_DIR 有两种含义；
# 0.1.0 把它们分开了：PAYLOAD_ROOT 是包树，BIN_DIR 只放链接。）
PAYLOAD_ROOT_NAME = "Shore"
BIN_DIR_NAME = "bin"
SBIN_DIR_NAME = "sbin"
LIBEXEC_DIR_NAME = "libexec"
RECEIPT_NAME = "Note"


def payload_root(prefix=None):
    # 所有解开的软件包（含依赖）都在这下面：<根>/Shore
    return (prefix or load_prefix()) / PAYLOAD_ROOT_NAME


def bin_dir(prefix=None):
    # 普通命令的链接目录；PATH 里唯一要加的目录。
    return (prefix or load_prefix()) / BIN_DIR_NAME


def sbin_dir(prefix=None):
    # 本项目语义：sudo binary；进 PATH（便于 command -v），执行时仍需 sudo。
    return (prefix or load_prefix()) / SBIN_DIR_NAME


def libexec_dir(prefix=None):
    # 客户端自己用的内部可执行文件（目前是自带 curl），不是给用户敲的命令。
    return (prefix or load_prefix()) / LIBEXEC_DIR_NAME


def pkg_dir(name, version, prefix=None):
    # 软件包的目标目录：<根>/Shore/<包名>/<版本>/
    name = require_safe_token(name, "package name")
    version = require_safe_token(version, "package version")
    return payload_root(prefix) / name / version


def dep_dir(name, version, prefix=None):
    # 依赖的目标目录：与包完全同构（<根>/Shore/<名>/<版本>/），只是 Note 里
    # requested=False。已经不是"依赖名再套一层"了。
    name = require_safe_token(name, "dependency name")
    version = require_safe_token(version, "dependency version")
    return payload_root(prefix) / name / version


def self_install_root():
    # 本模块装在 <prefix>/config/configpaths.py，所以安装根是它的上两级。
    # 用 resolve() 是为了兼容经软链接调用的情况（<prefix>/lib/wave 就是个启动器）。
    return Path(__file__).resolve().parent.parent


def internal_state_dir():
    # 树内状态目录；<prefix>/var/config.sh 不存在时返回 None（开发目录）。
    #
    # 先看写死的安装根，再看代码自身的位置：正常安装里两者是同一棵树；而直接从
    # 仓库/解开的目录里跑（测试、selfupdate 的临时副本）时，只有后者存在。
    for prefix in (load_prefix(), self_install_root()):
        state_dir = prefix / STATE_DIR_NAME
        if (state_dir / STATE_FILE_NAME).is_file():
            return state_dir
    return None


def read_state_values(state_file):
    # 解析 config.sh：只认 `KEY='value'` 与 `KEY="value"`、`KEY=value` 三种写法。
    # 不执行它 —— 这个文件由安装器生成、用户也可能手改，读比 source 安全。
    values = {}
    try:
        text = Path(state_file).read_text(encoding="utf-8")
    except OSError:
        return values
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, raw = line.partition("=")
        key = key.strip()
        raw = raw.strip()
        if len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in ("'", '"'):
            raw = raw[1:-1]
        if key:
            values[key] = raw
    return values


# -------------------- 安装根 --------------------

def load_prefix():
    # 写死的安装根（config/platforminfo.py），测试根下由 rooted() 映射。
    # 没有环境变量覆盖、没有配置文件、没有候选目录 —— 一台机器只有一棵树。
    return rooted(platforminfo.default_prefix())


def installed_version():
    # 这棵树的版本号，来自 <prefix>/var/config.sh。没装好、或状态文件缺这一项时
    # 返回 None（调用方显示 unknown），不要猜。
    state_dir = internal_state_dir()
    if state_dir is None:
        return None
    value = read_state_values(state_dir / STATE_FILE_NAME).get("MACWAVE_VERSION", "")
    return value or None


def installed_channel():
    # 这棵树跟的是哪条流（`stable` / `preview`）。没写过时返回 None，调用方按
    # stable 处理 —— 0.1.0 之前的树没有这个字段。
    state_dir = internal_state_dir()
    if state_dir is None:
        return None
    value = read_state_values(state_dir / STATE_FILE_NAME).get("MACWAVE_CHANNEL", "")
    return value or None


def installed_build():
    # 构建号（`323R1250` 这种）。RC 渠道靠它区分同一版本的第几次构建。
    state_dir = internal_state_dir()
    if state_dir is None:
        return None
    value = read_state_values(state_dir / STATE_FILE_NAME).get("MACWAVE_BUILD", "")
    return value or None


def to_tilde(path):
    # 家目录里的路径显示成 ~/…，其余原样返回。
    # 边界必须按「整段」判断：只写 startswith(home) 会把 /Users/you2 折成 ~2。
    # 先按字面比一次；不一致再比 realpath —— macOS 的 $HOME 常是 /Users/x，
    # 而 /tmp/... 会被解析成 /private/tmp/...，字面比对会漏掉。
    home = os.path.expanduser("~").rstrip("/")
    path = str(path)
    for prefix, candidate in ((home, path),
                             (os.path.realpath(home), os.path.realpath(path))):
        if candidate == prefix:
            return "~"
        if candidate.startswith(prefix + "/"):
            return "~" + candidate[len(prefix):]
    return path


# -------------------- 名字与版本号的安全校验 --------------------
#
# 包名、版本号、可执行文件名既来自命令行，也来自远端数据（@common / deps 字段），
# 之后会被拼进 URL 和文件路径，还会以换行分隔的长字符串形式交给 shell。
#
# 这里按 **Unicode 类别** 做白名单，而不是列 ASCII 字符：这样中文、日文、带重音的
# 拉丁字母都能当包名，同时下面这些危险字符因为类别不在白名单里而自然落榜——
#   /  \              分隔符，唯一能改变目录层级的字符（Um, Po）
#   空格、NBSP          空白（Zs）——能把一个参数劈成两个
#   \n \r \t 等控制字符   （Cc）——会截断 mw_parse_info 的换行分隔协议，等价于往 shell 多塞字段
#   U+2028/U+2029      行/段分隔符（Zl/Zp）
#   $ ` ' " ; | & ( )   符号类（Sc/Sk/Po/Ps/Pe），shell 元字符
#   %  @  :  =  ,  ~ 等   标点/符号类，除非显式列进 ALLOWED_PUNCT
#
# 名字仍要过一遍 assert_inside 才能真正落盘：字符规则是早失败、报错清楚，
# 路径包含检查才是防穿越的硬保障。

# 字母、组合符号（重音）、数字。中文属 Lo，é 属 Ll（或 L+Mn），均在此列。
NAME_CATEGORIES = frozenset({
    'Lu', 'Ll', 'Lt', 'Lm', 'Lo',   # 字母
    'Mn', 'Mc', 'Me',               # 组合符号，如 e + U+0301
    'Nd', 'Nl', 'No',               # 数字
})

# 首字符必须是字母或数字：挡住开头的 -（选项注入）、. 与组合符号（同形异义伪装）。
START_CATEGORIES = frozenset({'Lu', 'Ll', 'Lt', 'Lm', 'Lo', 'Nd', 'Nl', 'No'})

ALLOWED_PUNCT = frozenset('._+-')
# MacWave 4.0 的落盘名是「包名@版本.架构.扩展名」，所以文件名多放行一个 @。
# @ 在 shell 里无特殊含义（全程引号引用），进 URL 时由 payload_url 编码成 %40。
ALLOWED_PUNCT_FILENAME = ALLOWED_PUNCT | {'@'}

# 单个路径段上限。非 ASCII 一个字最多占 4 字节，而 macOS 的 NAME_MAX 是 255 字节，
# 所以除了字符数还要卡字节数，否则长中文包名会在落盘时才炸「File name too long」。
MAX_NAME_CHARS = 128
MAX_NAME_BYTES = 200


def _category(ch):
    return unicodedata.category(ch)


def _matches(value, punct):
    value = str(value)
    if not value or len(value) > MAX_NAME_CHARS:
        return False
    if '..' in value:
        return False
    if len(value.encode('utf-8')) > MAX_NAME_BYTES:
        return False
    if _category(value[0]) not in START_CATEGORIES:
        return False
    return all(ch in punct or _category(ch) in NAME_CATEGORIES for ch in value)


def is_safe_token(value):
    return _matches(value, ALLOWED_PUNCT)


def is_safe_filename(value):
    return _matches(value, ALLOWED_PUNCT_FILENAME)


def _reject(what, value, punct):
    print(f"{RED_BOLD}🌊 Error: Unsafe {what}: {value!r}{RESET}")
    print(f"{RED_BOLD}🌊 Allowed: letters, digits, and {''.join(sorted(punct))} "
          f"(must start with a letter or digit).{RESET}")
    print(f"{RED_BOLD}🌊 Path separators, whitespace, control characters "
          f"and shell metacharacters are never allowed.{RESET}")
    sys.exit(1)


def require_safe_token(value, what):
    # 不合法直接退出：这类输入没有任何"宽松解释"的余地
    if not is_safe_token(value):
        _reject(what, value, ALLOWED_PUNCT)
    return str(value)


def require_safe_filename(value, what="file name"):
    if not is_safe_filename(value):
        _reject(what, value, ALLOWED_PUNCT_FILENAME)
    return str(value)


def _inside_failure(resolved, resolved_root, what):
    print(f"{RED_BOLD}🌊 Error: Unsafe {what} escapes {resolved_root}: {resolved}{RESET}")
    sys.exit(1)


def assert_inside(path, root, what):
    # 归一化后确认路径没有跑到 root 外面（防 ../ 与软链接穿越）。
    # 只做校验、不改写调用方的路径，避免改变既有行为。
    # **跟随**最后一段的软链接：用于会被写进去或递归删除的路径。
    #
    # 这里是路径越界规则的唯一实现。软件包**自带**的符号链接走的是另一条路：
    # 它们由解压产生，需要单独遍历整棵树、逐个解析目标 —— 规则是「解析后落在
    # prefix 之外就拒绝」，唯一例外是 /bin /sbin /usr/bin /usr/sbin /usr/lib
    # /usr/libexec /System /Library/Apple（SIP 保护，且不含隐私文件）。
    # 详见 SECURITY.md「Symbolic links: the rule and its one exception」。
    resolved_root = Path(root).resolve()
    resolved = Path(path).resolve()
    if resolved != resolved_root and resolved_root not in resolved.parents:
        _inside_failure(resolved, resolved_root, what)
    return resolved


def assert_inside_entry(path, root, what):
    # 与 assert_inside 相同，但**不跟随**最后一段的软链接。bin/ 下的链接本身就
    # 是软链接，指向 Shore/<名>/<版本>/ 里的可执行文件：跟随过去会把"删除/重指这个
    # 链接"这种再正常不过的操作误判成越界。只能用于"操作链接本身"、不会穿透写入的调用点。
    #
    # 选哪个：「这个链接文件本身在不在树内」用这个；「顺着它写会不会跑出去」用
    # assert_inside。两者不能互换。
    resolved_root = Path(root).resolve()
    candidate = Path(path)
    if candidate.name in ("", ".", ".."):
        _inside_failure(candidate, resolved_root, what)
    resolved = candidate.parent.resolve() / candidate.name
    if resolved != resolved_root and resolved_root not in resolved.parents:
        _inside_failure(resolved, resolved_root, what)
    return resolved


# -------------------- 产物里的符号链接 --------------------
#
# 规则（SECURITY.md「Symbolic links: the rule and its one exception」）：
# 软件包里带的符号链接，解析后必须落在 prefix 内；落在外面一律拒绝。
#
# 为什么要单独做这件事：归档解压只过滤成员**名字**里的 `../`，与链接**目标**无关。
# 实测 Python 3.15 的 tarfile：filter='tar' 会把 `x -> /etc/hosts` 原样解出来，
# 只有 filter='data' 才拒绝（但它连 conda 包需要的合法链接一起拒）。
# unzip 与 tar 命令行同样不管目标。所以越界链接只能解压之后自己扫。
#
# 危害两头：链接指向隐私文件 → 随包附带的程序读到不该读的东西；链接指向
# Summerwave 之后要写的路径（.part → mv、安装时的落盘、卸载的 rm -rf）
# → 以用户身份在树外写或删。
#
# 例外只给系统库位置，两个条件必须同时成立：SIP 连 root 都拒绝写这些路径，
# 且那里只有操作系统自带的二进制与库、没有用户数据。

SYSTEM_LINK_PREFIXES = (
    "/bin",
    "/sbin",
    "/usr/bin",
    "/usr/sbin",
    "/usr/lib",
    "/usr/libexec",
    "/System",
    "/Library/Apple",
)


def _under(path, prefix):
    return path == prefix or path.startswith(prefix + os.sep)


def is_system_link_target(resolved):
    """链接目标是否落在豁免的系统库位置（SIP 保护、不含隐私文件）。"""
    text = str(resolved)
    return any(_under(text, prefix) for prefix in SYSTEM_LINK_PREFIXES)


def escaping_links(root):
    """遍历 root，返回 [(条目, 说明)] —— 越界的**符号链接**与树外的**硬链接**。

    符号链接按路径判定：解析之后落在 root 与豁免之外就算越界。不跟随目录软链接
    （否则可能绕进别的树里无限走），但每个链接本身都会被解析，包括指向目录的；
    悬空链接也照常判定 —— resolve() 不要求目标存在。

    硬链接没有「目标路径」可查 —— 它就是同一个 inode 的另一个目录项，`is_symlink()`
    是 False。但它留下可数的证据：`st_nlink` 大于「树内持有该 inode 的路径数」时，
    说明还有链接在树外。查不到那条链接在哪，但「它存在」足以拒绝 —— 后果是后续
    写入（重定位、卸载）会作用到树外的原件。

    这条检查是**事后兜底**：真正的拦截发生在解压期（见 tar_guard），因为事后无法
    撤销「已经写穿」的部分。
    """
    resolved_root = Path(root).resolve()
    found = []
    holders = {}          # (dev, ino) -> 树内持有该 inode 的路径
    for dirpath, dirnames, filenames in os.walk(resolved_root, followlinks=False):
        for name in dirnames + filenames:
            candidate = Path(dirpath) / name
            if candidate.is_symlink():
                try:
                    target = Path(os.readlink(candidate))
                except OSError:
                    continue
                if not target.is_absolute():
                    target = candidate.parent / target
                try:
                    resolved = target.resolve()
                except (OSError, RuntimeError):
                    # 自我引用或过长的链：没法解析，按越界处理（拒绝比放行安全）
                    found.append((candidate, target))
                    continue
                if resolved != resolved_root and resolved_root not in resolved.parents:
                    if not is_system_link_target(resolved):
                        found.append((candidate, resolved))
                continue
            try:
                info = candidate.stat()
            except OSError:
                continue
            if stat.S_ISREG(info.st_mode) and info.st_nlink > 1:
                holders.setdefault((info.st_dev, info.st_ino), []).append(candidate)
    for paths in holders.values():
        try:
            nlink = paths[0].stat().st_nlink
        except OSError:
            continue
        if nlink > len(paths):
            found.append((paths[0],
                          f"its inode has {nlink - len(paths)} more name(s) outside this tree"))
    return found


def link_target_escapes(root, base, linkname):
    """`linkname` 解析之后是否落在 root 之外（且不在系统豁免里）。

    base 是「相对路径的起点」：符号链接相对它所在目录，硬链接相对归档根。
    """
    resolved_root = Path(root).resolve()
    target = Path(linkname)
    if not target.is_absolute():
        target = Path(base) / target
    try:
        resolved = target.resolve()
    except (OSError, RuntimeError):
        return True
    if resolved == resolved_root or resolved_root in resolved.parents:
        return False
    return not is_system_link_target(resolved)


def tar_guard(root):
    """给 `tarfile.extractall(filter=...)` 用的过滤器：越界链接在**落盘前**就被拒。

    与事后扫描同一条规则（`link_target_escapes` 复用 `is_system_link_target`），
    区别只在时机：归档里先放 `x -> /etc`、再用成员 `x/passwd` 写穿时，事后检查
    只能看见那条链接，写出去的东西已经收不回来了。Python 3.14 的 filter='tar'
    恰好也挡得住这一种，但那是它的实现细节，不是我们的策略 —— 所以自己兜。
    """
    resolved_root = Path(root).resolve()

    def guard(member, dest_path):
        if member.issym() or member.islnk():
            # 符号链接的名字相对它所在目录；硬链接的名字相对归档根（tar 的定义）。
            base = resolved_root if member.islnk() else Path(dest_path).parent
            if link_target_escapes(resolved_root, base, member.linkname):
                raise ValueError(
                    f"{member.name} -> {member.linkname} would leave {resolved_root}")
        return member

    return guard


def assert_links_inside(root, what):
    """越界的链接（符号链接或硬链接）是致命错误；通过时返回 None。"""
    offenders = escaping_links(root)
    if not offenders:
        return
    print(f"{RED_BOLD}🌊 Error: {len(offenders)} link(s) in {what} reach outside "
          f"{Path(root).resolve()}{RESET}", file=sys.stderr)
    for link, target in offenders[:10]:
        print(f"   {link} -> {target}", file=sys.stderr)
    if len(offenders) > 10:
        print(f"   … and {len(offenders) - 10} more", file=sys.stderr)
    print("🌊 A link that leaves the install root can read private files, or make a later "
          "write (relocation, rename, uninstall) land outside the tree.", file=sys.stderr)
    print(f"🌊 Only these locations are exempt: {', '.join(SYSTEM_LINK_PREFIXES)}", file=sys.stderr)
    print("🌊 Refusing this payload. Report it to the index maintainer.", file=sys.stderr)
    sys.exit(1)


# -------------------- 当前生效的状态目录 --------------------

STATE_DIR = internal_state_dir() or (self_install_root() / STATE_DIR_NAME)
STATE_FILE = STATE_DIR / STATE_FILE_NAME


if __name__ == "__main__":
    # 唯一的命令行入口：解压之后由 depsmanager.sh 调用，检查产物里的符号链接。
    #   python3 config/configpaths.py --check-links <目录> <描述，仅用于报错>
    if len(sys.argv) >= 3 and sys.argv[1] == "--check-links":
        assert_links_inside(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else sys.argv[2])
        sys.exit(0)
    print("🌊 This module is not meant to be run directly.")
    print("🌊 It is used internally by the other Summerwave modules.")
    sys.exit(1)
