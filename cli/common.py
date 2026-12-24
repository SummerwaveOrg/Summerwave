#!/usr/bin/env python3

# common.py

# 公共旗标的**唯一解析入口**。
#
# 「公共」= cli/flags.py 里 GLOBAL 那一组：-v / -C / --skip-ssl / --limit-rate /
# --proxy / --max-time / --connect-timeout / --content-time。
#
# 为什么必须只有一份：同一个 --proxy，install 会校验协议、再写进 requests 的
# proxies；selfupdate 只从环境变量拿值，于是 `wave selfupdate --proxy foo` 一声不响
# 地忽略，`wave install jq --proxy foo` 报错退出。旗标的**含义**不该取决于哪条
# 命令在读它。解析与校验收到这里之后，同样的输入在任何命令下都得到同样的结果、
# 同样的报错与同样的退出码。
#
# 分层，三层各管一件事，不要互相越界：
#
#   cli/flags.py     词法：一个词怎么拆成旗标名（纯函数，不打印、不退出）
#   net/timeouts.py  时长语义：40s / 1min20s / 2h → 秒，以及 Budget 的组装
#   cli/common.py    ★ 本文件：把上面两层拼成「这次命令行的公共选项」，
#                    校验与报错只在这里发生
#   各 handler        只消费 parse() 的结果，不再自己 flag_value()
#
# 白名单校验仍归各命令自己（pkginstaller.ALLOWED_FLAGS 等）：哪些旗标**能出现**
# 是每条命令的事，而它们**是什么意思**是这里的事。

import os
import re
import shutil
import sys

import flags
import timeouts


RED_BOLD = '\033[1;31m'
RESET = '\033[0m'

# `-x` / `--proxy` 只认这三种前缀。别的写法不是「用法偏好」，是打错了 —— 而打错的
# 代理如果被静默忽略，用户看到的是「网络不通」，会去查网络。
PROXY_SCHEMES = ("http://", "https://", "socks5://")

# `--proxy` 的值写进这些环境变量，这条命令的**所有**请求就都走代理：
# requests（trust_env 默认开）、urllib、以及 bash 子脚本里的 curl 都读它们。
# 逐个改造调用点做不到 —— requests.get 有十来处，还有一整层 bash。
PROXY_ENV_VARS = ("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY",
                  "https_proxy", "http_proxy", "all_proxy")

# 取值类旗标 → 报错时给一条能照抄的写法。键就是这里认的全部取值旗标。
VALUE_EXAMPLES = {
    "-x": "http://127.0.0.1:8080",
    "--proxy": "http://127.0.0.1:8080",
    "--limit-rate": "400K",
    "--max-time": "1min",
    "--connect-timeout": "10s",
    "--content-time": "1min",
    "--http-version": "1.1",
    "--proto": "=https",
    "--proto-redir": "=https",
    "--proto-default": "https",
    "--tls-version": "1.2",
    "--tls-max": "1.3",
    # 下面这几个是「下载行为」的旋钮，requests 表达不了，所以一旦给出就走 curl。
    # 只收命名旗标，不做 curl 原文透传：`-k`/`-o`/`-K` 那类会绕开校验与临时目录
    # 检查（理由见 docs/MIRROR-SETUP.md 与 SECURITY.md）。
    "--retry": "3",
    "--retry-delay": "2s",
    "--interface": "en0",
    "--resolve": "mirror.example.cn:443:203.0.113.10",
    "--ciphers": "ECDHE-RSA-AES128-GCM-SHA256",
    "--tls13-ciphers": "TLS_AES_128_GCM_SHA256",
}

# --retry 的上限。curl 自己也允许更大，但「重试 50 次要半小时」通常说明问题
# 不在抖动上，早点失败、把错误亮出来更有用。
RETRY_LIMIT = 20
# --retry-delay 的上限（秒）。真实需求都是个位数。
RETRY_DELAY_LIMIT = 300

