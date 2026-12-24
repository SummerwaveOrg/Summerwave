#!/usr/bin/env python3

# pkginstaller.py

import os
import sys
import shutil
import time
import platform
import subprocess
import difflib
import hashlib
import re
from pathlib import Path


# -------------------- 颜色定义 --------------------

RED = '\033[31m'
RED_BOLD = '\033[1;31m'
GREEN = '\033[32m'
YELLOW = '\033[33m'
RESET = '\033[0m'

# -------------------- 配置加载 --------------------

from configpaths import (
    assert_inside,
    installed_version,
    load_prefix,
    payload_root,
    pkg_dir,
    require_safe_filename,
    require_safe_token,
)
import catalog
import common
import curl as curl_tool
import consent
import errorcode
import indexcache
import platforminfo
import domains
import tls
import flags as flags_module
import timeouts
import silent
import steplog
import progressjson
from suggest import closest_name, name_examples


# 下载中途连接被重置 / 超时时的自动重试次数（仅非交互场景）。
# 为什么需要：交互终端可以问「要不要重试」，而 -s、CI、`< /dev/null` 这些场景
# 没有人能回答 —— 旧实现在那里直接把整次安装判死。2026-11-21 的 random-test
# 就是这么红的：14.6 MB 下到一半连接被重置（ConnectionResetError 54），
# pty 里无人应答，安装以 rc=1 结束，而日志只留下一句「平均超速」。
AUTO_RETRIES = 2
AUTO_RETRY_DELAY = 2      # 秒；按第几次线性退避

# 续传时先把文件尾部剪掉这么多字节，再从剪完的位置要 Range。
#
# 为什么不能直接续：被掐断的那一轮，最后落盘的字节可能只写了半个块 —— 页缓存
# 未刷完、进程被 SIGKILL、对端在块中间关连接，都会留下这样的尾巴。它写进文件后
# 没有任何办法在本地认出「从这里开始就不对了」，只有最后的 sha256 能发现，而那时
# 整个包已经下完了：11 MB 白下，用户还得再跑一遍。
#
# 剪掉一小段再续，等于让「重下的是完整块」。损坏窗口的上限来自三个物理粒度，
# 与包多大无关：传输块 8 KiB（iter_content）+ 未刷的写缓冲 8 KiB + 文件系统页
# 16 KiB（Apple Silicon；x86 是 4 KiB）≈ 32 KiB。256 KiB 是它的 8 倍余量；
# 再往下（64 KiB 只有 2 倍）就换不来什么了 —— 剪得不够的后果不是多花几十 KB，
# 而是 sha256 不符、整包重下。代价：34 MB 的包多 0.75%，一次续传千分之几。
RESUME_OVERLAP = 256 * 1024


def github_api_headers(url):
    # api.github.com 未认证只有 60 次/小时，CI Runner / 办公网常常整栋楼共用一个出口 IP，
    # 很容易被限流（表现是 "Cannot fetch package list."）。有 token 就带上；
    # 只发给 api.github.com，raw.githubusercontent.com 与各下载站都不带。
    if "api.github.com" not in url:
        return {}
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if not token:
        return {}
    return {"Authorization": f"Bearer {token}"}


def get_version():
    return installed_version() or "unknown"


PREFIX = load_prefix()
DOWNLOAD_TMP = PREFIX / "downloads" / "tmp"

# -------------------- 依赖库检查 --------------------

try:
    import requests
    # ChunkedEncodingError 也要：响应体读到一半连接被断开时 requests 抛的是它，
    # 而它不是 ConnectionError 的子类（MRO: RequestException + OSError）。
    # 2026-11-21 那次 14.6 MB 下载中断正是这一类，旧代码落进最后的 except Exception，
    # 直接失败、没有重试。
    from requests.exceptions import (
        HTTPError, ConnectionError, Timeout, ChunkedEncodingError,
    )
except ImportError:
    print(f"{RED_BOLD}🌊 Error: 'requests' library is not installed.{RESET}")
    print(f"{RED_BOLD}🌊 Please install it using: pip3 install requests{RESET}")
    sys.exit(1)

try:
    # 这里只为了确认 packaging 可用：真正用到它的是 versioncompare，
    # 但那条路要等到比较版本号时才会走到，而缺依赖应当在启动时就说清楚。
    # 导入后的名字不参与计算，所以显式标 F401。
    from packaging.version import parse as parse_version, InvalidVersion  # noqa: F401
except ImportError:
    print(f"{RED_BOLD}🌊 Error: 'packaging' library is not installed.{RESET}")
    print(f"{RED_BOLD}🌊 Please install it using: pip3 install packaging{RESET}")
    sys.exit(1)

try:
    from rich.progress import (
        Progress, BarColumn, DownloadColumn, TextColumn,
        TimeRemainingColumn,
    )
    from rich.console import Console
    RICH_AVAILABLE = True
except ImportError:
    RICH_AVAILABLE = False

try:
    from depsinstaller import (
        install_dependencies, parse_common_fields, get_field, get_deps,
    )
except ImportError as error:
    print(f"{RED_BOLD}🌊 Error: 'surfboard' module is not available ({error}).{RESET}")
    sys.exit(1)


# -------------------- 辅助函数 --------------------

DEFAULT_TIMEOUT = 30

# 时长解析只有一份实现，在 lib/timeouts.py —— 它被 lib/ 与 surfboard/ 共用，
# 放在 pkg/ 会让 lib/selfupdate.py 反过来依赖 pkg/。这里保留名字给旧调用方。
from timeouts import _parse_duration  # noqa: E402,F401


def _check_disk_space(path: Path, required_bytes: int = 10 * 1024 * 1024) -> bool:
    total, used, free = shutil.disk_usage(path)
    if free < required_bytes:
        print(f"{RED_BOLD}🌊 Error: Insufficient disk space in {path}.{RESET}")
        sys.exit(1)
    return True


# -------------------- 参数解析 --------------------

ALLOWED_FLAGS = {
    "-v", "-C",
    "--verbose", "--skip-ssl", "--continue",
    "--limit-rate", "-x", "--proxy", "--ver", "--max-time",
    "--connect-timeout", "--content-time",
    "--http-version", "--proto", "--proto-redir", "--proto-default",
    "--tls-version", "--tls-max",
    # 下载行为：重试策略与网络路径。走 curl 之后这些才有效，但白名单与
    # 「要不要走 curl」是两件事 —— 前者决定收不收，后者由 uses_curl() 决定。
    "-4", "-6", "--retry", "--retry-delay", "--interface", "--resolve",
    "--ciphers", "--tls13-ciphers",
    "-F", "--force",
    # `-y / --yes` 由 cli/common.parse() 读成 assume_yes，但它不会把这个词从
    # 命令行里摘掉 —— 白名单漏了它，帮助里写着的 -y/--yes 就变成 illegal option，
    # 图形界面（每次都带 --yes）连第一次安装都走不过去。
    "-y", "--yes",
    # --no 只给长写法，理由见 cli/flags.py；它与 --yes 互斥，由 common.parse 报错。
    "--no",
} | set(flags_module.NO_LINK)

# 只对 upgrade 有意义的参数。单列出来是为了在 install 里用错时能说清原因，
# 而不是丢一句「illegal fields」让人自己猜。
UPGRADE_ONLY_FLAGS = {
    "-X", "--remove-old-version", "--remove-old-versions", "--rov",
}

# 其余命令独有的参数：用错时指到正确的那条命令（值要能直接照着敲）
# 值是一组可以照着敲的命令：同一个旗标可能属于好几条命令（-a 同时属于
# upgrade 与 link 系），只说其中一个会把人引到错误的那条上。
OTHER_COMMAND_FLAGS = {
    "-a": ("wave upgrade --all", "wave link --all"),
    "--all": ("wave upgrade --all", "wave link --all"),
    "--dry-run": ("wave selfupdate --dry-run",),
}

def _parse_dotted_version(text):
    """把 "12.1" / "10.15.7" 解析成可比较的整数元组，不合法则返回 None。

    位数不同也能比：(10, 15) < (10, 15, 7) 成立，正是「10.15 早于 10.15.7」的意思。
    """
    parts = text.strip().split(".")
    if not 1 <= len(parts) <= 3:
        return None
    if not all(part.isdigit() for part in parts):
        return None
    return tuple(int(part) for part in parts)


def current_macos_version():
    """本机 macOS 版本元组；非 macOS 或读不到时返回 None。"""
    if not platforminfo.system_version():
        return None
    return _parse_dotted_version(platforminfo.system_version())


def confirm_min_os(record_text, pkg_name, pkg_version, force=False):
    """版本记录声明了 min_os 且本机低于它时，警告并问一句。返回是否继续安装。

    **实验性，MacWave 4.3 转正。** 这是兼容性提示，不是安全边界：声明偏保守与声明准确
    两种情况都有 —— jq@1.8.2 声明 14.0 却在 12.7.6 上实测照常输出 jq-1.8.2，
    pandoc@3.13 声明 15.0 则可能真用到新 API。客户端分辨不了，所以把选择交给
    用户：只有明确答复 y/Y 才继续，其它一律中止。

    字段还没在索引里普及，缺失时静默跳过。读不到本机版本（非 darwin）也跳过。
    """
    match = re.search(r'min_os:\s*"([^"]*)"', record_text)
    if not match:
        return True

    required = _parse_dotted_version(match.group(1))
    if required is None:
        steplog.detail(f"min_os {match.group(1)!r} is not a dotted version, ignored")
        return True

    running = current_macos_version()
    if running is None or running >= required:
        return True

    declared = ".".join(str(part) for part in required)
    actual = ".".join(str(part) for part in running)
    steplog.detail(f"min_os {declared} > running {actual}")

    warning = (f"{YELLOW}🌊 Warning: {pkg_name}@{pkg_version} declares macOS "
               f"{declared} or later, this machine is {actual}.{RESET}")

    # -F/--force 与 -y/--yes 都越过询问，但警告照打 —— -s 时连警告一起静默
    # （fd 上其实已经指向 /dev/null 了，这里显式判断是让意图写在代码里，
    # 不依赖那层副作用）。两者区别只在语义：-F 说的是「这个包我认了」，
    # -y 说的是「这一路上所有问题都答 yes」。
    if force or consent.assumed():
        if not silent.is_silent():
            print(warning)
        return True

    # `--no`：事先拒绝。与 min_os 的询问语义一致 —— 只有明确答复 y 才继续装。
    if consent.refused():
        return False

    # 问不到人就没有答复，按中止处理（三个询问点同一条规则，见 cli/consent.py）。
    # 原因由调用点的 steplog.fail 输出：纯 -s 时 fd 已指向 /dev/null
    # （一个字节都不出去），-sS 时才留着错误；--json-progress 时同样没有终端可问。
    if not consent.can_ask():
        return False

    print(warning)
    print("🌊          It may still work — that declaration is the build-time")
    print("🌊          minimum, not a guarantee.")
    print("🌊 Continue installing anyway? [y/N]")
    try:
        answer = input().strip()
    except (EOFError, KeyboardInterrupt):
        # 非交互（CI / 脚本里 stdin 是 /dev/null）读不到答复：同样按中止处理。
        answer = ""
    return answer in ("Y", "y")


