#!/usr/bin/env python3

# flags.py
# argv 的拆解规则，以及 Summerwave 认得的全部旗标。
#
# 两件事，性质不同，别混：
#
#   1. **拆解**（本文件下半部分）：`--name=value` 怎么归一化、`-abc` 怎么拆开、
#      短旗标簇里怎么拿掉某个字母、单独的 `-` 是不是终止符。这些是**纯函数**，
#      不打印、不退出、不读配置 —— 谁都可以调，规则只有一份。
#      在它之前，同一套规则至少写过四遍：pkginstaller.parse_flags 词法循环、
#      cli/silent.strip、upgrader.split_input、latest.split_arguments，
#      以及 pkginfohelper 里那句 `word.partition("=")[0]`。四份实现的差异只有
#      「谁的词法更全」，于是 `-sX` 在一处能拆、另一处要另写一遍才认。
#
#   2. **清单**（本文件上半部分）：Summerwave 认得的旗标全集 ——
#      **只用于诊断，不用于校验**。校验仍然在各命令自己的白名单里
#      （pkginstaller.ALLOWED_FLAGS 等），那份才是权威。这里是给「命令名写错」
#      那种场合用的：那时一条命令的白名单都还没被选中，唯一能回答
#      「--unkown-flag 到底是不是 Summerwave 的旗标」的就是全体并集。
#
#   用户：wave update jq --unkown-flag
#   期望：既说 update 不是命令，也说 --unkown-flag 不是旗标
#
# 为什么不把各模块的白名单 import 进来做并集：那会把 link/uninstall 之类的运行期
# 依赖拖进启动路径（它们要 load_prefix()），一个打错的命令不该为此
# 付出代价。代价是这份清单可能与真白名单走散，所以
# test/cli/flags_test.bash 会逐项比对，少一项就红。

# 「不动不带版本号的链接」的两种写法。规范写法是 --no-link；--unlink 是 MacWave 4.0 的旧名，
# 仍然接受（脚本里可能写着），但**帮助、报错、建议只说 --no-link** ——
# 一条命令同时有 link/unlink，再让旗标叫 --unlink，读起来像是「顺便卸载点什么」。
NO_LINK = ("--no-link", "--unlink")
NO_LINK_CANONICAL = NO_LINK[0]

# 旧写法 → 规范写法。报错与建议里一律换成规范写法，避免教人写旧名。
ALIASES = {NO_LINK[1]: NO_LINK_CANONICAL}

# 任何命令都接受（与 cli/help.py 的 Global Flags 一节对应）
GLOBAL = {
    "-v", "--verbose",
    "-C", "--continue",
    "--skip-ssl",
    "--limit-rate",
    "-x", "--proxy",
    "--max-time",
    "--connect-timeout",
    "--content-time",
    "--http-version",
    "--proto",
    "--proto-redir",
    "--proto-default",
    "--tls-version",
    "--tls-max",
    "--ver",
    # 下载行为（重试策略与网络路径）。requests 表达不了这几项，给了就走 curl。
    "-4", "-6",
    "--retry",
    "--retry-delay",
    "--interface",
    "--resolve",
    "--ciphers",
    "--tls13-ciphers",
    # 注意没有 --help / --version：那两条在分发之前就被拦下，
    # 不算「某条命令接受的旗标」，但仍然是合法输入，所以在 ALL 里单独补。
    # 也没有 -s / -S：它们不是「任何命令都接受」，见下面的 silent 一组。
}

# 能静默的命令。**必须按命令列，不能放进 GLOBAL** —— GLOBAL 的意思是「谁都用」，
# 而 `wave list -s` 是要被拒绝的（list 存在的目的就是打印，给它 -s 等于把命令废掉）。
# 列在这里的唯一用处是让 describe("-s") 答得出「只适用于哪几条命令」，
# cli/args.py 在分发前就用这句话报错。名单以 cli/silent.py 的 SILENT_COMMANDS 为准，
# test/cli/flags_test.bash 逐项比对，走散就红。
silent = {"-s", "--silent", "-S", "--show-error"}

# 单条命令独有的
# -y/--yes：三处询问（min_os / --skip-ssl / -X 删旧版本）统一按「同意」处理，
# 不提问。语义只有一处解释，在 cli/consent.py。只给会提问的那几条命令 ——
# 其余命令没有询问可跳过，写上去是不存在的承诺。
yes = {"-y", "--yes"}