# --interface / --ciphers 的字符集。都只是「名字」，不该出现空白与 shell 元字符。
INTERFACE_RE = re.compile(r"^[A-Za-z0-9._:@!-]{1,64}$")
CIPHER_RE = re.compile(r"^[A-Za-z0-9_:.+-]{1,512}$")
# curl 的 --resolve 写法：`[+]host:port:addr[,addr]`，IPv6 的地址要带方括号。
# 拆成逐段校验而不是一条大正则：地址可能是 IPv4、[IPv6] 或主机名，三者混写
# （`h:443:1.2.3.4,[::1]`）是合法的，一条正则写出来既难读也难改。
HOST_RE = re.compile(r"^[A-Za-z0-9.*_-]{1,253}$")
ADDR_RE = re.compile(r"^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9.*_-]+)$")


def _valid_resolve(value):
    """`[+]host:port:addr[,addr]…` 的逐段校验。"""
    text = value[1:] if value.startswith("+") else value
    host, separator, rest = text.partition(":")
    if not separator or not HOST_RE.match(host):
        return False
    port, separator, addrs = rest.partition(":")
    if not separator or not port.isdigit() or not 1 <= int(port) <= 65535:
        return False
    for addr in addrs.split(","):
        # 以 - 开头会被 curl 当成旗标，这里直接挡掉
        if not addr or addr.startswith("-") or not ADDR_RE.match(addr):
            return False
    return True

# HTTP 版本 ↔ curl 旗标。auto 表示不干预。
HTTP_VERSIONS = {
    "auto": None,
    "1.0": "--http1.0",
    "1.1": "--http1.1",
    "2": "--http2",
    "2-prior": "--http2-prior-knowledge",
}

# TLS 版本只接受 curl 认识的这四个。--tls-version 是「最低版本」，
# --tls-max 是「最高版本」，与 curl 的 --tlsv1.x / --tls-max 对应。
TLS_VERSIONS = ("1.0", "1.1", "1.2", "1.3")


class Options:
    """一次命令行的公共选项。字段都是「解析完、校验过」的终值。"""

    __slots__ = ("verbose", "resume", "skip_ssl", "assume_yes", "assume_no",
                 "proxy", "limit_rate", "timeout_raws", "timeouts",
                 "http_version", "proto", "proto_redir", "proto_default",
                 "tls_version", "tls_max",
                 "retry", "retry_delay", "ip_version", "interface", "resolves",
                 "ciphers", "tls13_ciphers")

    def __init__(self):
        self.verbose = False
        self.resume = False
        self.skip_ssl = False
        # -y / --yes：三处询问（min_os / --skip-ssl / -X 删旧版本）统一按同意处理。
        # 语义与其它处唯一的解释在 cli/consent.py。
        self.assume_yes = False
        # --no：同三处统一按**拒绝**处理，不再提问。只给长写法 —— 短字母留给
        # 以后要加的旗标，两个字母的开关不值得占一个位置。
        self.assume_no = False
        self.proxy = ""
        self.limit_rate = None
        self.timeout_raws = {}
        self.timeouts = timeouts.Budget()
        self.http_version = None
        self.proto = ""
        self.proto_redir = ""
        self.proto_default = ""
        self.tls_version = ""
        self.tls_max = ""
        # None = 用内置默认（重试 2 次、间隔 2 秒）。0 是「不重试」，与「没给」不同。
        self.retry = None
        self.retry_delay = None
        # "" / "4" / "6"：强制 IPv4 / IPv6。两者同时给没有意义，解析时报错。
        self.ip_version = ""
        self.interface = ""
        # --resolve 可重复：每条一个 host:port:addr。顺序保留、重复的去掉。
        self.resolves = []
        self.ciphers = ""
        self.tls13_ciphers = ""

    def uses_curl(self):
        """这些选项能否由 requests 表达。

        requests 只会 HTTP/1.1，不支持 --proto/--tls-*；只要用户显式改了其中
        任何一项，就必须走 curl。auto / 1.1 仍走 requests。
        """
        return (self.http_version not in (None, "auto", "1.1")
                or bool(self.proto or self.proto_redir or self.proto_default
                        or self.tls_version or self.tls_max)
                # 下面这些 requests 完全没有对应物：重试策略读的是 urllib3 的，
                # 绑网卡 / 钉 IP / 指定密码套件它一个都表达不了。
                or self.retry is not None or self.retry_delay is not None
                or bool(self.ip_version or self.interface or self.resolves
                        or self.ciphers or self.tls13_ciphers))

    def __repr__(self):
        return (f"Options(verbose={self.verbose}, resume={self.resume}, "
                f"skip_ssl={self.skip_ssl}, assume_yes={self.assume_yes}, "
                f"assume_no={self.assume_no}, "
                f"proxy={self.proxy!r}, "
                f"limit_rate={self.limit_rate}, timeouts={self.timeouts}, "
                f"retry={self.retry}, retry_delay={self.retry_delay}, "
                f"ip_version={self.ip_version!r}, interface={self.interface!r}, "
                f"resolves={self.resolves})")