def confirm_reinstall(pkg_name, bin_name, pkg_version, version_explicit):
    """本地已经装过时，问一句要不要重装。返回是否继续安装。

    两种情形都算「已有」：
      · 指明了版本（`pkg@ver` 或 `--ver ver`）且那个版本已经装着 → 问；
      · 没指明版本，这个包的任何版本已经装着 → 问。
    指明了版本但那个版本没装（例如再装一个版本与旧的共存）→ 不问，直接装。

    `-y / --yes` 直接同意，`--no` 直接拒绝。拿不到答复时（`-s`、`--json-progress`、
    或 stdin 读不到 —— 管道 / CI / `< /dev/null`）**保持旧行为，照常重装**：重装不是
    破坏性操作，而且从前的 `wave install` 一直就是这么做的，不能因为多了一句询问就
    让原本幂等的脚本失效。
    """
    from uninstaller import find_installed_versions

    installed = find_installed_versions(bin_name)
    if version_explicit:
        if pkg_version not in installed:
            return True
        what = f"{pkg_name}@{pkg_version}"
        already = f"{what} is already installed"
    else:
        if not installed:
            return True
        what = pkg_name
        already = f"{pkg_name} is already installed ({', '.join(installed)})"

    if consent.assumed():
        if not silent.is_silent():
            print(f"{YELLOW}🌊 {already}; reinstalling {what}.{RESET}")
        progressjson.event("status", package=pkg_name, version=pkg_version,
                           state="reinstalling")
        return True

    if consent.refused():
        return False

    if not consent.can_ask():
        return True

    print(f"{YELLOW}🌊 {already}.{RESET}")
    print(f"🌊          Reinstall {what}? [y/N]")
    try:
        answer = input().strip()
    except EOFError:
        return True
    except KeyboardInterrupt:
        return False
    if answer not in ("Y", "y"):
        return False
    progressjson.event("status", package=pkg_name, version=pkg_version,
                       state="reinstalling")
    return True


def confirm_skip_ssl(flags):
    """`--skip-ssl` 的安全询问，并同步 lib/tls.py 的状态。返回是否允许跳过校验。

    单独提出来是因为 `upgrade --all` 也要问：它在确认之前就要先取索引里的名字清单，
    若只在 handle_install 里问，那一次请求就享受不到这个旗标。已经授权过就不再问，
    批量升级因此只问一次。

    **拒绝 = 中止整个命令，不是「照装一份带校验的」。** 这一条 MacWave 4.4 才改对：以前
    答 n 会继续安装（只是不跳过校验），结果是用户明明写了 --skip-ssl 却拿到一个
    SSL 错误 —— 看起来像旗标没生效，实际是他自己刚拒绝过。语义与 `min_os` 那道
    询问一致：只有明确答复 y/Y 才继续。
    """
    if tls.enabled():
        return True
    if "--skip-ssl" not in flags:
        tls.revoke()
        return False

    if consent.assumed():
        # `-y / --yes`：用户事先同意了所有询问。这是唯一能「不提问也跳过校验」
        # 的写法 —— 静默地替用户同意降低安全性，不该由 `-s` 顺手完成。
        tls.grant()
        return True

    if consent.refused():
        # `--no`：用户明确不同意降低安全性，直接中止（与答 n 同一条路径）。
        tls.revoke()
        steplog.fail(
            "--skip-ssl needs a confirmation, and --no refuses every prompt",
            hint=["nothing was downloaded or installed",
                  "drop --no to answer the prompt yourself, or drop --skip-ssl"],
            code=errorcode.DECLINED)

    if not consent.can_ask():
        # 静默 / --json-progress：问不到人就是没有同意（三个询问点同一条规则）。
        # **必须**明确失败，不能默默按「带校验」装下去 —— 那样用户写了
        # --skip-ssl 却拿到一个 SSL 错误，看起来像旗标没生效。也不该默默跳过
        # 校验：那是在没有人同意的情况下降低安全性。
        tls.revoke()
        steplog.fail(
            "--skip-ssl needs a confirmation, and there is no terminal to ask on",
            hint=["nothing was downloaded or installed",
                  "add -y / --yes to say yes up front",
                  "or drop --skip-ssl if certificate verification works here"],
                code=errorcode.DECLINED)

    # 红色：这是本工具唯一一处「用户主动要求降低安全性」的地方，提示必须
    # 与普通询问区分开。与下面的 retry 询问同一种颜色（RED_BOLD）。
    print(f"{RED_BOLD}🌊 You selected --skip-ssl, this will skip SSL certificate "
          f"verification, which may cause security risks. Are you sure? [y/N]{RESET}")
    try:
        confirm = input().strip()
    except (EOFError, KeyboardInterrupt):
        # 非交互（CI / 脚本里 stdin 是 /dev/null）读不到答复：按拒绝处理，
        # 也就是**中止** —— 缺省往安全的方向倒。
        confirm = ""

    if confirm not in ("Y", "y"):
        tls.revoke()
        steplog.fail(
            "not installing with --skip-ssl: the confirmation was declined",
            hint=["nothing was downloaded or installed",
                  "run it again and answer y at the prompt to skip verification",
                  "or drop --skip-ssl if certificate verification works on this network"],
                code=errorcode.DECLINED)

    tls.grant()
    return True


def _flag_pointer(text, flag):
    """把「you ran:」做成两行：命令行原样，下面用 ^ 指向出错的旗标。

    与 cli/help.py 里「未知命令」的呈现方式一致 —— 命令行长的时候（好几个旗标
    加限速加超时），只靠整行变红看不出是哪一段出的问题。

    位置必须按词边界找，不能用 str.find：`--ver` 会命中 `--verbose`，`--connect-time`
    若写成子串匹配也会先撞上前缀更长的写法。caret 只覆盖旗标本身，不含 `=<值>`。
    """
    label = "you ran: "
    if not flag or not text:
        return label + text

    offset = None
    for match in re.finditer(re.escape(flag) + r"(?==|\s|$)", text):
        start = match.start()
        if start == 0 or text[start - 1].isspace():
            offset = start
            break
    if offset is None:
        return label + text

    # steplog._emit 会把整行包进 RED_BOLD。命令行若跟着一起红，「只让出错的那段
    # 显眼」就无从谈起 —— 所以先 RESET 回默认色，再单独把旗标标红，其余照旧。
    tail = text[offset + len(flag):]
    shown = f"{text[:offset]}{RED}{flag}{RESET}{tail}"
    carets = " " * (len(label) + offset) + "^" * len(flag)
    return f"{RESET}{label}{shown}\n{RED}{carets}"


def _flag_has_value(text, flag):
    """`--flag value` 或 `--flag=value` 里是否已经带了值。"""
    words = text.split()
    for index, word in enumerate(words):
        if word == flag:
            return index + 1 < len(words) and not words[index + 1].startswith("-")
        if word.startswith(flag + "="):
            return True
    return False


def _corrected_command(text, flag, replacement):
    """把写错的旗标换掉，缺值时补一个示例值 —— 让用户能直接复制整条命令。"""
    fixed = text.strip().replace(flag, replacement, 1)
    if replacement in FLAGS_TAKING_VALUE and not _flag_has_value(text, flag):
        fixed += " " + common.VALUE_EXAMPLES.get(replacement, "<value>")
    return fixed


def parse_flags(input_string, command="install", shown=None):
    """校验旗标白名单。

    command: 报错时说的命令名。upgrade 复用这个函数，报错必须说 `wave upgrade`，
             不能让用户以为自己在用 install。
    shown:   报错里「you ran:」要回显的命令行。upgrade 传的是用户真实输入 ——
             它内部会构造一条 `wave install placeholder …` 的探针去复用白名单，
             那条探针只该用于解析，不该出现在给用户看的文案里。
    """
    # 词法交给 flags.tokens：单独的 "-" 表示参数结束、`--name=value` 归一化成
    # `--name`（值交给 flag_value 取）、`-abc` 拆成 -a -b -c。这三条规则的唯一
    # 实现在 cli/flags.py，别在这里再写一遍。
    found = flags_module.tokens(input_string.split(" "),
                                value_flags=FLAGS_TAKING_VALUE)

    # 白名单校验。报错必须点名是哪个参数、以及它是不是属于另一条命令 ——
    # 只印「Input contains illegal fields」时，用户无从判断是自己拼错还是用错命令。
    for flag in found:
        if flag in ALLOWED_FLAGS:
            continue
        # 静默模式：整段解释对脚本没用，给一行可匹配的即可。
        # 但要分清两种「不接受」：拼错了，还是这条命令不认它。
        if silent.is_silent():
            description = flags_module.describe(flag)
            if description:
                silent.misplaced(flag, description)
            else:
                silent.unknown("flag", flag)
            sys.exit(1)
        # 保留 "illegal" 这个词：随机回归用它在断言里识别「参数被拒」这一类结果。
        if flag in UPGRADE_ONLY_FLAGS:
            package = first_package_token(input_string) or "<package>"
            steplog.fail(
                f"illegal option {flag} for `wave {command}`: "
                f"it only applies to `wave upgrade`",
                extra=_flag_pointer((shown or input_string).strip(), flag),
                hint=[f"`{flag}` removes the older versions *after* upgrading to the latest one,",
                      "so it needs a command that installs and prunes in one go.",
                      "Did you mean:",
                      f"  {GREEN}wave upgrade {package} {flag}{RESET}"],
                usage=True)
        if flag in OTHER_COMMAND_FLAGS:
            commands = OTHER_COMMAND_FLAGS[flag]
            steplog.fail(
                f"illegal option {flag} for `wave {command}`: "
                f"it belongs to {', '.join(f'`{item}`' for item in commands)}",
                extra=_flag_pointer((shown or input_string).strip(), flag),
                hint=["Did you mean:"] + [f"  {GREEN}{item}{RESET}" for item in commands]
                     + [f"{GREEN}`wave {commands[0].split()[1]} --help`{RESET} lists the rest"],
                usage=True)
        # 少写了几个字母（`--pro` 之于 `--proxy`）与拼错不是一回事：前者是有人以为
        # 长旗标能像 git 那样缩写，真给个「Did you mean」只会让他以为下次写对了就行。
        # 所以这一条单列：明说「不缩写，请写完整」，再把完整写法摆出来。
        prefixes = flags_module.prefix_matches(flag, ALLOWED_FLAGS)
        if prefixes:
            listed = " / ".join(f"{GREEN}{item}{RESET}" for item in prefixes)
            steplog.fail(
                f"unsafe short prefix {flag} for `wave {command}`",
                extra=_flag_pointer((shown or input_string).strip(), flag),
                hint=["Short prefix matching may cause ambiguity, please output the complete option.",
                      f"You probably meant: {listed}",
                      f"{GREEN}`wave {command} --help`{RESET} lists the flags this command accepts"],
                usage=True)

        # 拼错时给一个候选再报错。--connect-time 与 --connect-timeout 只差三个
        # 字母，只说 "illegal option" 等于让用户自己回去翻 --help；
        # 候选只从**当前命令的白名单**里取，所以不会推荐一条这里不接受的长参数。
        suggestion = difflib.get_close_matches(flag, sorted(ALLOWED_FLAGS), n=1, cutoff=0.6)
        hint = []
        if suggestion:
            hint.append(f"Did you mean {GREEN}{suggestion[0]}{RESET}?")
            corrected = _corrected_command(shown or input_string, flag, suggestion[0])
            hint.append(f"Try: {GREEN}{corrected}{RESET}")
        hint.append(f"{GREEN}`wave {command} --help`{RESET} lists the flags this command accepts")
        steplog.fail(
            f"illegal option {flag} for `wave {command}`",
            extra=_flag_pointer((shown or input_string).strip(), flag),
            hint=hint,
            usage=True)

    return found



# 这些旗标后面跟的是一个「值」，那个值不是包名。
# 少了 --max-time 时，`wave install --max-time 1min jq` 会把 `1min` 当成包名。
# `-x` 是 `--proxy` 的短写法（只认空格写法 `-x URL`）。
FLAGS_TAKING_VALUE = ("-x", "--limit-rate", "--proxy", "--ver", "--max-time",
                      "--connect-timeout", "--content-time",
                      "--http-version", "--proto", "--proto-redir",
                      "--proto-default", "--tls-version", "--tls-max")


