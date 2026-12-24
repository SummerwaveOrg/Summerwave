#!/usr/bin/env python3

# domains.py
# MacWave 4.0 起，所有对外地址都由环境变量决定，代码里不再出现字面量。
#
# 为什么：以前每个软件包只有一条指向上游的 URL，下载压力与可用性都押在别人的
# 服务器上。MacWave 4.0 把这些内容搬到自己管理的仓库（Bottle / Deps），于是「从哪儿取」
# 变成一件需要能整体替换的事 —— 换镜像、换存储后端、换 CDN 都只改环境变量。
#
#   | 变量                          | 含义                                     |
#   | SUMMERWAVE_API_DOMAIN            | 索引（软件包与依赖的元数据）              |
#   | SUMMERWAVE_BOTTLE_DOMAIN         | 预编译二进制包（Bottle）                  |
#   | SUMMERWAVE_DEPS_DOMAIN           | 依赖的二进制包                            |
#   | SUMMERWAVE_CORE_DOMAIN           | Summerwave 自身文件                          |
#   | SUMMERWAVE_PYTHON_DOMAIN         | 独立 CPython 解释器                       |
#   | SUMMERWAVE_RUNTIME_DOMAIN        | 内置运行时（自带 curl 等，不是软件包）    |
#   | SUMMERWAVE_SELFUPDATE_DOMAIN     | 自更新信息（版本号、文件清单、迁移脚本）   |
#
# 名字与默认值**不在这里**，在 config/envvar.py —— 那是唯一一处。
# 默认值仍是 MacWave 3.x 在用的地址，所以一个都不设时行为与 MacWave 3.x 完全一致。

import json
import sys
from urllib.parse import quote

import curl as curl_tool
import steplog


# -------------------- 颜色定义 --------------------

RED_BOLD = '\033[1;31m'
RESET = '\033[0m'


# -------------------- 变量与默认值 --------------------
#
# 名单、默认值与说明都在 config/envvar.py（那里的注释讲了为什么只有一处）。
# 本文件只剩两件事：校验（协议、回环、危险字符）与拼 URL。
# shell 侧的三份副本由 scripts/check_domain_defaults.py 比对。

import envvar
import platforminfo

# 允许的协议：https 是常态；file 给离线安装与测试用；http 只接受回环地址
ALLOWED_SCHEMES = ("https", "file")
LOOPBACK_HOSTS = ("127.0.0.1", "localhost", "::1", "[::1]")

# 临时改用官方默认地址的数据源。镜像上没有用户要的软件包、且用户同意试试
# 官方源时，由 pkginstaller.confirm_official_source 写入；调用方负责在结束时
# 用 official_snapshot() / restore_official() 恢复原状。
_FORCED_OFFICIAL = set()


# -------------------- 校验 --------------------

def _fail(kind, message):
    # 这里的消息会进终端与工单，凭据必须脱敏 —— 原值只在 redact_url 之后才打印
    print(f"{RED_BOLD}🌊 Error: {envvar.name(kind)}: {redact_url(message)}{RESET}")
    print(f"{RED_BOLD}🌊 It should look like https://mirror.example.com/macwave "
          f"({envvar.description(kind)}).{RESET}")
    sys.exit(1)


def _validate(kind, value):
    # 这些值会被拼进 URL、写进错误信息，也可能被 shell 脚本当参数用，
    # 所以宁可拒绝得早一点：空白、控制字符、引号、$ 与反引号一律不收。
    for bad in (' ', '\t', '\n', '\r', '"', "'", '`', '$', '\\'):
        if bad in value:
            _fail(kind, f"contains a {bad!r} character: {value!r}")

    scheme, separator, rest = value.partition("://")
    if not separator or not rest:
        _fail(kind, f"missing a scheme: {value!r}")

    scheme = scheme.lower()
    if scheme in ALLOWED_SCHEMES:
        return value

    # 明文 http 只给本机镜像（测试、离线环境）；远处的镜像必须走 https。
    # 先剥掉 user:pass@ 再看主机 —— 否则带凭据时 split(":")[0] 拿到的是用户名。
    # 用 rpartition：没有 @ 时第三段才是原串（partition 会给空串）。
    if scheme == "http":
        authority = rest.rpartition("@")[2]
        host = authority.split("/")[0].split(":")[0]
        if host in LOOPBACK_HOSTS:
            return value
        _fail(kind, f"plain HTTP is only allowed for loopback mirrors: {value!r}")

    _fail(kind, f"unsupported scheme {scheme!r}")