# -------------------- 解析 --------------------

def _words(source):
    return source.split() if isinstance(source, str) else list(source)


def parse(source):
    """解析公共旗标。source 可以是命令行文本，也可以是已经 split 过的词列表。

    不属于公共旗标的词一律跳过 —— 「这条命令认不认某个旗标」由各命令的白名单
    决定；这里只回答「值是多少、合不合法」。取值不合法时报错并退出 1。
    """
    words = _words(source)
    options = Options()
    raws = {}
    index = 0

    while index < len(words):
        word = words[index]
        index += 1

        if word == "-":
            # 单独一个 - 之后全是参数，与 install / latest 的约定一致
            break
        if not word.startswith("-"):
            continue

        if not word.startswith("--"):
            # 短旗标簇：-v、-C、-vC。簇里别的字母（-s、-X、-F…）是各命令的事，
            # 这里不认也不拒绝。-x 是唯一带值的短旗标：它必须是簇的最后一个字母，
            # 值取下一个词（`-x URL` / `-vx URL`），或写在 `=` 后面（`-x=URL`）。
            cluster = flags.short_cluster(word) or ""
            if "x" in cluster:
                head, _marker, tail = cluster.partition("x")
                _apply_cluster(options, head)
                if not tail:
                    raw, index = _take(words, index, "-x", False, "")
                elif tail.startswith("="):
                    raw = tail[1:]
                else:
                    # `-xURL` 会让 URL 的字母很难与短旗标簇区分；只认空格与 `=` 两种分隔。
                    print(f"{RED_BOLD}🌊 Error: -x takes its value after a space or '=', "
                          f"e.g. -x http://127.0.0.1:8080 or "
                          f"-x=http://127.0.0.1:8080.{RESET}")
                    sys.exit(1)
                _apply(options, raws, "-x", raw)
                continue
            _apply_cluster(options, cluster)
            continue

        name, has_inline, inline = word.partition("=")
        if name == "--verbose":
            options.verbose = True
        elif name == "--continue":
            options.resume = True
        elif name == "--skip-ssl":
            options.skip_ssl = True
        elif name == "--yes":
            options.assume_yes = True
        elif name == "--no":
            options.assume_no = True
        elif name in VALUE_EXAMPLES:
            raw, index = _take(words, index, name, has_inline, inline)
            _apply(options, raws, name, raw)

    if "-4" in words and "-6" in words:
        # 两者同时给：curl 里后一个赢，但那属于「谁最后写的」这种不可预期的语义。
        # 直接拒绝，让用户自己挑一个。
        print("🌊 Error: -4 and -6 are mutually exclusive")
        print("🌊 Next  pick one: -4 for IPv4 only, -6 for IPv6 only")
        raise SystemExit(1)

    if options.assume_yes and options.assume_no:
        # 两个方向的事先表态同时出现没有合理解释，也没有「后者优先」的共识可依。
        # 报错比替用户挑一个更安全：挑错的那一次，代价是不该装的东西装上了。
        print("🌊 Error: --yes and --no are mutually exclusive")
        print("🌊 Next  pick one: --yes to answer yes to every question, "
              "--no to answer no")
        raise SystemExit(1)

    # 时长统一交给 net/timeouts.py：它才是「40s 是多少秒」的唯一实现
    options.timeout_raws = raws
    options.timeouts = timeouts.from_values(raws, fail=cannot_parse)
    return options