# --no：与 --yes 相反 —— 所有询问都答「不」，不再问人。给脚本与 CI 用：
# 既让「一定不许降级」可表达，也让「没有人在场」不必靠退出码去猜。
# **只给长写法**：短字母留给以后要加的旗标，两个字母的开关不值得占一个位置。
no = {"--no"}

# -F/--force：索引声明的最低系统版本高于本机时，跳过询问直接装。upgrade 复用
# install 那份白名单，所以两组都要列，describe() 才能把用错命令指到正确的地方。
#
# --raw：install / upgrade 上是「机器可读的输出」（无 🌊、无颜色、井号进度条，
# 由 cli/silent.py 接管）；info / mirror 上另有含义（原样打印 / 只打值），
# 各自由自己的模块解析。同一个名字出现在两组里不是笔误，是同一个旗标在不同命令
# 下做不同的事 —— 就像 -a 在 upgrade 与 link 上都是「所有」。
install = {"-F", "--force", "--raw", "--json-progress"} | set(NO_LINK) | silent | yes | no
# -a/--all：这个包的全部版本。与显式版本互斥，uninstaller 里会拒绝混用。
uninstall = set(NO_LINK) | {"-a", "--all", "-F", "--force"} | silent
upgrade = {"-X", "--remove-old-version", "--remove-old-versions", "--rov",
           "-a", "--all", "-F", "--force", "--raw", "--json-progress"} | silent | yes | no
link = {"-a", "--all"} | silent
unlink = {"-a", "--all"} | silent
# relink 没有自己的旗标：它只补缺，不重指、不删。
relink = set(silent)
# linkquery 的 --raw 是「完整链接表」：一行一个 名字@版本，无 🌊、不分列
linkquery = {"-a", "--all", "--raw"}
# selfupdate 的专属旗标是 --dry-run（演练完整流程）与 --check（只问有没有新版）。
# 时长走 GLOBAL 的 --max-time；但它是能静默的六条之一，缺了 silent 这一项
# describe("-s") 会把 selfupdate 漏掉。
selfupdate = {"--dry-run", "--check", "--json"} | silent
# 只有 -a/--all 是 latest 独有的；--json/--yaml/--toml/--raw 属于 info。
# 这两组混在一起时，`wave install jq --json` 会被提示成「--json 也适用于 latest」，
# 而 latest 其实会直接拒绝 --json。
latest = {"--all", "-a"}
info = {"--json", "--yaml", "--toml", "--raw"}
mirror = {"--show-password", "--hide-user", "--only-set", "--raw"}
# prefix 的 --raw 是「只打值」，与 mirror 同义；它不接 -s/--silent（见 lib/prefix.py）。
# 安装根写死，--set 已删除。
prefix = {"--raw"}
# list 的 --raw 是「一行一个名字、无 🌊、不对齐」（见 pkginfohelper.handle_list），
# 给脚本吃。它同样不接 -s：-s 会把列表本身也吞掉。
# --json 是给图形界面与脚本的结构化版本：一个对象，每个包带它的全部已装版本。
list = {"--raw", "--json"}
# status 只读本地安装树：--json 给图形界面，--raw 是一行一个 name@version。
status = {"--json", "--raw"}
# search 的 --all 不要求关键词（列出索引里的全部包）；--json 输出结构化结果。
# 与 latest 的 --all 无关：latest 没有 --json，search 没有版本比较语义。
search = {"--all", "--json"}
# manual 的 --color 只给手册上色；--zh 在 EARLY 里（它不参与分发）。
doctor = {"--raw", "--list-checks"}
manual = {"--color"}
changelog = {"--zh", "--en"}
# catalog 列整个索引（读本地快照）；--refresh 强制重下，--json 给图形界面。
catalog = {"--json", "--refresh"}
# index 是同一份快照的维护入口：status / refresh / clear 是位置参数，不是旗标。
index = {"--json"}
# version 的 --json 带 capabilities：图形界面据此判断对面这份 CLI 会不会某条命令。
# --raw 是与其它命令一致的那条规则：不带表情符号、不带颜色（`wave -V --raw` 同理）。
version_cmd = {"--json", "--raw"}
# reinstall 复用 install 的白名单（它最后就是调 install），只多一个 -a/--all
reinstall = {"-a", "--all", "-F", "--force", "--raw", "--json-progress"} | set(NO_LINK) | silent | yes | no