def domain(kind):
    # 解析一个域名：环境变量优先，其次是 DEFAULTS；两处都为空时返回 ""，
    # 由调用方按「该内容还没有搬过来」处理（例如继续读索引里的 url 字段）。
    if kind not in envvar.DOMAINS:
        raise KeyError(kind)

    if kind in _FORCED_OFFICIAL:
        value = envvar.default(kind).rstrip("/")
        return _validate(kind, value) if value else ""

    value = envvar.raw(kind)
    if not value:
        value = envvar.default(kind)
    if not value:
        return ""

    # 末尾斜杠一律去掉，拼路径时不用再关心有没有写
    value = value.rstrip("/")
    return _validate(kind, value)


def is_custom(kind):
    # 用户是否显式设了这个变量。镜像站与默认站的能力不一定相同（见 index_list_url）。
    # 强制官方源时按「没配镜像」对待：官方站没有镜像那份 versions 清单，
    # 列版本要回到 GitHub contents API。
    if kind in _FORCED_OFFICIAL:
        return False
    return bool(envvar.raw(kind))


def force_official(*kinds):
    """临时改用内置的官方默认地址（所有数据源，或只改 listed 的几个）。"""
    _FORCED_OFFICIAL.update(kinds or envvar.kinds())


def official_snapshot():
    """当前强制官方源的状态，交给 restore_official 恢复。"""
    return frozenset(_FORCED_OFFICIAL)


def restore_official(snapshot=frozenset()):
    """恢复到 force_official 之前的状态。"""
    _FORCED_OFFICIAL.clear()
    _FORCED_OFFICIAL.update(snapshot)


def official_domain(kind):
    # 内置默认值，也就是「官方源」。回退路径只在配了镜像时才有意义：默认源就是它
    # 自己，再回退一次只会把同一个 404 再打一遍。
    return envvar.default(kind).rstrip("/")


def is_official(kind):
    # 当前生效的是不是官方源（没有配镜像）。配了镜像但地址恰好等于默认值时也算。
    return domain(kind) == official_domain(kind)


# -------------------- 各域名 --------------------

def api_domain():
    return domain("api")


def bottle_domain():
    return domain("bottle")


def deps_domain():
    return domain("deps")


def core_domain():
    return domain("core")


def runtime_domain():
    return domain("runtime")


# -------------------- 索引 --------------------

def index_list_url(package_name=None):
    # 「列出版本 / 列出软件包」这件事目前走 GitHub 的 contents API，它属于
    # api.github.com，与索引本身的地址不是一台机器，镜像站无法等价提供。
    #
    # 所以：设了 SUMMERWAVE_API_DOMAIN（也就是在用镜像）时，要求镜像自己提供一份清单——
    #   <api>/versions              → 一行一个包名
    #   <api>/<包名>/versions        → 一行一个版本号
    # 0.1.0 起索引是**单一命名空间放在仓库根**：包与依赖不分开，平台与架构编进记录名
    # （_<名>@<版本>.<os>-<arch>）。
    # 没设时仍用 GitHub API，行为与 MacWave 3.x 一致。
    # MacWave 4.0 的索引协议定稿后，这里改成只读镜像那一份。
    # 索引是单一命名空间、就在仓库根：列软件包读 <api>/versions，列版本读 <api>/<名>/versions
    suffix = f"/{package_name}" if package_name else ""

    if is_custom("api"):
        url = f"{api_domain()}{suffix}/versions"
        steplog.detail(f"listing source: mirror-provided {redact_url(url)}")
        return url

    # ref=HEAD 而不是 ref=main：HEAD 解析为默认分支，改默认分支名不必回来改这里。
    # 返回的是 contents API 的 JSON 数组，与镜像那份纯文本由 listing_names 统一。
    url = f"https://api.github.com/repos/SummerwaveOrg/SeaLane/contents{suffix}?ref=HEAD"
    steplog.detail("listing source: GitHub API (SUMMERWAVE_API_DOMAIN not set)")
    return url