def _apply_cluster(options, cluster):
    """短旗标簇里不带值的那些字母。各命令独有的字母在这里不认也不拒绝。"""
    for letter in cluster:
        if letter == "v":
            options.verbose = True
        elif letter == "C":
            options.resume = True
        elif letter == "y":
            options.assume_yes = True
        elif letter in ("4", "6"):
            options.ip_version = letter


def _take(words, index, name, has_inline, inline):
    """取出一个取值类旗标的值：`--name=value` 直接用，`--name value` 取下一个词。"""
    if has_inline:
        return inline, index
    if index < len(words):
        return words[index], index + 1
    return "", index


def _apply(options, raws, name, raw):
    if raw == "":
        needs_value(name)

    if name in ("-x", "--proxy"):
        if not raw.startswith(PROXY_SCHEMES):
            print('🌊 Proxy error, please check your network proxy settings, '
                  'whether the input is correct, or contact your ISP.')
            sys.exit(1)
        options.proxy = raw
    elif name == "--limit-rate":
        rate = parse_rate_limit(raw)
        if rate is None:
            cannot_parse(name, raw)
        options.limit_rate = rate
    elif name == "--http-version":
        value = raw.strip().lower()
        if value not in HTTP_VERSIONS:
            cannot_parse(name, raw)
        options.http_version = value
    elif name in ("--proto", "--proto-redir"):
        value = _parse_proto_list(name, raw)
        if name == "--proto":
            options.proto = value
        else:
            options.proto_redir = value
    elif name == "--proto-default":
        value = raw.strip().lower()
        if not value or not re.match(r"^[a-z][a-z0-9+.-]*$", value):
            cannot_parse(name, raw)
        options.proto_default = value
    elif name in ("--tls-version", "--tls-max"):
        value = raw.strip()
        if value not in TLS_VERSIONS:
            cannot_parse(name, raw)
        if name == "--tls-version":
            options.tls_version = value
        else:
            options.tls_max = value
    elif name == "--retry":
        value = raw.strip()
        if not value.isdigit() or int(value) > RETRY_LIMIT:
            cannot_parse(name, raw)
        options.retry = int(value)
    elif name == "--retry-delay":
        # 与三档超时同一套时长语法（`2` / `2s` / `1min`）；curl 只吃整数秒。
        seconds = timeouts._parse_duration(raw)
        if seconds is None or seconds > RETRY_DELAY_LIMIT:
            cannot_parse(name, raw)
        options.retry_delay = max(1, int(round(seconds)))
    elif name == "--interface":
        value = raw.strip()
        if not INTERFACE_RE.match(value):
            cannot_parse(name, raw)
        options.interface = value
    elif name == "--resolve":
        value = raw.strip()
        if not _valid_resolve(value):
            cannot_parse(name, raw)
        if value not in options.resolves:
            options.resolves.append(value)
    elif name in ("--ciphers", "--tls13-ciphers"):
        value = raw.strip()
        if not CIPHER_RE.match(value):
            cannot_parse(name, raw)
        if name == "--ciphers":
            options.ciphers = value
        else:
            options.tls13_ciphers = value
    else:
        # 时长旗标：原样留文本，换算交给 timeouts.from_values
        raws[name] = raw


def value(source, name):
    """取某个取值类旗标的**原始文本**（不做校验）；没有给返回 None。

    给「只有某条命令认识」的取值旗标用（如 install 的 --ver）。公共旗标请走
    parse() —— 那条路径才会校验。
    """
    words = _words(source)
    for index, word in enumerate(words):
        if word == "-":
            break
        if word == name:
            return words[index + 1] if index + 1 < len(words) else ""
        if word.startswith(name + "="):
            return word[len(name) + 1:]
    return None


def _parse_proto_list(flag, raw):
    """校验 curl 风格的协议列表：`=https`、`-all,+https`、`http,https`。

    curl 自己还会再校验一次；这里只挡住空项、空白项和明显乱写的值，
    并把逗号两侧的空白去掉（`=https, http` 是用户能读、curl 也认的写法）。
    """
    entries = [part.strip() for part in raw.split(",")]
    if not entries or any(not item for item in entries):
        cannot_parse(flag, raw)
    for item in entries:
        name = item[1:] if item[:1] in "+-=" else item
        if not name or not re.match(r"^[a-z0-9][a-z0-9+.-]*$", name.lower()):
            cannot_parse(flag, raw)
    return ",".join(entries).lower()