def package_index(words):
    # 第一个真正的包名在 words 里的下标（跳过旗标与取值位置），没有则 None。
    skip_next = False
    for index, word in enumerate(words):
        if skip_next:
            skip_next = False
            continue
        if flags_module.takes_next_word(word, FLAGS_TAKING_VALUE):
            skip_next = True
            continue
        if word.startswith("-"):
            continue
        return index
    return None


def first_package_token(input_string):
    # 取第一个真正的包名（跳过 flag 和带值的旗标后面的值），
    # 这样 `wave install --no-link wget@1.25.0` 与 `wave install wget@1.25.0 --no-link` 等价
    words = input_string.split()[2:]
    index = package_index(words)
    return None if index is None else words[index]


def package_specs(input_string):
    """把 `wave install` 后面的包名解析成列表。

    两种写法等价，逗号后面有没有空格都行：

        wave install jq, yq, fx@40.0.2
        wave install jq,yq,fx@40.0.2

    规则只有一条：**逗号分隔**。空格也当分隔（把非旗标的词都收下），因为
    `wave install jq yq` 本来就只有一个合理解释 —— 装两个。以前多余的那个
    被静默丢掉，用户以为装上了，`wave list` 里却没有。

    旗标与旗标的值（`--ver 1.8.2`、`--proxy http://…`）不算包名，判断依据与
    `package_index` 共用 FLAGS_TAKING_VALUE，避免两处走散。
    """
    words = input_string.split()[2:]
    tokens = []
    skip_next = False
    for word in words:
        if skip_next:
            skip_next = False
            continue
        if flags_module.takes_next_word(word, FLAGS_TAKING_VALUE):
            skip_next = True
            continue
        if word.startswith("-"):
            continue
        tokens.append(word)

    common.reject_fullwidth_comma(input_string)
    return common.split_operands(tokens)


def _flag_words(input_string):
    """原样保留除包名以外的词（旗标及旗标值），供逐个安装时复用。"""
    words = input_string.split()[2:]
    kept = []
    skip_next = False
    for word in words:
        if skip_next:
            skip_next = False
            kept.append(word)
            continue
        if flags_module.takes_next_word(word, FLAGS_TAKING_VALUE):
            skip_next = True
            kept.append(word)
            continue
        if word.startswith("-"):
            kept.append(word)
    return " ".join(kept)


def handle_download_args(input_string):
    """
    处理下载相关的参数逻辑。
    返回配置字典。

    公共旗标的值全部来自 cli/common.py 的 parse() —— 它已经校验过代理协议、限速与
    三档超时，并在不合法时报错退出。这里只做它不管的两件事：白名单校验（哪些旗标
    这条命令认）与 --skip-ssl 的安全询问。
    """
    flags = parse_flags(input_string)
    options = common.parse(input_string)

    config = {
        # 命令行写了 --skip-ssl 不等于用户可以跳过校验，要问过才算数
        "skip_ssl_verify": confirm_skip_ssl(flags),
        "verbose": options.verbose,
        "resume": options.resume,
        "limit_rate": options.limit_rate,
        # None 而不是空串：下游一律用 `if config["proxy"]` 判断
        "proxy": options.proxy or None,
        "timeout": options.timeouts,
        "http_version": options.http_version,
        "proto": options.proto,
        "proto_redir": options.proto_redir,
        "proto_default": options.proto_default,
        "tls_version": options.tls_version,
        "tls_max": options.tls_max,
        # 下载行为：重试策略与网络路径选择。None 表示「用内置默认」，
        # 0 表示「明确不重试」—— 两者不能混。
        "retry": options.retry,
        "retry_delay": options.retry_delay,
        "ip_version": options.ip_version,
        "interface": options.interface,
        "resolves": list(options.resolves),
        "ciphers": options.ciphers,
        "tls13_ciphers": options.tls13_ciphers,
        "transport": "curl" if options.uses_curl() else "requests",
        # MacWave 4.0 只从 Bottle 存储取二进制，url 字段平时不读。
        #
        # `--install-from-source` 暂时下线（旗标不再接受，见 ALLOWED_FLAGS）：
        # 它绕开自有存储直接回上游取，而这条路径的失败模式把用户指向了错的
        # 地方（镜像缺件 vs 上游缺件分不清）。下层的实现仍在
        # （net/domains.py 的 from_source 分支、depsinstaller 的透传），
        # 重新上线的代价是「把旗标加回白名单 + 这行改回读 flags」。
        "install_from_source": False,
        # 索引声明的最低系统版本高于本机时，跳过询问直接装。
        "force": "-F" in flags or "--force" in flags,
    }

    return config


# -------------------- 下载核心（含真正断点续传） -------------------


def _iter_chunks(response, limit_bps):
    """按块迭代响应体，并施加限速。

    三种呈现方式（rich 进度条 / 井号进度条 / 点号）共用这一个循环：限速那十几行
    以前在两条分支里各抄了一份，加第三条分支时再抄一遍就是三份约定要同时改。
    """
    token_bucket = 0.0
    last_time = time.monotonic()
    for chunk in response.iter_content(chunk_size=8192):
        if not chunk:
            continue
        if limit_bps:
            now = time.monotonic()
            token_bucket = min(token_bucket + (now - last_time) * limit_bps, 8192)
            last_time = now
            if token_bucket < len(chunk):
                time.sleep((len(chunk) - token_bucket) / limit_bps)
                now = time.monotonic()
                token_bucket += (now - last_time) * limit_bps
                last_time = now
            token_bucket -= len(chunk)
        yield chunk