def catalog_url():
    # 整棵索引的**单文件**投影（scripts/build_catalog.py 生成）。默认的 api 域名是
    # raw.githubusercontent.com 的索引仓库，它本来就能直接发文件，所以不设镜像也取得到；
    # 设了镜像就是镜像根下的同名文件。
    return f"{api_domain()}/catalog.json"


def catalog_sha256_url():
    # 同一次生成写出的校验文件，内容形如 `<64 位十六进制>  catalog.json`。
    # 只防传输损坏（半个文件、代理插了一行错误页），不做信任判断。
    return f"{api_domain()}/catalog.sha256"


def listing_names(text, dirs_only=False):
    # 上面两种来源的返回形式不同：GitHub API 是 JSON 数组，镜像是纯文本一行一条。
    # 统一成「名字列表」，具体怎么解读（去掉 @common、取 @ 后面当版本号）交给调用方。
    # dirs_only 只对 JSON 有意义：列软件包时要的是目录，列版本时那些是文件。
    text = (text or "").strip()
    if not text:
        return []

    if text.startswith("["):
        try:
            entries = json.loads(text)
        except ValueError:
            return []
        names = []
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            if dirs_only and entry.get("type") != "dir":
                continue
            names.append(entry.get("name", ""))
        return names

    return [line.strip() for line in text.splitlines() if line.strip()]


# -------------------- 二进制包（Bottle / Deps） --------------------
#
# MacWave 4.0 的二进制不再取自上游，而是取自我们自己的存储。存储形态的选择标准只有一条：
# **国内镜像站要能用 rsync + nginx 原样提供**（清华 / 中科大 / 阿里镜像的都是普通文件树），
# 这是「国内连 GitHub 慢」的唯一实际解法。
#
# 所以地址形状被刻意设计成「域名之后是一条纯文件路径」：
#
#   <域名>/<包名>/<包名>@<版本>.<架构><扩展名>
#
# 默认域名指向 GitHub Releases，它的下载路径恰好也是 /<tag>/<资产>：
#
#   默认：https://github.com/SummerwaveOrg/Bottle/releases/download/jq/jq%401.7.1.arm64
#   镜像：https://mirror.example.cn/Summerwave/bottle/jq/jq%401.7.1.arm64
#                                  ↑ 域名之后完全相同
#
# 于是换镜像只是换一个环境变量，镜像站不需要理解任何协议。
# 镜像路径里的 Summerwave/ 是为了让镜像域名能被多个产品共用（LinuxWave 将来用
# /LinuxWave），所以它不是固定前缀，而是环境变量值的一部分。
#
# 为什么用 Releases 而不是仓库里的文件：git 有 100 MiB 单文件硬限，而 ollama 已有
# 172.9 MB 的产物；Releases 单文件上限 2 GiB，且官方明确不限制总量与下载带宽。
#
# 0.1.0 起**统一重打包**（`scripts/prepare_bottle.py`）：服务端把引用改成 @loader_path、
# 布局摆成运行时那棵 Shore/，所以
#   · 记录的 sha256 是**我们自己算的**，不是上游那个（上游 sha256 只用于取件时确认
#     上游没被换，见 Builds 的 census）；
#   · 压缩格式统一成 .tar.bz2（`repack()` 只出 bz2），扩展名不再来自上游文件名；
#   · 因此也不能直接拿官方 SHA256 当校验值 —— MacWave 4.x 那句「原样搬运」已经作废。
#
# 架构必须写进文件名：arm64 与 amd64 是两条同名同版本的索引记录，去掉架构就会撞名。