def parse_rate_limit(text):
    """`400K` / `2M` / `1048576` → 每秒字节数；看不懂返回 None。"""
    raw = (text or "").strip().upper()
    multipliers = {"K": 1024, "M": 1024 ** 2, "G": 1024 ** 3}
    unit = raw[-1:]
    number = raw[:-1] if unit in multipliers else raw
    try:
        return float(number) * multipliers.get(unit, 1)
    except ValueError:
        return None


# -------------------- 报错（全仓只有这一份） --------------------

def needs_value(flag):
    example = VALUE_EXAMPLES[flag]
    spelling = (f"{flag} {example}"
                if flag.startswith("-") and not flag.startswith("--")
                else f"{flag}={example}")
    print(f"{RED_BOLD}🌊 Error: {flag} needs a value, e.g. {spelling}.{RESET}")
    sys.exit(1)


def cannot_parse(flag, raw):
    print(f"{RED_BOLD}🌊 Error: cannot parse {flag} value '{raw}'.{RESET}")
    if flag == "--limit-rate":
        print(f"{RED_BOLD}🌊 Use a number of bytes per second, "
              f"or a suffix like 400K, 2M.{RESET}")
    elif flag == "--http-version":
        print(f"{RED_BOLD}🌊 Use one of: auto, 1.0, 1.1, 2, 2-prior.{RESET}")
    elif flag in ("--proto", "--proto-redir"):
        print(f"{RED_BOLD}🌊 Use curl's list syntax, e.g. =https or -all,+https.{RESET}")
    elif flag == "--proto-default":
        print(f"{RED_BOLD}🌊 Use a protocol name, e.g. https.{RESET}")
    elif flag in ("--tls-version", "--tls-max"):
        print(f"{RED_BOLD}🌊 Use one of: 1.0, 1.1, 1.2, 1.3.{RESET}")
    elif flag == "--retry":
        print(f"{RED_BOLD}🌊 Use a whole number from 0 to {RETRY_LIMIT}: "
              f"0 means 'do not retry'.{RESET}")
    elif flag == "--retry-delay":
        print(f"{RED_BOLD}🌊 Use a duration in seconds, up to "
              f"{RETRY_DELAY_LIMIT}: 2, 5s, 1min.{RESET}")
    elif flag == "--interface":
        print(f"{RED_BOLD}🌊 Use an interface or source address, "
              f"e.g. en0, utun3, 192.168.1.10.{RESET}")
    elif flag == "--resolve":
        print(f"{RED_BOLD}🌊 Use curl's form host:port:addr, "
              f"e.g. mirror.example.cn:443:203.0.113.10{RESET}")
        print(f"{RED_BOLD}🌊 Repeat the flag for several hosts; IPv6 addresses "
              f"go in brackets: host:443:[::1].{RESET}")
    elif flag in ("--ciphers", "--tls13-ciphers"):
        print(f"{RED_BOLD}🌊 Use an OpenSSL cipher list, "
              f"e.g. ECDHE-RSA-AES128-GCM-SHA256:ECDHE-RSA-AES256-GCM-SHA384.{RESET}")
    else:
        print(f"{RED_BOLD}🌊 Use a number of seconds or a suffix like "
              f"40s, 1min, 1min20s, 2h.{RESET}")
    sys.exit(1)


# -------------------- 位置参数（包名列表） --------------------

# 中文输入法下 `，` 与 `、` 几乎一定会出现。它们既不是分隔符、也进不了包名白名单，
# 放过去只会得到「找不到包 jq，yq」这种看不出毛病的报错。
FULLWIDTH_COMMAS = (
    "\uff0c",   # U+FF0C FULLWIDTH COMMA（中文、日文输入法的默认逗号）
    "\u3001",   # U+3001 IDEOGRAPHIC COMMA（日文的顿号）
    "\ufe50",   # U+FE50 SMALL COMMA
    "\uff64",   # U+FF64 HALFWIDTH IDEOGRAPHIC COMMA
)