class _RawProgress:
    """`--raw` 的下载进度：纯 ASCII，每 10% 一行，没有颜色也没有光标移动。

    为什么不用 rich：rich 靠 ANSI 光标控制原地重绘，输出重定向到文件时是一串
    控制字符 —— 而这正是 `--raw` 要服务的场合（日志、diff、grep）。这里每行
    自带完整状态，日志里逐行可读。
    """

    STEP = 10
    WIDTH = 20

    def __init__(self, label, total, done=0):
        self._label = label
        self._total = total
        self._written = done
        self._shown = 0
        if not total:
            # 服务器没给 content-length：只能报字节数，不能报百分比
            print(f"{label}: downloading")
            return
        # 续传：已经落在盘上的那部分也算进度，否则从 0% 重新开始读着像重下了
        percent = min(100, self._written * 100 // self._total)
        self._shown = percent // self.STEP * self.STEP
        if self._shown:
            self._emit(self._shown)

    def advance(self, size):
        self._written += size
        if not self._total:
            return
        percent = min(100, self._written * 100 // self._total)
        while self._shown + self.STEP <= percent:
            self._shown += self.STEP
            self._emit(self._shown)

    def finish(self):
        if self._total and self._shown < 100:
            self._shown = 100
            self._emit(100)

    def _emit(self, percent):
        filled = percent * self.WIDTH // 100
        bar = "#" * filled + "." * (self.WIDTH - filled)
        print(f"{self._label}: {bar} {percent:3d}%")


class _JsonProgress:
    """`--json-progress` 的下载进度：直接改用事件流，没有文本进度条。

    节流是有意的：一个 30 MB 的包会有几百次 chunk 回调，逐个发事件等于用一个
    高频日志把 GUI 的队列打满。按 1% 或 250 ms 取其一发出，肉眼与进度条同样
    平滑，而事件量从几百降到个位数。

    总长度未知时不发进度（只发下载开始那一条 step 事件）—— 报字节数没有百分比
    可算，而 GUI 拿一个没有分母的数字也没法画。
    """

    STEP_PERCENT = 1
    MIN_INTERVAL = 0.25

    def __init__(self, label, total, done=0):
        self._label = label
        self._total = total
        self._done = done
        self._shown = self._percent(done) if total else None
        self._last_emit = 0.0
        # 已经报过的百分比。advance() 走到 100 与 finish() 都会想报 100，
        # 不记着就会发出两条一模一样的进度事件。
        self._emitted = None

    def _percent(self, done):
        return min(100, done * 100 // self._total) if self._total else None

    def _emit(self, force=False):
        now = time.monotonic()
        percent = self._percent(self._done)
        if percent is None:
            return
        if not force:
            if self._shown is not None and percent - self._shown < self.STEP_PERCENT:
                if now - self._last_emit < self.MIN_INTERVAL:
                    return
            elif now - self._last_emit < self.MIN_INTERVAL:
                return
        if percent == self._emitted:
            return
        self._shown = percent
        self._emitted = percent
        self._last_emit = now
        progressjson.progress("download", self._done, self._total)

    def advance(self, size):
        self._done += size
        self._emit()

    def finish(self):
        self._emit(force=True)


def _curl_total_size(executable, config, url):
    """HEAD 一次拿 content-length；失败就返回 0（进度条按未知总长处理）。"""
    try:
        result = subprocess.run(
            curl_tool.base_args(config, executable) + ["-I", url],
            capture_output=True, text=True,
            timeout=max(5, int(config["timeout"].total) + 5))
    except Exception:
        return 0
    if result.returncode != 0:
        return 0
    for line in result.stdout.splitlines():
        key, _, value = line.partition(":")
        if key.strip().lower() == "content-length":
            try:
                return int(value.strip())
            except ValueError:
                return 0
    return 0


def _curl_error_code(returncode):
    # 6 DNS / 7 连接 / 28 超时 / 18 传输中断 → 网络；35、60 → 证书。
    if returncode in (35, 60):
        return errorcode.TLS
    if returncode in (22,):
        return errorcode.HTTP
    if returncode in (1, 2, 3):
        return errorcode.USAGE
    return errorcode.NETWORK


def _download_with_curl(url, temp_path, config, display_name, expected_sha=None):
    """用 <安装根>/sbin/curl 下载。只有显式指定 HTTP 版本/协议/TLS 时才走这里。"""
    try:
        executable = curl_tool.require()
    except curl_tool.Missing as error:
        steplog.fail(
            "the bundled curl is missing",
            request=domains.redact_url(url),
            response=str(error),
            hint=["re-run the installer or 'wave selfupdate' to restore <prefix>/sbin/curl",
                  "nothing was downloaded"],
            code=errorcode.NETWORK)

    existing_size = temp_path.stat().st_size if temp_path.exists() else 0
    # 与 requests 路径一致：没有 --continue 就从头开始，别把上一轮的残片续上。
    if existing_size and not config.get("resume"):
        try:
            temp_path.unlink()
        except OSError:
            pass
        existing_size = 0
    if existing_size:
        # 与 requests 路径同一个道理：先剪掉上一轮可能只写了半个块的尾巴，
        # 让 curl -C - 续上来的是完整块，而不是把可疑字节留在文件里。
        existing_size = trim_partial_tail(temp_path)
    total = _curl_total_size(executable, config, url)

    bar = None
    if progressjson.enabled():
        bar = _JsonProgress(display_name, total, done=existing_size)
    elif silent.is_raw():
        bar = _RawProgress(display_name, total, done=existing_size)

    args = curl_tool.base_args(config, executable)
    if existing_size:
        args += ["-C", "-"]
    args += ["-o", str(temp_path), url]

    attempt = 0
    while True:
        attempt += 1
        stderr = ""
        try:
            process = subprocess.Popen(
                args, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                text=True)
        except OSError as error:
            steplog.fail(f"could not start curl: {error}",
                         code=errorcode.NETWORK)

        last = existing_size
        while process.poll() is None:
            try:
                size = temp_path.stat().st_size
            except OSError:
                size = last
            if size > last and bar is not None:
                bar.advance(size - last)
            last = size
            time.sleep(0.2)
        _, stderr = process.communicate()
        returncode = process.returncode

        if returncode == 0:
            if bar is not None:
                try:
                    final = temp_path.stat().st_size
                except OSError:
                    final = last
                if final > last:
                    bar.advance(final - last)
                bar.finish()
            if expected_sha:
                actual = sha256_of_file(temp_path)
                if actual != expected_sha:
                    steplog.fail(
                        f"downloaded {display_name} does not match the sha256 in the index",
                        request=domains.redact_url(url),
                        response=f"sha256 {actual}",
                        extra=f"expected {expected_sha}",
                        hint=["the mirror content disagrees with the index record; "
                              "this is not a network error",
                              "contact the administrator to re-sync the mirror"],
                        code=errorcode.DATA)
            return temp_path

        # 服务器不支持 Range：去掉已下部分重来一次。
        if returncode == 33 and existing_size and attempt == 1:
            try:
                temp_path.unlink()
            except OSError:
                pass
            existing_size = 0
            last = 0
            # 去掉 -C 与它后面的 "-"
            cleaned = []
            skip = False
            for item in args:
                if skip:
                    skip = False
                    continue
                if item == "-C":
                    skip = True
                    continue
                cleaned.append(item)
            args = cleaned
            continue

        detail = (stderr or "").strip()
        detail = detail.replace(url, domains.redact_url(url))
        steplog.fail(
            f"download failed: {display_name}",
            request=domains.redact_url(url),
            response=detail[-800:] or f"curl exit {returncode}",
            hint=["check the network, --proxy and the mirror, then retry",
                  "for protocol/TLS problems, check --http-version / --proto / --tls-version"],
            code=_curl_error_code(returncode))


def mirror_has_payload(url, config):
    """镜像上有没有这个产物：一个 `Range: bytes=0-0` 的小请求。

    只问「这个文件在不在」，不取内容。返回 False 只在**明确 404** 时 ——
    其它任何情况（网络抖动、代理挡掉、405、403）都按「有」处理：宁可照常下载、
    让真正的下载去报它自己的错，也不要把用户引上一条没有校验和的路。
    """
    request_kwargs = {"stream": True, "headers": {"Range": "bytes=0-0"}}
    request_kwargs.update(tls.request_kwargs())
    if config.get("proxy"):
        request_kwargs["proxies"] = {"http": config["proxy"], "https": config["proxy"]}
    timeout = getattr(config.get("timeout"), "request_timeout", None) or 20
    try:
        response = requests.get(url, timeout=timeout, **request_kwargs)
        try:
            response.close()
        except Exception:
            pass
        steplog.detail(f"mirror probe: HTTP {response.status_code}")
        return response.status_code != 404
    except Exception as error:
        steplog.detail(f"mirror probe failed ({type(error).__name__}); assuming the payload exists")
        return True


def confirm_upstream_fallback(pkg_name, pkg_version, upstream_url):
    """镜像上没有这个产物时，问一句「要不要回退到上游」。

    为什么必须问：回退拿到的字节与索引里的 sha256 **不是同一份**（服务端重打包过），
    所以这条路上没有完整性校验。这是本工具唯一一处「用没有校验的内容安装」，
    规则与 min_os / --skip-ssl 一致：

      · `-y / --yes` → 同意（并向 stderr 说明走的是哪条路）；
      · 问不到人（`-s`、`--json-progress`、没有 tty）→ 拒绝，不替用户降低安全性。
    """
    shown = domains.redact_url(upstream_url)
    warning = (f"{YELLOW}🌊 Warning: {pkg_name}@{pkg_version} is not on the mirror "
               f"(this mirror may keep only the newest versions).{RESET}")

    if consent.assumed():
        print(warning)
        print(f"{YELLOW}🌊          Fetching it from the upstream release instead: {shown}{RESET}")
        print(f"{YELLOW}🌊          That copy is not the one the index describes, so its "
              f"checksum cannot be verified.{RESET}")
        progressjson.event("warning", message="payload missing on the mirror; using upstream",
                           package=pkg_name, upstream=shown, verified=False)
        return True

    if consent.refused():
        # `--no`：明确说了不，不再问，也不再劝。
        progressjson.event("warning", message="payload missing on the mirror; "
                                             "--no refuses the upstream fallback",
                           package=pkg_name, upstream=shown, verified=False)
        return False

    if not consent.can_ask():
        # 静默 / --json-progress / 没有 tty：问不到人就是没有同意。
        progressjson.event("warning", message="payload missing on the mirror; "
                                             "no terminal to ask about the upstream fallback",
                           package=pkg_name, upstream=shown, verified=False)
        return False

    print(warning)
    print(f"🌊          Fall back to the upstream release?")
    print(f"🌊            {shown}")
    print("🌊          That file is the upstream build, not ours, so there is no")
    print("🌊          checksum to verify against. Continue with it? [y/N]")
    try:
        answer = input().strip()
    except (EOFError, KeyboardInterrupt):
        answer = ""
    if answer not in ("Y", "y"):
        return False
    progressjson.event("warning", message="payload missing on the mirror; using upstream",
                       package=pkg_name, upstream=shown, verified=False)
    return True


def confirm_official_source(pkg_name):
    """镜像上没有这个软件包时，问一句「要不要改从官方源试一次」。返回是否已切换。

    与其它询问同一条规则：`-y / --yes` 直接同意、`--no` 直接拒绝、问不到人
    （`-s`、`--json-progress`、读不到答复）按拒绝处理。默认是 `[Y/n]`：交互终端上
    直接回车即同意；脚本 / 重定向 stdin 读到 EOF 时不算「回车」，仍按拒绝处理。

    官方源用内置默认地址。切换是进程级的（后续 api / bottle / deps 请求都走
    官方），调用方用 domains.official_snapshot() / restore_official() 负责恢复。
    """
    if domains.is_official("api"):
        # 本来就在用官方源，或者已经切换过一次了 —— 再问只会原地打转。
        return False

    if consent.assumed():
        print(f"{YELLOW}🌊 {pkg_name} is not on the mirror; using the official source instead.{RESET}")
        progressjson.event("warning",
                           message="package missing on the mirror; using the official source",
                           package=pkg_name, verified=True)
        domains.force_official()
        return True

    if consent.refused():
        return False

    if not consent.can_ask():
        return False

    print(f"{YELLOW}🌊 Warning: {pkg_name} is not on the mirror.{RESET}")
    print("🌊          Try the official source instead? [Y/n]")
    try:
        answer = input().strip()
    except (EOFError, KeyboardInterrupt):
        return False
    if answer.lower() in ("n", "no"):
        return False

    progressjson.event("warning",
                       message="package missing on the mirror; using the official source",
                       package=pkg_name, verified=True)
    domains.force_official()
    return True


def trim_partial_tail(temp_path, floor=0, overlap=RESUME_OVERLAP):
    """把上次没下完的文件尾部剪掉，返回剪完之后的大小。

    `floor` 是「这一段之前都是好的」的下界：一轮中断只可能弄坏它自己新写进去的
    尾巴，所以只在 `[floor, size]` 这一段里剪。否则每次重试都白扔 `overlap`，
    慢链路上重试十次就白下 10 MiB。
    """
    try:
        size = temp_path.stat().st_size
    except OSError:
        return 0
    keep = max(size - overlap, floor, 0)
    if keep >= size:
        return size
    try:
        with open(temp_path, "r+b") as handle:
            handle.truncate(keep)
    except OSError:
        # 剪不动就按原样续：宁可带上尾巴，也不要因为一个磁盘权限问题下不完。
        return size
    return keep


def sha256_of_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _content_range_parts(header):
    """`Content-Range: bytes 64-99/200` → (64, 200)；`bytes */200` → (None, 200)。"""
    match = re.match(r"\s*bytes\s+(?:(\d+)-\d+|\*)/(\d+|\*)", header or "")
    if not match:
        return None, None
    start = int(match.group(1)) if match.group(1) is not None else None
    total = int(match.group(2)) if (match.group(2) or "").isdigit() else None
    return start, total


def download_file(url, temp_path, config, input_string, display_name, expected_sha=None):
    if config.get("transport") == "curl":
        return _download_with_curl(url, temp_path, config, display_name, expected_sha)

    request_kwargs = {"stream": True}

    # SSL 验证（内部变量 SkipSSLVerify 逻辑）
    # 统一走 net/tls.py：询问在 handle_download_args 里已经有结论，
    # 这里不再自己判断 config["skip_ssl_verify"]，避免两处各说各的。
    request_kwargs.update(tls.request_kwargs())

    # 简单代理检查，避免低级错误
    if config["proxy"]:
        request_kwargs["proxies"] = {
            "http": config["proxy"],
            "https": config["proxy"],
        }

    # 断点续传准备
    existing_size = 0
    mode = "wb"
    attempt_start_size = 0     # 本轮请求的起点；下面用它算「这一轮新写了多少」
    used_partial = False       # 这次下载用到过磁盘上已有的字节（续传过）
    refetched = False          # 已经因为 sha256 不符整份重下过一次
    range_mismatches = 0

    def continue_from_partial():
        """把请求改成「从已落盘的位置接着下」，并先剪掉可能残缺的尾巴。

        交互式重试与非交互自动重试都要用它。以前只有自动重试这条路会重算 Range，
        而终端里回答 y 之后是直接 `continue` —— 于是「已下 0.4 MB、重试又从 0.1 MB
        开始」，等于每次都白扔前面下到的部分；镜像慢的时候（校园网 / 镜像限速）
        这条路的代价就是永远下不完。

        剪尾巴是为了让续传本身可靠：不剪的话，「上一轮最后半个块」会一直留在文件里，
        而它只有在整包下完、算完 sha256 之后才会被发现 —— 那等于整个包白下。
        剪掉之后重下的是完整块，兜底校验也就几乎不会真被用到。
        """
        nonlocal existing_size, mode, used_partial
        if not temp_path.exists():
            existing_size = 0
            mode = "wb"
            request_kwargs.pop("headers", None)
            return
        size = trim_partial_tail(temp_path, floor=attempt_start_size)
        if not size:
            # 剪完什么都不剩（或者文件本来就是空的）：从头来，别带着 Range。
            existing_size = 0
            mode = "wb"
            request_kwargs.pop("headers", None)
            return
        used_partial = True
        existing_size = size
        mode = "ab"
        request_kwargs["headers"] = {"Range": f"bytes={size}-"}

    if config["resume"] and temp_path.exists():
        continue_from_partial()

    steplog.detail(f"GET {domains.redact_url(url)}")
    if existing_size:
        steplog.detail(f"resume: {existing_size} bytes already on disk")
    if config["limit_rate"]:
        steplog.detail(f"rate limit {config['limit_rate'] / 1024:.0f} KiB/s")
    if config["proxy"]:
        steplog.detail(f"proxy {config['proxy']}")
    steplog.detail(f"timeout {config['timeout']}s, saving to {temp_path.name}")

    download_success = False
    auto_attempt = 0
    while not download_success:
        try:
            attempt_start_size = existing_size
            # 超时同时约束「连接」与「两次读取之间」：只给一个数字时 requests 会让
            # 两者都取该值，因此 --max-time 对「连上了但不动」的下载同样有效。
            response = requests.get(url, timeout=config["timeout"].request_timeout, **request_kwargs)

            if response.status_code == 416:
                # 416 = 「你要的起点已经超过文件长度」。文件长度正好等于总长时确实
                # 下完了；但比总长还大就说明磁盘上那份不是这个产物（上一轮的旧文件，
                # 或者镜像在两轮之间换了内容），不能当成功，得清掉重下。
                on_disk = temp_path.stat().st_size if temp_path.exists() else 0
                _start, total = _content_range_parts(
                    response.headers.get("content-range"))
                if total is not None and on_disk != total:
                    print(f"{YELLOW}🌊 The partial file on disk ({on_disk} bytes) does not "
                          f"match the payload ({total} bytes); restarting from zero.{RESET}")
                    try:
                        temp_path.unlink()
                    except OSError:
                        pass
                    existing_size = 0
                    mode = "wb"
                    request_kwargs.pop("headers", None)
                    continue
                download_success = True
                break
            elif response.status_code == 404:
                steplog.fail(
                    f"payload not found: {display_name}",
                    request=url,
                    response="404 Not Found",
                    hint=["the index lists this payload but the mirror does not have it",
                          "ask the administrator to re-sync the mirror, or use "
                          "--install-from-source to fetch it from upstream"],
                code=errorcode.NOT_FOUND)
            elif response.status_code not in (200, 206):
                steplog.fail(
                    f"download failed: {display_name}",
                    request=url,
                    response=f"HTTP {response.status_code}",
                    hint="usually the mirror is temporarily unavailable; retry later. "
                         "If it keeps failing, contact the administrator.",
                code=errorcode.HTTP)

            # 如果服务器不支持续传
            if response.status_code == 200 and existing_size > 0:
                print(f"{RED_BOLD}🌊 Server does not support resume, restarting download.{RESET}")
                existing_size = 0
                mode = "wb"

            if response.status_code == 206 and existing_size > 0:
                # 206 只说明「我按 Range 回的」，不说明起点就是我们要的那个：
                # 缓存层、忽略 Range 的镜像都可能从别处开始给。起点不符时把磁盘上
                # 那份作废，整份重来 —— 拼起来的文件 sha256 必错，那时才发现更糟。
                start, _total = _content_range_parts(
                    response.headers.get("content-range"))
                if start is not None and start != existing_size:
                    asked = existing_size
                    range_mismatches += 1
                    print(f"{YELLOW}🌊 The mirror answered range {start}- but "
                          f"{asked}- was asked for; restarting from zero.{RESET}")
                    try:
                        temp_path.unlink()
                    except OSError:
                        pass
                    existing_size = 0
                    mode = "wb"
                    request_kwargs.pop("headers", None)
                    if range_mismatches > 2:
                        steplog.fail(
                            f"the mirror keeps ignoring resume ranges for {display_name}",
                            request=domains.redact_url(url),
                            response=f"expected bytes={asked}-, "
                                     f"got {response.headers.get('content-range')}",
                            hint=["this is a mirror defect, not a network problem; "
                                  "please report it to the administrator",
                                  "nothing was installed"],
                            code=errorcode.NETWORK)
                    continue

            length = int(response.headers.get('content-length', 0))
            total_size = length + existing_size if existing_size else length
            if response.status_code == 206 and not length:
                # 分块传输的 206 没有 Content-Length：总长只能从 Content-Range 拿，
                # 不能再把起点加上去 —— 加了会算出一个永远对不上的「应有长度」。
                _start, ranged_total = _content_range_parts(
                    response.headers.get("content-range"))
                total_size = ranged_total or 0

            limit_bps = config["limit_rate"]

            chunks = _iter_chunks(response, limit_bps)

            if progressjson.enabled():
                # --json-progress：只发事件，不画任何文本进度条。
                # 起点事件已由 steplog.begin("download") 发过，这里只补进度与终点。
                bar = _JsonProgress(display_name, total_size, done=existing_size)
                with open(temp_path, mode) as f:
                    for chunk in chunks:
                        f.write(chunk)
                        bar.advance(len(chunk))
                bar.finish()
                progressjson.step("download", status="ok")
            elif silent.is_raw():
                # --raw：井号刻度。放在最前面，因为 rich 与「点号」两路都带
                # 人类阅读的呈现（重绘 / 无进度），都不适合进日志。
                bar = _RawProgress(display_name, total_size, done=existing_size)
                with open(temp_path, mode) as f:
                    for chunk in chunks:
                        f.write(chunk)
                        bar.advance(len(chunk))
                bar.finish()
            elif RICH_AVAILABLE:
                console = Console()
                progress_columns = [
                    TextColumn("[progress.description]{task.description}"),
                    BarColumn(bar_width=None),
                    TextColumn("[progress.percentage]{task.percentage:>3.0f}%"),
                    DownloadColumn(),
                    TextColumn("•"),
                    TimeRemainingColumn(),
                ]
                # disable=True 让 rich 不启动实时渲染（进度条是噪音）；
                # 下载循环仍在这个 with 里，progress.update 变成无操作。
                with Progress(*progress_columns, console=console,
                              disable=silent.is_silent()) as progress:
                    task_id = progress.add_task(
                        description=f"🌊 {display_name}",
                        total=total_size or None
                    )
                    if existing_size > 0:
                        progress.update(task_id, advance=existing_size)

                    with open(temp_path, mode) as f:
                        for chunk in chunks:
                            f.write(chunk)
                            progress.update(task_id, advance=len(chunk))
            else:
                with open(temp_path, mode) as f:
                    for chunk in chunks:
                        f.write(chunk)
                        if config["verbose"] and not silent.is_silent():
                            print(".", end="", flush=True)
                if config["verbose"] and not silent.is_silent():
                    print(" ")

            # 对端在块中间关连接时 requests 不一定会抛异常，落盘长度才是事实。
            # 只在「知道总长」且「响应没有内容编码」时比：gzip 之类解压后长度本就不同。
            if total_size and not response.headers.get("content-encoding"):
                written = temp_path.stat().st_size if temp_path.exists() else 0
                if written != total_size:
                    # 抛 requests 的异常而不是内置 ConnectionError：只有前者在那条
                    # except 里（见上方的 import 说明），内置的会漏成 traceback。
                    raise ChunkedEncodingError(
                        f"short read: {written} of {total_size} bytes on disk")

            # 索引里的 sha256 在这里先校验一次。等到 pkginstaller.sh 解压阶段才发现
            # 「包不对」，整个包已经白下、还得让用户再跑一遍 —— 而续传拼出来的文件
            # 是唯一一种「本地看不出、只有校验能发现」的坏法。续传的尾巴已经在
            # continue_from_partial 里剪掉，这里兜的是剪不掉的：镜像在两轮之间把
            # 产物换掉了。真遇上就整份重下一次，只一次。
            if expected_sha:
                actual = sha256_of_file(temp_path)
                if actual != expected_sha:
                    if used_partial and not refetched:
                        refetched = True
                        print(f"{YELLOW}🌊 The resumed file does not match the index "
                              f"checksum; downloading it again from zero.{RESET}")
                        try:
                            temp_path.unlink()
                        except OSError:
                            pass
                        existing_size = 0
                        used_partial = False
                        mode = "wb"
                        request_kwargs.pop("headers", None)
                        continue
                    steplog.fail(
                        f"downloaded {display_name} does not match the sha256 in the index",
                        request=domains.redact_url(url),
                        response=f"sha256 {actual}",
                        extra=f"expected {expected_sha}",
                        hint=["the mirror content disagrees with the index record; "
                              "this is not a network error",
                              "contact the administrator to re-sync the mirror"],
                        code=errorcode.DATA)

            download_success = True
            break

        except (ConnectionError, Timeout, ChunkedEncodingError) as e:
            # 失败原因必须留下（这是错误，不是噪音）。
            print(f"{RED_BOLD}🌊 Download failed: {e}{RESET}")

            # 非交互场景（-s / CI / stdin 不是终端）没有人能回答询问，问出来只会
            # 让整次安装被一次抖动判死，所以这里自动重试；交互终端保持原来的询问。
            if silent.is_silent() or not sys.stdin.isatty():
                auto_attempt += 1
                if auto_attempt <= AUTO_RETRIES:
                    # 已经落盘的部分接着下：重新算 Range，别把已下载的几 MB 扔掉。
                    continue_from_partial()
                    delay = AUTO_RETRY_DELAY * auto_attempt
                    print(f"{YELLOW}🌊 Retrying in {delay}s "
                          f"({auto_attempt}/{AUTO_RETRIES}){RESET}")
                    time.sleep(delay)
                    continue

                print(f"{RED_BOLD}🌊 Error: Failed to download package after "
                      f"{AUTO_RETRIES} retries{RESET}")
                sys.exit(1)

            print(f"{RED_BOLD}🌊 Do you want to retry? [y/N]: {RESET}")
            try:
                retry = input().strip().lower()
            except (EOFError, KeyboardInterrupt):
                retry = ""

            if retry == 'y':
                # 同一条道理：终端里点重试也要接着下，否则慢镜像上永远下不完。
                continue_from_partial()
                continue

            print(f"{RED_BOLD}🌊 Error: Failed to download package{RESET}")
            sys.exit(1)

        except HTTPError as e:
            status_code = e.response.status_code if e.response is not None else 1
            steplog.fail(
                f"download failed: {display_name}",
                request=url,
                response=f"HTTP {status_code}",
                hint="check the network, the proxy (--proxy) and the mirror, then retry",
                code=errorcode.HTTP)

        except Exception as e:
            # 证书问题要分类说：过期 / 自签 / 链不完整 / 主机名不匹配 / 纯网络，
            # 五种的下一步完全不同（见 net/tls.py）。认不出才退回泛泛的建议。
            steplog.fail(
                f"download error: {display_name}",
                request=url,
                response=str(e),
                hint=tls.hints(e, url, fallback=[
                    "check the network and the proxy (--proxy)",
                    "for certificate problems, --skip-ssl bypasses verification (insecure)"],
                code=errorcode.for_exception(e, url)))

    return temp_path


# -------------------- 获取最高版本（GitHub API） --------------------

def detect_arch():
    # 索引按 arm64 / amd64 分目录，目录名与 platform.machine() 并不一一对应
    machine = platform.machine().lower()
    if machine in ["arm64", "aarch64"]:
        return "arm64"
    if machine in ["x86_64", "amd64"]:
        return "amd64"
    print(f"{RED_BOLD}🌊 Error: Unknown Arch!{RESET}")
    sys.exit(1)


def package_common_url(package_name):

    return f"{domains.api_domain()}/{package_name}/_{package_name}@common"


def _as_request_timeout(value):
    """既接受裸秒数，也接受 Budget —— 调用方有的地方已经在用后者。"""
    return value.request_timeout if isinstance(value, timeouts.Budget) else value


def fetch_common_fields(package_name, timeout=DEFAULT_TIMEOUT):
    # 包名与 bin_name 不一定相同（例如 choma -> ChOma），而安装树里用的是 bin_name。
    # 所以任何要「按名字找已安装版本」的命令都必须先读这个文件。
    url = package_common_url(package_name)
    steplog.detail(f"GET {domains.redact_url(url)}")
    try:
        response = requests.get(url, timeout=_as_request_timeout(timeout),
                                **tls.request_kwargs())
        if response.status_code != 200:
            if response.status_code == 404 and confirm_official_source(package_name):
                steplog.detail(f"retrying {package_name} from the official source")
                return fetch_common_fields(package_name, timeout)
            steplog.fail(
                f"cannot read the @common metadata for {package_name}",
                request=url,
                response=f"HTTP {response.status_code}",
                hint=[f"check the package exists: `wave search {package_name}`",
                      "check SUMMERWAVE_API_DOMAIN points at <mirror>/Summerwave/sealane/HEAD"],
                code=errorcode.NOT_FOUND if response.status_code == 404 else errorcode.HTTP)
    except SystemExit:
        raise
    except Exception as e:
        steplog.fail("error while reading the @common metadata",
                     request=url, response=str(e),
                     hint=tls.hints(e, url,
                                    fallback="check the network and any --proxy setting, then retry"),
                code=errorcode.for_exception(e, url))

    return parse_common_fields(response.text)


def fetch_package_names(timeout=DEFAULT_TIMEOUT):
    """索引里的全部包名。列不出来（网络 / 镜像没有清单）时返回 None。

    返回值区分的是**两类完全不同的问题**，报错要据此分开说：
      None   → 名字清单都拿不到，是网络或镜像配置的事，别再猜包名
      []     → 清单是空的，镜像还没生成 versions
      [...]  → 有清单，于是能判断「这个名字在不在里面」
    """
    names_url = domains.index_list_url()
    try:
        response = requests.get(names_url, timeout=_as_request_timeout(timeout),
                                headers=github_api_headers(names_url), **tls.request_kwargs())
    except Exception as error:
        steplog.detail(f"package list failed: {error}")
        return None
    if response.status_code != 200:
        steplog.detail(f"package list HTTP {response.status_code}")
        return None
    return [name for name in domains.listing_names(response.text, dirs_only=True) if name]


def _explain_missing_version_list(package_name, api_url, timeout):
    """`<包名>/versions` 404 时分清三件事，报错只报其中一件。

    三种原因的话术完全不同，混成一句「读不到版本清单」会让用户去查 GitHub 和镜像 ——
    而绝大多数情况只是包名打错了：

      名字清单拿不到      → 网络 / SUMMERWAVE_API_DOMAIN / 镜像没生成清单
      名字不在清单里      → 包名错（最常见）；给出近似名与几个同类示例
      名字在、清单却 404  → 镜像缺这一份，数据问题

    这一步只多发一个请求，且只在 404 时发生。
    """
    names = fetch_package_names(timeout)

    if names is None:
        steplog.fail(
            f"cannot reach the package list, so {package_name} cannot be checked",
            request=api_url,
            hint=["check SUMMERWAVE_API_DOMAIN points at <mirror>/Summerwave/sealane/HEAD",
                  "if every package fails this way, the mirror has no versions lists "
                  "yet (see docs/MIRROR-SETUP.md)",
                  "check the network and any --proxy setting, then retry"],
            code=errorcode.NETWORK)

    if not names:
        steplog.fail(
            f"the package list is empty, so {package_name} cannot be checked",
            request=api_url,
            hint=["the mirror has not generated its versions lists yet "
                  "(see docs/MIRROR-SETUP.md)",
                  "ask the administrator to re-run scripts/build_versions_index.py"],
            code=errorcode.DATA)

    folded = {name.casefold() for name in names}
    if package_name.casefold() not in folded:
        # 配了镜像时，名字不在镜像清单里可能只是「镜像没收录这个包」，不一定是打错了。
        # 问一句要不要改试官方源；同意后返回 True，调用方对官方源再取一次版本清单。
        if confirm_official_source(package_name):
            return True
        close = closest_name(package_name, names)
        examples, label = name_examples(package_name, names)
        hint = []
        if close:
            # 建议先 `wave info`：它只读、不装任何东西，用户想核对版本也方便。
            # 直接给 `wave upgrade` 是错的 —— 这里同时服务 install 与 upgrade 两条路。
            hint.append(f"did you mean `{close}`?  try: wave info {close}")
        # 这一句是整段提示的目的：把「名字错」与「网络 / 镜像挂了」分开。
        # 用户看到「HTTP 404」时的第一反应是去查 GitHub 和镜像，而那通常不是原因。
        hint.append(f"the name was checked against all {len(names)} package name(s) "
                    f"in the index, so this is not a network or mirror problem")
        if examples:
            hint.append(f"{label}: " + ", ".join(examples))
        hint.append("list every match for part of a name: wave search <part of a name>")
        if domains.is_custom("api"):
            hint.append("if the mirror simply does not carry this package, run it again "
                        "and answer y to use the official source")
        steplog.fail(f"no package named '{package_name}' in the index", hint=hint,
                code=errorcode.NOT_FOUND)

    # 名字确实存在，只是镜像没提供它的版本清单
    steplog.fail(
        f"the index has no version list for {package_name}",
        request=api_url,
        response="HTTP 404",
        hint=["the package name is right; the mirror is missing this file",
              "ask the administrator to re-run scripts/build_versions_index.py on the mirror",
              "if every package is like this, the mirror has no versions lists yet "
              "(see docs/MIRROR-SETUP.md)"],
                code=errorcode.NOT_FOUND)


def _snapshot_versions(package_name, arch, timeout=DEFAULT_TIMEOUT):
    # 本地快照里这个包在本平台的版本；没有快照（或快照里没有这个包）时返回 []，
    # 调用方退回逐文件取件。超时与本次安装共用，网络不通时只等一次。
    document, source = catalog.ensure(timeout=_as_request_timeout(timeout))
    if source == "missing":
        return []
    return sorted(indexcache.versions(package_name, arch, document))


def fetch_max_version(package_name, timeout=DEFAULT_TIMEOUT, arch=None):
    # 版本清单：有本地快照就先读它（一次取件，之后全是本地查表），没有才逐文件取：
    # 默认走 GitHub API，设了索引镜像时读镜像自己的清单（见 domains.index_list_url）。
    # 镜像清单里没有这个包时，_explain_missing_version_list 会问是否改试官方源；
    # 同意后它返回 True，这里重跑一轮（这时 domains 已经切到官方地址）。
    arch = arch or detect_arch()
    while True:
        snapshot = _snapshot_versions(package_name, arch, timeout)
        if snapshot:
            from versioncompare import get_max_version
            chosen = get_max_version(snapshot)
            steplog.detail(f"{len(snapshot)} version(s) in the local index, "
                           f"highest is {chosen}")
            return chosen

        api_url = domains.index_list_url(package_name)
        steplog.detail(f"GET {domains.redact_url(api_url)}")
        try:
            response = requests.get(api_url, timeout=_as_request_timeout(timeout),
                                    headers=github_api_headers(api_url),
                                    **tls.request_kwargs())
            if response.status_code != 200:
                if response.status_code == 404:
                    if _explain_missing_version_list(package_name, api_url, timeout):
                        continue
                steplog.fail(
                    f"cannot read the version list for {package_name}",
                    request=api_url,
                    response=f"HTTP {response.status_code}",
                    hint="check the network and any --proxy setting, then retry",
                    code=errorcode.NOT_FOUND if response.status_code == 404 else errorcode.HTTP)

            file_list = domains.listing_names(response.text)
            versions = []
            # 只收本平台的记录：同一个版本有 macos/linux × arm64/amd64 四条，
            # 不过滤就会把「别的平台上更高的版本」当成可装版本（装下去 404）。
            wanted = "." + platforminfo.bottle_tag(arch)
            for fname in file_list:
                if fname.endswith("@common") or "@" not in fname:
                    continue
                if not fname.endswith(wanted):
                    continue
                versions.append(platforminfo.strip_bottle_tag(fname.split("@", 1)[1]))

            from versioncompare import get_max_version
            chosen = get_max_version(versions)
            steplog.detail(f"{len(versions)} version(s) listed, highest is {chosen}")
            return chosen
        except SystemExit:
            raise
        except Exception as e:
            steplog.fail("error while reading the version list", request=api_url, response=str(e),
                         hint=tls.hints(e, api_url,
                                        fallback="check the network and any --proxy setting, then retry"),
                    code=errorcode.for_exception(e, api_url))


# -------------------- 核心安装流程 --------------------

INSTALL_STEPS = [
    "parse command line",
    "resolve package name",
    "detect architecture",
    "fetch version list",
    "read package metadata",
    "read version record",
    "choose payload",
    "download",
    "verify and install",
    "install dependencies",
    "relocate and link",
]


def _invoked_as():
    """用户敲的那个名字：`wave`，而不是 `wave.py`。报错里的命令要能直接照抄。"""
    name = Path(sys.argv[0]).name
    return "wave" if name.startswith("wave") else name


def _launcher_path():
    """启动器的绝对路径。

    `sudo wave install` 经常跑不通：sudo 默认 env_reset，PATH 被换成它自己的
    默认值，而 wave 在 <prefix>/links 里 —— 那是用户自己加进 PATH 的目录。
    报错里给全路径，用户复制就能跑，不必先猜「为什么 command not found」。
    """
    launcher = PREFIX / "lib" / "wave"
    return str(launcher) if launcher.exists() else _invoked_as()


def handle_install(input_string):
    """`wave install` 的入口：一个包走原路径，多个包（逗号分隔）逐个装。

    多个包时逐个安装，**一个失败不影响其余**：装完统一汇总，有失败就以非 0 退出。
    这样 `wave install jq, yq, fx` 里某一个名字打错，不会让另外两个白等一场 ——
    而逐个装的选择也正是 apt/brew 用户的直觉。
    """
    # 旗标先校验一次，再拆包名。否则拼错的取值旗标（`--limit-rte 10k`）会让
    # 它的值被当成第二个包名：同一条参数错误打印两遍，还多一次「安装失败」。
    parse_flags(input_string)
    specs = package_specs(input_string)
    if len(specs) <= 1:
        return _install_single(input_string)

    ver_flag = common.value(input_string, "--ver")
    if ver_flag is not None:
        steplog.fail(
            "--ver cannot be used when installing several packages",
            extra=f"packages: {', '.join(specs)}; --ver {ver_flag}",
            hint=["put the version on the package itself, e.g. "
                  "wave install jq@1.8.2, yq@2.47.1",
                  "or install them one by one if they need the same --ver"],
                code=errorcode.USAGE)

    flags = _flag_words(input_string)
    total = len(specs)
    installed = []
    failed = []

    for index, spec in enumerate(specs, 1):
        silent.say(f"🌊 [{index}/{total}] {spec}")
        progressjson.package(spec, "start")
        try:
            _install_single(f"wave install {spec} {flags}".strip())
            installed.append(spec)
            progressjson.package(spec, "ok")
        except SystemExit as exit_error:
            code = exit_error.code
            if code in (None, 0):
                installed.append(spec)
                progressjson.package(spec, "ok")
            else:
                failed.append(spec)
                progressjson.package(spec, "failed")

    silent.say(f"🌊 Installed {len(installed)} of {total} package(s)")
    for spec in installed:
        silent.say(f"🌊   ok    {spec}")
    for spec in failed:
        silent.say(f"🌊   failed {spec}")

    if failed:
        steplog.fail(
            f"{len(failed)} of {total} package(s) failed to install",
            extra=", ".join(failed),
            hint=["the packages listed as ok above are installed and usable",
                  "fix the problem and run the failed ones again, e.g. "
                  f"wave install {failed[0]}"])
    sys.exit(0)


def _install_single(input_string, skip_installed_prompt=False):
    """安装一个包，并在整段过程里持有安装树的锁（见 lib/lock.py）。

    `skip_installed_prompt` 给 `wave reinstall` 用：它本来就是「同一版本再来一遍」，
    不能再因为「已经装过」而反问一次。
    """
    from lock import tree_lock
    with tree_lock("install"):
        # 拿到锁才敢打扫：downloads/tmp 里可能有另一个 wave 正在写的 .partial
        # （见 lib/lock.py 的说明）。放在下载之前，顺手腾出的空间正好给这次用。
        from downloads import sweep_stale_partials
        sweep_stale_partials()
        # 镜像缺包时经用户同意会临时切到官方源；一个包装完就恢复，
        # 多包安装里下一个包仍然先按原来的镜像走。
        saved_source = domains.official_snapshot()
        try:
            return _install_single_locked(input_string, skip_installed_prompt)
        finally:
            domains.restore_official(saved_source)


def _install_single_locked(input_string, skip_installed_prompt=False):
    # 参数解析
    steplog.reset()
    steplog.plan(INSTALL_STEPS)

    # 先解析旗标、打开追踪，再报第一步 —— 否则 -v 自己的这一步会被漏掉
    config = handle_download_args(input_string)
    steplog.set_verbose(config["verbose"])
    # --no-link 要跨到 shell 那一步（链接是 pkginstaller.sh 建的），两处共用这一个值
    no_link = bool(set(flags_module.NO_LINK) & set(input_string.split()))

    # 系统级安装（装到 /opt、/usr/local）时安装树归 root:<管理员组>、775：
    # 管理员组成员直接写得进去，**不需要 sudo**。剩下的写不进去的人只有两类 ——
    # 不在管理员组里的普通用户，以及别的机器上搬过来的、组不对的旧安装。
    #
    # 不在这里先说清楚的话，报错会发生在下载那一步，还被归因成「网络或代理问题」——
    # 实测过：`Permission denied: .../downloads/tmp/xxx.partial`，提示全跑偏。
    if not os.access(PREFIX, os.W_OK):
        steplog.fail(
            f"no write permission on {PREFIX}",
            response=f"running as uid {os.getuid()}; this tree is owned by root and writable "
                     f"only by its group",
            hint=["packages can be installed by an administrator; give the full path "
                  "(sudo has its own PATH):",
                  f"  sudo {_launcher_path()} install <package>",
                  "everyone else can still run the installed packages",
                  "the install root is fixed; ask an administrator to run the installer"],
                code=errorcode.PERMISSION)

    steplog.begin("parse command line")
    steplog.detail(f"args {input_string.strip() or '(empty)'}")
    steplog.detail(f"install dir {PREFIX}")
    steplog.trace_domains()

    # 1. 解析包名
    steplog.begin("resolve package name")
    raw_pkg = first_package_token(input_string)
    if not raw_pkg:
        steplog.fail(
            "no package name on the command line",
            extra=f"you entered: {input_string.strip() or '(empty)'}",
            hint="usage: wave install <package>, for example wave install jq",
                code=errorcode.USAGE)

    if "@" in raw_pkg:
        ParsePkgName = raw_pkg.split("@")[0]
    else:
        ParsePkgName = raw_pkg

    # 包名会同时进入 URL 与文件路径，先过白名单（剔除 / \ % @ 空白等）
    ParsePkgName = require_safe_token(ParsePkgName, "package name")
    steplog.detail(f"package {ParsePkgName}")

    # 别名只影响输入解析：解析到规范包名后，URL、安装目录（Shore/<bin_name>/）、
    # 链接名全都按规范名走，安装树里不会多出第二个目录。
    resolved = catalog.resolve_alias(ParsePkgName, config["timeout"])
    if resolved != ParsePkgName:
        steplog.detail(f"{ParsePkgName} is an alias for {resolved}")
        ParsePkgName = resolved

    # 2. 获取架构
    steplog.begin("detect architecture")
    ARCH = detect_arch()
    steplog.detail(f"architecture {ARCH}")

    # 3. 解析版本号（只看包名 token，避免 --proxy 里的 user:pass@host 被误认）
    steplog.begin("fetch version list")
    ver_flag = common.value(input_string, "--ver")
    ParsePkgVersion = None
    if "@" in raw_pkg:
        if ver_flag is not None:
            steplog.fail(
                "the package name carries a version and --ver was given too",
                extra=f"package {raw_pkg}, --ver {ver_flag}",
                hint="keep only one, e.g. wave install jq@1.8.2 or wave install jq --ver 1.8.2",
                code=errorcode.USAGE)
        ParsePkgVersion = raw_pkg.split("@", 1)[1].strip()
        if not ParsePkgVersion:
            # `@` 后面空着**不是**「输入了空版本号」，而是「忘了写版本号」——
            # 这个区别决定了怎么处理：
            #   · 不能当成「没指定版本」就退回最新版：用户写下 `@` 就是想钉一个
            #     具体版本，把 `@` 丢掉等于悄悄换掉他的意图；
            #   · 也不该继续走到版本号白名单那里被报成 `Unsafe package version: ''`，
            #     那三行「允许哪些字符」对一个漏写毫无帮助。
            # 所以在这里就地停下：说清是什么毛病，插入符指到漏写的位置，再给一行
            # 能直接照抄的示例。早于任何网络请求 —— 连版本列表都不去取。
            shown = f"wave install {raw_pkg}"
            steplog.fail(
                'version missing after "@"',
                extra=f"{shown}\n{' ' * (len(shown) - 1)}^",
                hint="wave install jq@1.8.2",
                code=errorcode.USAGE)
        steplog.detail(f"version from the package name: {ParsePkgVersion}")
    elif ver_flag is not None:
        if not ver_flag:
            steplog.fail("--ver was given without a version number",
                         hint="for example: wave install jq --ver 1.8.2")
        ParsePkgVersion = ver_flag
        steplog.detail(f"version from --ver: {ParsePkgVersion}")
    else:
        silent.say("🌊 Fetching version info...")
        # 必须把解析好的 Budget 传下去：不传就用 DEFAULT_TIMEOUT（30 秒），
        # 于是 --connect-timeout / --content-time / --max-time 对这条命令的
        # 第一个请求完全无效 —— 而这正是最容易卡住的那个请求。
        ParsePkgVersion = fetch_max_version(ParsePkgName, config["timeout"])
        silent.say("🌊 Version info fetched successfully.")

    # 版本号同样会进 URL 与目录名：`%`、`/`、`..` 这类一律拒绝
    ParsePkgVersion = require_safe_token(ParsePkgVersion, "package version")
    steplog.detail(f"selected version {ParsePkgVersion}")

    # 4. 获取 bin_name（从 @common 文件）
    steplog.begin("read package metadata")
    common_fields = fetch_common_fields(ParsePkgName, config["timeout"])
    bin_name = get_field(common_fields, "bin_name")
    if not bin_name:
        steplog.fail(
            f"the @common file for {ParsePkgName} has no bin_name field",
            request=package_common_url(ParsePkgName),
            response="200, but the expected field is missing",
            hint="this is an index data defect; please report it to the administrator",
                code=errorcode.DATA)

    # bin_name 来自远端 @common，却要当目录名与文件名用，必须过白名单
    bin_name = require_safe_token(bin_name, "bin_name")
    steplog.detail(f"binary name {bin_name}")

    # 4.1 本地已经装过时先问一句「要不要重装」，别不声不响再下一遍。
    #     用户是否显式给了版本，决定了「已有」的判据（见 confirm_reinstall）。
    if not skip_installed_prompt:
        version_explicit = ("@" in raw_pkg) or (ver_flag is not None)
        if not confirm_reinstall(ParsePkgName, bin_name, ParsePkgVersion,
                                 version_explicit):
            label = f"{ParsePkgName}@{ParsePkgVersion}"
            steplog.fail(
                f"{label} is already installed; not reinstalling",
                hint=["answer y at the prompt to reinstall it",
                      f"or run `wave reinstall {label}`",
                      f"or `wave uninstall {ParsePkgName}` removes it first"],
                code=errorcode.DECLINED)

    # 5. 获取 URL 和 SHA256（deps 也写在该版本文件里）
    steplog.begin("read version record")
    while True:
        pkg_version_url = (
            f"{domains.api_domain()}/{ParsePkgName}/"
            f"_{ParsePkgName}@{ParsePkgVersion}.{platforminfo.bottle_tag(ARCH)}"
        )
        steplog.detail(f"GET {domains.redact_url(pkg_version_url)}")
        try:
            resp = requests.get(pkg_version_url, timeout=config["timeout"].request_timeout,
                                **tls.request_kwargs())
        except Exception as e:
            steplog.fail("error while reading the version record",
                         request=pkg_version_url,
                         response=str(e),
                         hint=tls.hints(e, pkg_version_url,
                                        fallback="check the network and any --proxy setting, then retry"),
                    code=errorcode.for_exception(e, pkg_version_url))
        if resp.status_code == 200:
            break
        if config["verbose"]:
            print(resp.text)
        if resp.status_code == 404:
            if confirm_official_source(ParsePkgName):
                steplog.detail(f"retrying {ParsePkgName}@{ParsePkgVersion} from the official source")
                continue
            steplog.fail(
                f"the mirror has no version record for {ParsePkgName}@{ParsePkgVersion}",
                request=pkg_version_url,
                response="404 Not Found",
                hint=[f"run `wave search {ParsePkgName}` to see the available versions",
                      "check SUMMERWAVE_API_DOMAIN points at <mirror>/Summerwave/sealane/HEAD"],
            code=errorcode.NOT_FOUND)
        steplog.fail(
            "could not read the version record",
            request=pkg_version_url,
            response=f"HTTP {resp.status_code}",
            hint="usually the network or the mirror is temporarily unavailable; "
                 "retry later. -v shows the raw response.",
        code=errorcode.HTTP)

    sha_match = re.search(r'sha256:\s*"([^"]+)"', resp.text)
    file_match = re.search(r'file:\s*"([^"]+)"', resp.text)
    url_match = re.search(r'^url:\s*"([^"]+)"', resp.text, re.M)
    steplog.detail(f"200, {len(resp.text)} bytes; "
                   f"sha256 {'present' if sha_match else 'missing'}, "
                   f"file {'present' if file_match else 'missing'}, "
                   f"url {'present' if url_match else 'missing'}")

    # 没有校验值就必须拒绝安装：索引记录是信任的起点，缺了 sha256 就无法确认
    # 下载到的内容与索引声明的一致。HTTPS 只保护传输，不保护产物。
    if not sha_match:
        steplog.fail(
            f"the version record for {ParsePkgName}@{ParsePkgVersion} has no sha256",
            request=pkg_version_url,
            extra=resp.text.strip()[:400],
            hint=["without a checksum the download cannot be verified, so it is refused",
                  "HTTPS protects the transfer, not the artefact -- this is an index "
                  "data defect; please report it to the administrator"],
                code=errorcode.DATA)

    ParsePkgSHA256 = sha_match.group(1)

    if not re.fullmatch(r"[0-9a-f]{64}", ParsePkgSHA256):
        steplog.fail(
            f"the sha256 for {ParsePkgName}@{ParsePkgVersion} is malformed",
            request=pkg_version_url,
            extra=f"got {ParsePkgSHA256!r}",
            hint="expected 64 lowercase hex characters; this is an index data defect, "
                 "please report it to the administrator",
                code=errorcode.DATA)

    # 5.1 解析 deps 字段（写在版本文件里，可能多行），缺失视为无依赖
    version_fields = parse_common_fields(resp.text)
    dep_refs = get_deps(version_fields)

    # 5.1.0 「这份产物构建时就重定位好了」的声明，只在版本记录里写
    #   relocated: "loader_path"。
    # 产物里的 _RELOCATED 标记文件**不认**：它是 MacWave 4.x 客户端读的东西，0.1.0 起
    # 打包时就被 scripts/prepare_bottle.py 的 repack() 排除掉了。留着「也认标记」
    # 这条路的后果很具体：单文件产物的归档根里躺着那个 13 字节的标记时，
    # 老客户端会把它当程序装上去（`@loader_path: command not found`）。
    # 声明为真时客户端**一个字节都不改**，连扫描都不做 —— 这就是「用户端不再构建」。
    # 声明本身受两个东西保护：索引记录是信任起点，产物字节由 sha256 锁死。
    prebuilt = (get_field(version_fields, "relocated") or "").strip() == "loader_path"

    # 5.1.1 安装形态：缺省 binary（只取一个可执行文件），tree 表示整树软件包。
    #       两种形态的落盘位置都是 bin/{名}@{版本}/，区别只在于整棵树是否保留。
    install_fields = version_fields.get("install") or ["binary"]
    install_mode = install_fields[0].strip() or "binary"
    if install_mode not in ("binary", "tree"):
        steplog.fail(
            f"the version record for {ParsePkgName}@{ParsePkgVersion} has an unknown install field",
            request=pkg_version_url,
            extra=f"got {install_mode!r}",
            hint=['expected "binary" (the default) or "tree"; this is an index data defect, '
                  'please report it to the administrator'],
                code=errorcode.DATA)

    # 5.1.2 是否需要 root：sudo: "true" 时链接进 <根>/sbin/，而不是 bin/。
    # 这是**作者声明**，不从二进制里猜 —— 一个程序是否需要 root 只有上游知道。
    sudo_value = (get_field(version_fields, "sudo") or "").strip().lower()
    if sudo_value not in ("", "true", "false", "1", "0"):
        steplog.fail(
            f"the version record for {ParsePkgName}@{ParsePkgVersion} has an unknown sudo field",
            request=pkg_version_url,
            extra=f"got {sudo_value!r}",
            hint=['expected "true" or "false" (or omitted); this is an index data defect, '
                  'please report it to the administrator'],
                code=errorcode.DATA)
    needs_sudo = sudo_value in ("true", "1")

    # sudo 包的最终权限是 root:wheel 0700；非 root 安装会留下一份
    # “管理员是 owner”的文件，0700 拦不住安装者本人。所以在下载前就拒绝，
    # 让调用方改用绝对路径的 sudo —— sudo 的 secure_path 不含 <prefix>/bin。
    if needs_sudo and os.geteuid() != 0:
        launcher = PREFIX / "bin" / "wave"
        steplog.fail(
            f"{ParsePkgName}@{ParsePkgVersion} needs root; run it with sudo",
            request=pkg_version_url,
            extra="the package is marked sudo: \"true\" in the index",
            hint=[f"sudo {launcher} install {ParsePkgName}",
                  "its binary and sbin link must be owned by root:wheel"],
                code=errorcode.PERMISSION)

    # 5.2 实验性：版本记录可以声明 min_os，低于它时警告并问一句（MacWave 4.3 转正）。
    # 放在下载之前：答复是「不装」时不该先花带宽。
    if not confirm_min_os(resp.text, ParsePkgName, ParsePkgVersion, config["force"]):
        steplog.fail(
            f"not installing {ParsePkgName}@{ParsePkgVersion}: "
            "it declares a newer macOS than this machine runs",
            request=pkg_version_url,
            hint=["nothing was downloaded or installed",
                  "run it again and answer y at the prompt to install anyway",
                  f"`wave info {ParsePkgName}` shows the declaration"],
                code=errorcode.DECLINED)

    # 6. 从哪儿取、文件叫什么，交给 domains.resolve_payload 决定。
    #
    #    MacWave 4.0 从 GHCR 取（一个包一个仓库名，版本即 tag，架构在 OCI index 里）。
    #    索引里的 url 字段只在「镜像上没有这个产物」时作为回退地址，且要用户点头
    #    （见 confirm_upstream_fallback）。
    steplog.begin("choose payload")
    payload = domains.resolve_payload(
        "bottle", ParsePkgName, ParsePkgVersion, ARCH,
        upstream_filename=file_match.group(1) if file_match else "",
        upstream_url=url_match.group(1) if url_match else "")

    # 文件名会被当路径用，来自远端数据，必须过白名单
    original_filename = require_safe_filename(payload["filename"], "file name")
    steplog.detail(f"upstream file {file_match.group(1) if file_match else '(no file field)'}")
    steplog.detail(f"stored file {original_filename}")
    steplog.detail(f"source {domains.redact_url(payload['url'])}")
    if dep_refs:
        steplog.detail(f"dependencies {', '.join(dep_refs)}")

    # 7. 下载
    steplog.begin("download")
    DOWNLOAD_TMP.mkdir(parents=True, exist_ok=True)
    temp_path = DOWNLOAD_TMP / f"{original_filename}.partial"
    assert_inside(temp_path, DOWNLOAD_TMP, "download path")

    # 7.1 镜像上没有这个产物（保留策略把它剪掉了，或者镜像没同步全）时，可以回退到
    #     索引记录里的上游地址。两条前提缺一不可：
    #       · 确实配了镜像 —— 官方源就是默认地址，回退过去还是同一个 404；
    #       · 记录里有 https 上游地址。
    #     代价必须讲清楚：我们会重打包，上游字节与索引里的 sha256 不是同一份，
    #     所以**这条路上没有校验和**。因此每次都要人明确答复。
    unverified = False
    if payload["can_fall_back"] and not mirror_has_payload(payload["url"], config):
        if not confirm_upstream_fallback(ParsePkgName, ParsePkgVersion,
                                         payload["upstream"]):
            hint = [f"the mirror at {domains.redact_url(domains.bottle_domain())} does not "
                    "carry this version; it may keep only the newest few"]
            if consent.refused():
                # --no 是用户自己事先说的「不」：再劝「回答 y」没有意义，该说的是怎么改回来。
                hint.append("--no is set, so the upstream fallback was not offered; "
                            "drop --no to answer the prompt yourself")
            else:
                hint.append("answer y at the prompt to fetch it from the upstream release, or")
            hint.append(f"install a version the mirror does carry: `wave info {ParsePkgName}`")
            steplog.fail(
                f"{ParsePkgName}@{ParsePkgVersion} is not on the mirror",
                request=domains.redact_url(payload["url"]),
                response="404 Not Found (head request)",
                hint=hint,
                code=errorcode.DECLINED)
        unverified = True
        steplog.detail(f"falling back to {domains.redact_url(payload['upstream'])}")

    download_file(payload["upstream"] if unverified else payload["url"],
                  temp_path, config, input_string, bin_name,
                  # 回退到上游的那一份与索引里的 sha256 不是同一份字节，没法校验。
                  expected_sha=None if unverified else ParsePkgSHA256)

    # 8. 删掉 .partial 后缀
    final_download_path = DOWNLOAD_TMP / original_filename
    assert_inside(final_download_path, DOWNLOAD_TMP, "download path")
    temp_path.rename(final_download_path)

    # 9. 拼接长字符串并传给 pkginstaller.sh（同时带上依赖列表）
    steplog.begin("verify and install")
    steplog.detail("extract / verify sha256 / place / relocate Mach-O is done by pkginstaller.sh")
    target_dir = pkg_dir(bin_name, ParsePkgVersion)
    assert_inside(target_dir, payload_root(), "install target")
    steplog.detail(f"target dir {target_dir}")
    steplog.detail(f"install form {install_mode}")
    pkg_info_string = "\n".join([
        ParsePkgName,
        ParsePkgVersion,
        ParsePkgSHA256 or "",
        str(target_dir),
        str(PREFIX),
        bin_name,
        "",
        original_filename,
        install_mode,
        "1" if needs_sudo else "0",
    ])
    deps_string = "\n".join(dep_refs)

    try:
        script_path = os.path.join(os.path.dirname(__file__), 'pkginstaller.sh')
        # 链接是 pkginstaller.sh 建的（第 12 步只是兜底重指），所以 --no-link 必须
        # 一路传到 shell —— 只在这里判断的话，旗标看起来生效了，bin/<名> 却还在。
        shell_env = dict(os.environ)
        shell_env["MW_PYTHON"] = sys.executable
        if no_link:
            shell_env["MW_NO_LINK"] = "1"
        # 回退到上游的那一份与索引里的 sha256 不是同一份字节，没法校验。
        # 用**单独的进程环境**告诉 shell（不是 os.environ）：随后的依赖安装走另一条
        # 路径，不该继承这个「别校验」的开关。
        if unverified:
            shell_env["MW_UNVERIFIED_PAYLOAD"] = "1"
        result = subprocess.run(
            ['bash', script_path, pkg_info_string, deps_string],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=shell_env
        )
        silent.show(result)
        if result.returncode != 0:
            steplog.fail(
                "the install shell stage failed (extract / verify / place)",
                extra=(result.stdout or "").strip()[-800:],
                hint=["the output above comes from pkginstaller.sh and usually names the cause",
                      "if it stops at sha256, the mirror content disagrees with the index; "
                      "contact the administrator"])
    except Exception as e:
        steplog.fail("could not run pkginstaller.sh", extra=str(e),
                     hint="check the install tree is complete; the official installer can repair it")

    # 10. 安装依赖（递归处理依赖的依赖，进度条与软件包一致）
    if dep_refs:
        steplog.begin("install dependencies")
        steplog.detail(f"{len(dep_refs)} dependencies to resolve")
        install_dependencies(dep_refs, ARCH, config, input_string,
                             ("pkg", bin_name, ParsePkgVersion))

    # 11. 路径替换：依赖与软件包都就位后统一做一遍
    #     （必须放最后：先装的依赖可能引用后装的依赖，提前替换会解析不到）
    steplog.begin("relocate and link")
    # 0.1.0 起不再有「事后重定位」这一步：产物在构建期就是位置无关的
    # （scripts/relocate_rpath.py 在打 bottle 时写 @loader_path），装上去直接能用。
    # 以前这里对绝对路径的旧产物跑一遍 transfer.sh，那条兼容路径已删除。
    steplog.detail("bottles are position-independent at build time; no rewrite needed")

    # 12. 把不带版本号的软链接指到刚装好的版本（--no-link 可跳过）。
    #     带版本号的链接（`{命令}@{版本}`）已经由 shell 那一步建好，--no-link 不影响它们。
    linked = False
    if not no_link:
        try:
            from linker import link_package
            if link_package(bin_name, ParsePkgVersion):
                linked = True
                silent.say(f"🌊 Linked {bin_name} -> {bin_name}@{ParsePkgVersion}")
        except Exception as error:
            print(f"{YELLOW}🌊 Warning: could not create the unversioned link ({error}).{RESET}")

    # 13. 写收据（Note）。**只写不读**：.is_a_tree 与 .depped_* 仍然照旧，
    #     等 Note 能被 uninstaller / linker / doctor 读之后再删它们。
    #     放在最后一步，是因为它是「这个条目装好了」的凭据。
    import receipt
    receipt.write_note(
        target_dir,
        name=bin_name, version=ParsePkgVersion, arch=ARCH,
        requested=True, linked=linked,
        tree=(install_mode == "tree"),
        sudo=needs_sudo,
        deps=dep_refs,
        commands=(receipt.tree_commands(target_dir) if install_mode == "tree" else [bin_name]),
        link_note=None if linked else "not linked (--no-link or link failure)",
        bottle={
            "file": original_filename,
            "sha256": ParsePkgSHA256,
            "url": payload.get("url", ""),
            "relocated": "loader_path" if prebuilt else "",
            "install": install_mode,
        },
    )

    # 14. --json-progress 的收尾事件：收据写完才算「这个包真的装好了」，
    #     所以它放在最后，而不是紧跟着链接那一行。
    progressjson.done(ParsePkgName, ParsePkgVersion, bin_name=bin_name, linked=linked)


if __name__ == "__main__":
    try:
        input_string = " ".join(sys.argv[1:])
        handle_install(input_string)
    except KeyboardInterrupt:
        silent.say("🌊 Operation cancelled by user.")
        silent.say("🌊 You can use -C to resume the download next time.")
        sys.exit(130)