# 多段扩展名要先试，否则 `.tar.gz` 会被当成 `.gz`
ARCHIVE_SUFFIXES = (".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.z",
                    ".tgz", ".tbz2", ".txz", ".zip", ".tar", ".gz", ".bz2", ".xz",
                    ".conda", ".pkg", ".dmg")


def require_domain(kind):
    # 二进制没有「上游」可回落了，域名缺失就只能报错，并且说清怎么设。
    value = domain(kind)
    if not value:
        print(f"{RED_BOLD}🌊 Error: {envvar.name(kind)} is not set.{RESET}")
        print(f"{RED_BOLD}🌊 Summerwave downloads {envvar.description(kind)} from its own mirror; "
              f"set {envvar.name(kind)} to that address.{RESET}")
        sys.exit(1)
    return value


# 重打包（scripts/prepare_bottle.py）恒出 `.tar.bz2`，上游本来是 xz 还是 zip
# 都不影响落盘名。客户端与索引生成器都必须按重打后的扩展名算，否则上游是
# `.tar.xz` 的包（如 7zz 的 mac 产物）会拼出一个镜像里不存在的文件名。
REPACKED_SUFFIXES = (".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.z",
                     ".tgz", ".tbz2", ".txz", ".zip", ".tar", ".conda")


def payload_suffix(upstream_filename):
    # 上游文件名 → 产物扩展名。归档一律 `.tar.bz2`；裸可执行文件没有扩展名，
    # 返回空串（这是合法情况，不是缺陷）。
    lowered = upstream_filename.lower()
    for suffix in REPACKED_SUFFIXES:
        if lowered.endswith(suffix):
            return ".tar.bz2"
    for suffix in ARCHIVE_SUFFIXES:
        if lowered.endswith(suffix):
            return upstream_filename[len(upstream_filename) - len(suffix):]
    return ""


def payload_filename(name, version, arch, upstream_filename, os_name=None):
    # <包名>@<版本>.<os>-<arch><扩展名>，例如 jq@1.8.2.macos-arm64.tar.gz。
    # 标签与索引记录名同源（config/platforminfo.bottle_tag），一个平台一份产物。
    # 落盘也用它，因为 unarchive.sh 靠扩展名选解压器。
    #
    # os_name 只给「为另一个平台造产物名」的工具用（scripts/prepare_bottle.py
    # 的 --os），客户端永远不传 —— 它只取自己那一个平台的产物。
    return (f"{name}@{version}.{platforminfo.bottle_tag(arch, os_name=os_name)}"
            f"{payload_suffix(upstream_filename)}")


def payload_url(kind, name, filename):
    # 域名之后只有 <包名>/<文件名>，好让静态镜像原样复制这棵树。
    # 文件名里的 @ 与 + 必须编码（GitHub 给的规范地址就是 %40 / %2B），
    # nginx 会把 %40 解码回 @ 去找文件，所以禁态镜像无需任何特殊处理。
    return f"{require_domain(kind)}/{name}/{quote(filename)}"


def _fallback_url_allowed(url):
    """回退地址能不能用。与 _validate 同一条规矩：https，或回环上的 http。"""
    scheme, separator, rest = url.partition("://")
    if not separator or not rest:
        return False
    scheme = scheme.lower()
    if scheme == "https":
        return True
    if scheme != "http":
        return False
    authority = rest.rpartition("@")[2]
    host = authority.split("/")[0].split(":")[0]
    return host in LOOPBACK_HOSTS