COMMAND_FLAGS = {
    "install": install,
    "reinstall": reinstall,
    "uninstall": uninstall,
    "upgrade": upgrade,
    "link": link,
    "unlink": unlink,
    "linkquery": linkquery,
    "relink": relink,
    "selfupdate": selfupdate,
    "latest": latest,
    "info": info,
    "mirror": mirror,
    "prefix": prefix,
    "catalog": catalog,
    "index": index,
    "version": version_cmd,
    "list": list,
    "status": status,
    "search": search,
    "doctor": doctor,
    "manual": manual,
    "changelog": changelog,
}

# 分发之前就处理掉的
# --zh 也在这里：它只改帮助文本用哪种语言（`wave -h --zh`），不参与命令分发，
# 更不该出现在任何命令的旗标白名单里。--help-all 同 -h/--help，只是展开被
# 简版帮助省略的高级网络旗标。
EARLY = {"-h", "--help", "--help-all", "-V", "--version", "--prefix", "--zh", "--en"}

ALL = GLOBAL | EARLY | set().union(*COMMAND_FLAGS.values())

# 「后面那个词是值」的全部写法。词法层靠它跳过值，否则
# `--proto -all,+https` 里的 `-all,+https` 会被拆成短旗标簇。
# `-x` 是唯一带值的短旗标，认 `-x URL` 与 `-x=URL`（不认紧贴的 `-xURL`）。
VALUE_FLAGS = {
    "-x",
    "--limit-rate", "--proxy", "--max-time", "--connect-timeout",
    "--content-time", "--http-version", "--proto", "--proto-redir",
    "--proto-default", "--tls-version", "--tls-max", "--ver",
    # 漏一个的后果很具体：`--resolve h:443:1.2.3.4` 里的值会被当成包名，
    # 于是报「unknown command」而不是「参数没问题」。
    "--retry", "--retry-delay", "--interface", "--resolve",
    "--ciphers", "--tls13-ciphers",
}


# 带值的短旗标。短簇的拆解遇到它时，它后面的字符都是它的值，不算旗标。
SHORT_VALUE_FLAGS = {flag for flag in VALUE_FLAGS if not flag.startswith("--")}


def flag_name(word):
    """旗标的名字：`--max-time=1min` → `--max-time`，其余原样返回。

    长旗标的值可以紧跟在 `=` 后面（也常常是空格写法，由调用方自己看下一个词）。
    短旗标一般不写 `=`；唯一带值的 `-x` 例外，`-x=URL` 也认。包名不以 `-` 开头，
    拿去问也只会原样回来。
    """
    return word.split("=", 1)[0]


def split(token):
    """把一个 argv 片段拆成旗标名列表。

        --name=value  → ["--name"]
        -abc          → ["-a", "-b", "-c"]
        其它          → []
    """
    if token.startswith("--"):
        return [flag_name(token)]
    if token.startswith("-") and len(token) > 1:
        found = []
        for ch in token[1:]:
            found.append(f"-{ch}")
            if f"-{ch}" in SHORT_VALUE_FLAGS:
                break
        return found
    return []


def takes_next_word(word, value_flags=()):
    """这个词是否要吃掉下一个词作为值。

    `--proxy URL` 是；`--proxy=URL` 不是（值已经写在同一个词里）。
    `-x URL` 与 `-vx URL`（x 在短簇末尾）是；`-x=URL` / `-xURL` 不是。
    """
    values = set(value_flags)
    if word.startswith("--"):
        return "=" not in word and word in values
    cluster = short_cluster(word)
    if not cluster:
        return False
    for index, letter in enumerate(cluster):
        if f"-{letter}" in values:
            return index == len(cluster) - 1
    return False


def tokens(words, value_flags=()):
    """把一段 argv 拆成旗标名列表；遇到单独的 `-` 就停。

    与 split() 的分工：split() 只看一个词，这里看整段。规则与
    pkginstaller.parse_flags 逐条对应 —— 单独一个 `-` 表示「后面的都不是旗标」
    （`wave install jq - --proxy x` 里那个 `--proxy` 是包名的一部分）。

    value_flags 里的旗标会无条件吃掉下一个词：`--proto -all,+https` 的值
    本身以 `-` 开头，不能把它当旗标拆。`--name=value` 是内联值，不跳；
    短旗标 `-x URL` 由 takes_next_word 判断（`-vx URL` 同样跳过）。
    """
    found = []
    values = set(value_flags)
    index = 0
    while index < len(words):
        word = words[index]
        index += 1
        if word == "-":
            break
        found.extend(split(word))
        if takes_next_word(word, values):
            index += 1
    return found