def reject_fullwidth_comma(input_string):
    """输入里出现全角逗号就停下，并把正确的写法直接给出来。

    位置在解析包名之前：让它变成一个「一眼能改」的错误，而不是一个找不到包的谜。
    """
    for mark in FULLWIDTH_COMMAS:
        if mark not in input_string:
            continue
        fixed = input_string.replace(mark, ",")
        print(f"{RED_BOLD}🌊 Error: that is a full-width comma '{mark}' "
              f"(U+{ord(mark):04X}), not a separator.{RESET}")
        print(f"{RED_BOLD}🌊 Use the ASCII comma ',' (U+002C) between packages.{RESET}")
        print(f"{RED_BOLD}🌊 Try: {fixed}{RESET}")
        sys.exit(1)


def split_operands(tokens):
    """把位置参数按逗号切成条目：去过空、去重，保留输入顺序。

    `a, b` 与 `a,b` 在 shell 里是不同的 argv 形态（两个词 vs 一个词），两种都认。
    """
    out = []
    for token in tokens:
        for part in token.split(","):
            part = part.strip()
            if part and part not in out:
                out.append(part)
    return out


# -------------------- 竖列排版 --------------------

# `wave list` 与 `wave linkquery` 都要把若干短条目排成竖列。规则只有一份：
# 列优先（自上而下填满一列再换下一列，与 `brew list`、`ls` 一致），行尾不补空格。
#
# 🌊 在终端占两列宽，但 len("🌊 ") 是 2 —— 宽度计算按 3 列算，别用 len()。

def terminal_width(fallback=80):
    """当前终端宽度（列）。非 tty 时 shutil 先看 COLUMNS，再回落到 fallback。"""
    return shutil.get_terminal_size((fallback, 24)).columns


def list_columns(entries, columns=2, gap=4):
    """把条目排成竖列，返回按行切好的字符串（不含行首的 🌊）。"""
    if not entries:
        return []
    columns = max(1, columns)
    rows = -(-len(entries) // columns)
    grid = [entries[index * rows:(index + 1) * rows] for index in range(columns)]
    widths = [max((len(cell) for cell in column), default=0) for column in grid]

    lines = []
    for row in range(rows):
        cells = [column[row] if row < len(column) else None for column in grid]
        parts = []
        for index, cell in enumerate(cells):
            if cell is None:
                continue
            # 只有后面还有内容才补宽，否则就是行尾空格。
            if all(later is None for later in cells[index + 1:]):
                parts.append(cell)
            else:
                parts.append(cell.ljust(widths[index] + gap))
        lines.append("".join(parts).rstrip())
    return lines


def columns_that_fit(entries, gap=4, maximum=2, prefix_width=0, fallback=80):
    """这个终端宽度下最多能排几列：按最宽的条目算，装不下就减一列。"""
    if not entries:
        return 1
    widest = max(len(entry) for entry in entries)
    available = terminal_width(fallback)
    fit = 1
    for count in range(2, maximum + 1):
        needed = prefix_width + count * widest + (count - 1) * gap
        if needed > available:
            break
        fit = count
    return fit


def fit_columns(entries, gap=4, maximum=2, prefix_width=0, fallback=80):
    """按终端宽度自动选列数后排好。窄终端退回一列，宽终端才并排。"""
    columns = columns_that_fit(entries, gap=gap, maximum=maximum,
                               prefix_width=prefix_width, fallback=fallback)
    return list_columns(entries, columns=columns, gap=gap)


# -------------------- 副作用 --------------------

def apply_proxy(options):
    """把 -x / --proxy 落进进程环境。返回写进去的值；没写则返回空字符串。

    刻意做成「全局」：命令行上写了 --proxy，这条命令就不该有任何请求绕过它 ——
    漏掉的那一处会以「Cannot fetch @common file」这种和代理毫无关系的面貌出现。
    """
    if not options.proxy:
        return ""
    for name in PROXY_ENV_VARS:
        os.environ[name] = options.proxy
    return options.proxy