def resolve_payload(kind, name, version, arch, upstream_filename, upstream_url=""):
    # 唯一决定「从哪儿取、文件叫什么」的地方，软件包与依赖共用。
    #
    # **默认只从我们自己的存储取**：索引记录里的 `url` 不参与正常安装 —— 它留着是
    # 给人和审计看的上游线索。唯一读它的地方是「镜像上没有这个产物」时的回退，
    # 而且必须经用户明确同意（见 pkg/pkginstaller.confirm_upstream_fallback）。
    #
    # 为什么回退要单独放行：我们统一重打包过，**上游字节与索引里的 sha256 不是同一份**，
    # 所以回退路径上无法做完整性校验。让它默认关闭、每次都要人点头，
    # 才不会变成一条悄悄绕开校验的路（MacWave 3.x 的 --install-from-source 就是那么没的）。
    if not upstream_filename:
        print(f"{RED_BOLD}🌊 Error: No file field for {name}@{version}.{RESET}")
        print(f"{RED_BOLD}🌊 The index must name the upstream file so we can tell zip from "
              f"tar.gz from a bare executable, and keep the extension for the unpacker.{RESET}")
        print(f"{RED_BOLD}🌊 This is a data defect; please report it to the administrator.{RESET}")
        sys.exit(1)

    filename = payload_filename(name, version, arch, upstream_filename)
    upstream = (upstream_url or "").strip()
    # 回退路上已经没有校验和，所以地址本身不能再降级：只认 https，
    # 回环 http 只为离线测试与本地演练保留（与本文件 _validate 同一条规则）。
    if upstream and not _fallback_url_allowed(upstream):
        upstream = ""
    return {"transport": "https",
            "url": payload_url(kind, name, filename),
            "filename": filename,
            "upstream": upstream,
            # 配了镜像、且索引里有 https 上游地址，才谈得上「镜像没有就回官方源」
            "can_fall_back": bool(upstream) and not is_official(kind)}


# -------------------- 自更新 --------------------
#
# 0.1.0 起「该装哪一版」不再来自 Selfupdate 仓库，而是**发布 tag 本身**：
# tag 里带版本号与 UTC 构建时刻（`v<版本>@YYYY-MM-DDTHHMMZ`），见 docs/CONVENTIONS.md。
# 所以只需要两样东西：正式版的最新发布、以及预览渠道的发布列表。
#
# 用 releases 接口而不是 tags 接口：`/releases/latest` 会替我们把「预发布」排除掉，
# 语义正好等于「正式渠道的最新版」，不用客户端自己筛。
RELEASE_REPO = "SummerwaveOrg/Summerwave"


def release_api_base():
    """发布接口的根。默认真连 GitHub；换成假站点即可离线测试整条自更新。"""
    return domain("release") or f"https://api.github.com/repos/{RELEASE_REPO}"


def is_github_release():
    """发布接口是不是 GitHub 官方那台。

    GitHub 的资源挂在 `/releases/…` 下面（那是它的 API 形状），而**镜像的域名根
    就是「发布数据」的根** —— 不该逼着镜像去模仿一层它没有的目录。所以路径前缀
    按域名决定：
        GitHub  <url>/releases/latest、<url>/releases/tags/<tag>…
        镜像    <url>/latest、<url>/tags/<tag>…
    """
    return release_api_base().startswith("https://api.github.com/")


def release_path(*parts):
    """拼发布数据的相对路径；GitHub 多一层 `releases/`，镜像不需要。"""
    tail = "/".join(str(part).strip("/") for part in parts if str(part).strip("/"))
    return f"{release_api_base()}/{'releases/' if is_github_release() else ''}{tail}"


def release_latest_url():
    """正式渠道的最新发布（GitHub 会跳过 prerelease 与 draft）。"""
    return release_path("latest")


def release_list_url(per_page=30):
    """最近若干发布；预览渠道要在这份列表里挑最新的预发布。

    GitHub 用 `?per_page=`；镜像给的是静态文件，约定为 `list/<N>`（N 是页大小），
    省得静态站去解析查询串。
    """
    if is_github_release():
        return f"{release_api_base()}/releases?per_page={per_page}"
    return release_path("list", per_page)