def short_cluster(word):
    """短旗标簇的字母部分：`-sX` → `"sX"`；`--skip-ssl` 与 `jq` 都返回 None。

    「单横线开头、长度大于 1」是唯一的判据。`--skip-ssl` 里也有 s 与 S，
    但它不是簇 —— 长旗标整体匹配，绝不按字母拆。
    """
    if word.startswith("-") and not word.startswith("--") and len(word) > 1:
        return word[1:]
    return None


def short_cluster_head(word):
    """短簇里在第一个带值短旗标之前的字母（不含该旗标）。

    `-x=URL` → `""`，`-vx=URL` → `"v"`，`-sX` → `"sX"`（`X` 不是带值短旗标）。
    没有带值短旗标时返回整个簇；不是短簇返回 None。
    """
    cluster = short_cluster(word)
    if cluster is None:
        return None
    for index, letter in enumerate(cluster):
        if f"-{letter}" in SHORT_VALUE_FLAGS:
            return cluster[:index]
    return cluster


def remove_short(word, letters):
    """从短旗标簇里拿掉若干字母，返回剩下的写法。

    三种结果，调用方要分清：

        None   没动过（不是簇，或簇里一个都没提到）—— 原样保留
        ""     簇被拿空了（`-s` 拿掉 s）—— 整个词消失
        "-Xv"  还剩别的字母 —— 用这个替换原词

    带值短旗标（`-x`）之后是它的值，不参与剥离：`-x=https://…` 里的 s 不是 `-s`，
    `-sx=https://…` 只剥掉 s 并保留 `-x=https://…`。

    为什么要单独一个函数：`-sX`、`-Xv`、`-CsX` 这类合并写法的处理散在
    silent.py 与 upgrader.py 两处，各自的循环都只认得自己那几个字母，
    于是「`-sX` 里 X 属于谁」两边要各判一遍。
    """
    cluster = short_cluster(word)
    if cluster is None:
        return None
    head = short_cluster_head(word)
    tail = cluster[len(head):]
    kept = head
    for letter in letters:
        kept = kept.replace(letter, "")
    if kept == head:
        return None
    if not kept and not tail:
        return ""
    return "-" + kept + tail


def owner_commands(flag):
    """这个旗标属于哪些命令。空列表 = 谁都不认。"""
    return sorted(cmd for cmd, table in COMMAND_FLAGS.items() if flag in table)


def describe(flag):
    """给「用错命令」的旗标一句准确的说明。

    `-X` 不是拼错，而是升级专属。一律说成「unknown flag」会把人送去查拼写，
    真正的原因（用错了命令）反而看不到。
    """
    if flag in ALIASES:
        return f"{flag} is the old name of {ALIASES[flag]}"
    owners = owner_commands(flag)
    if not owners:
        return None
    if len(owners) == 1:
        return f"{flag} only applies to wave {owners[0]}"
    listed = ", ".join(f"wave {cmd}" for cmd in owners)
    return f"{flag} only applies to {listed}"


def prefix_matches(flag, candidates=None):
    """`flag` 是某个长旗标的**真前缀**时，返回全部候选；否则空列表。

    为什么要有这个判断：`--pro` 看起来像 `--proxy` 的缩写，但不接受缩写的命令
    里它就是个未知旗标。只说 "illegal option --pro" 会让人以为拼错了，实际是
    少写了几个字母 —— 两种情况该给不同的指引（见 pkginstaller 的报错）。

    只对长旗标成立：短旗标（`-X`、`-sX`）从来不缩写，`-p` 不该匹配到 `-proxy`
    之类的东西。`--name=value` 里的值不算前缀的一部分。
    """
    if not flag.startswith("--") or len(flag) <= 2:
        return []
    pool = ALL if candidates is None else candidates
    return sorted(name for name in pool
                  if name.startswith(flag) and name != flag)


def unknown_flags(words):
    """words 里不属于任何命令的旗标，按出现顺序去重返回。"""
    seen = []
    for word in words:
        for flag in split(word):
            if flag not in ALL and flag not in seen:
                seen.append(flag)
    return seen