# -------------------- 自带解释器 --------------------
#
# 这里**没有**域名：便携 CPython 的版本、文件名、sha256 与 Release asset id 全部由
# scripts/build_installer.py 在打包时注入 install.sh（数据源是
# config/portable_python.toml），运行时只对 api.github.com 发一次请求。
#
# 以前这里有三个 URL 拼装函数（pythondata/latest.toml、python_url.toml、<文件名>），
# 走 raw.githubusercontent.com —— 那个域名在校园网与家宽上十次有三次连不上，
# 而这里是一次 25–35 MB 的下载，挂掉就等于整套依赖退回系统 site-packages。


# -------------------- 极简 TOML 读取 --------------------
#
# 客户端只读两种固定形状的 toml，所以不引入第三方解析器：
#   - 平铺的 key = "value"（latest.toml）
#   - 带 [section] 的分组（python_url.toml）
# 只支持字符串值与分组，遇到别的形式直接报错 —— 静默忽略会让人以为配置生效了。

def parse_simple_toml(text):
    values = {}
    section = ""

    for raw_line in (text or "").splitlines():
        line = raw_line.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1].strip()
            continue
        key, separator, value = line.partition("=")
        if not separator:
            continue
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        values[f"{section}.{key}" if section else key] = value

    return values


def _has_userinfo(url):
    # URL 的 host 段里有没有 user:pass@。只看第一段：path 里的 @ 是合法文件名
    # （jq@1.7.1.arm64），不能当成凭据。
    scheme, separator, rest = url.partition("://")
    if not separator:
        return False
    return "@" in rest.split("/")[0]


def redact_url(url):
    # https://user:pass@host/path → https://user:***@host/path
    # 报错与日志一律用它拼字符串：这些输出会被贴进 issue 或群里求助。
    #
    # 只在 authority（host）段里找 @：path 里的 @ 是合法文件名（jq@1.7.1.arm64），
    # 拿整条 URL 去找最后一个 @ 会把包名当成密码位置，把地址改坏。
    scheme, separator, rest = url.partition("://")
    if not separator:
        return url

    authority, slash, path = rest.partition("/")
    if "@" not in authority:
        return url

    userinfo, _at, host = authority.rpartition("@")
    user, colon, _password = userinfo.partition(":")
    masked = f"{user}:***" if colon else "***"
    return f"{scheme}://{masked}@{host}{slash}{path}"


def fetch_text(url, timeout=30):
    # 优先标准库；本地 Python 缺根证书（macOS 常见）时改走 curl。
    #
    # 带凭据的 URL 例外：urllib 不会把 user:pass@ 当成认证信息，而是把它整个当主机名，
    # 于是必然抛一次 DNS 失败才轮到 curl。取版本数据、取更新脚本都走这里，
    # 每次都白等一轮就没必要了，直接交给 curl。
    import tls
    import subprocess
    import urllib.error
    import urllib.request

    if not _has_userinfo(url):
        try:
            request = urllib.request.Request(
                url, headers={"User-Agent": tls.user_agent()})
            with urllib.request.urlopen(request, timeout=timeout,
                                        **tls.urlopen_kwargs()) as response:
                return response.read().decode()
        except (urllib.error.URLError, UnicodeDecodeError, OSError):
            pass

    result = subprocess.run([curl_tool.path(), "-fsSL", "--max-time", str(max(1, int(timeout))),
                             "--retry", "2", "--retry-delay", "2", "--retry-connrefused",
                             "--user-agent", tls.user_agent(),
                             *tls.curl_flags(), url],
                            capture_output=True, text=True)
    if result.returncode != 0:
        return None
    return result.stdout




if __name__ == "__main__":
    print("🌊 This module is not meant to be run directly.")
    print("🌊 It is used internally by the other Summerwave modules.")
    sys.exit(1)
