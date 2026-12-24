#!/usr/bin/env python3

# selfupdate.py

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request


# -------------------- 颜色定义 --------------------

RED_BOLD = '\033[1;31m'
GREEN = '\033[32m'
YELLOW = '\033[33m'
RESET = '\033[0m'


# -------------------- 常量 --------------------

from configpaths import (installed_build, installed_channel, installed_version,
                         internal_state_dir, load_prefix)
import curl as curl_tool
import domains
import taginfo
import versioncompare
import tls

FETCH_TIMEOUT = 30

# >>> RSA public key (managed by scripts/embed_rsa_pub.py) >>>
RSA_PUBLIC_KEY = """-----BEGIN PUBLIC KEY-----
MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAjU1mGJPPTAhFrjXYtE65
xfDZtAaK8OM+uWJSTnXkLJuFWXMZsFtqVU78Hab/qYWGFbb4csY/9nDe3gChVWNe
z6gz+pevUmMBI53IaUlj/ifqHbMzINyTcVrass2D60+dzyFxwd0n58IFWsKEBq2m
tTO9o2aQWmJPHjK4mOmItXDpbjM8qcDnf6tOHBoPBJni07zE/v1b3eRuJt3m++J0
F1zKJN4PWdgyuwSQWxXHP3/zeT0oTFC25zR/4jdCI10MY9fYZk7R1u6bf65nW0dd
W/Bixk2Gn5rI1ddGn+FpLgilggVPRyF+PoLtsEDqGT2pWieEU+TrpHNWzPbYNTfj
CThk8UNi6xGfnYsok3MkS1QRG4F1JZ0hkoI2ChgefKam9xYIRcdnJ3i65/2ZUpAx
nIybx6s0ysMUITaqQOUCNBo009W9ivRuwD8Iae9t0Hwpv7Ou87fkBWvysYYRwF9l
yrQUrEHrNKHvFDhzyAHAFrSBjLATEQrNLZhwnkSjV447AgMBAAE=
-----END PUBLIC KEY-----"""
# <<< RSA public key <<<
UPDATE_TIMEOUT = 1800


# -------------------- 超时 --------------------

# 旗标名 → 传给 selfupdate.sh 的环境变量。原样传文本，让脚本自己再解析一次，
# 保证「命令行怎么写就怎么生效」，两边不会各算一套。
TIMEOUT_ENV = {
    "--max-time": "MACWAVE_MAX_TIME",
    "--connect-timeout": "MACWAVE_CONNECT_TIMEOUT",
    "--content-time": "MACWAVE_CONTENT_TIME",
}


def options_from(input_string):
    """公共旗标走唯一的解析入口（cli/common.py）。

    与 install 的差别只剩「拿了值怎么用」：这里把三档超时的**原始文本**原样交给
    selfupdate.sh（它才是真正发请求的一层），预算则留给本层取版本数据时用。
    --proxy 由 wave.py 在分发前写进环境变量，子脚本的 curl 直接继承。

    返回 common.Options。
    """
    import common
    return common.parse(input_string or "")


def curl_seconds(timeout):
    # curl 收小数，但 0 表示「不限」，所以至少给 1 秒
    return max(1, int(round(timeout)))


def curl_limit_args(budget):
    """把 Budget 翻成 curl 的旗标。

    curl 侧一一对应：握手是 --connect-timeout，总额是 --max-time；
    「连上了多久收不到数据算失败」没有同名旗标，用 --speed-limit 1 --speed-time N
    表达 —— 阈值压到 1 字节/秒，等价于「只要还在收数据就不算超时」。
    """
    return ["--max-time", str(curl_seconds(budget.total)),
            "--connect-timeout", str(curl_seconds(budget.connect)),
            "--speed-limit", "1", "--speed-time", str(curl_seconds(budget.content))]


# -------------------- 版本数据 --------------------

# 最近一次取数失败的原因（诊断用）：返回值是 None，而「为什么」正是要分诊的东西。
LAST_ERROR = ""


def fetch_text(url, budget, raws=()):
    # 优先用标准库；本地 Python 缺根证书（macOS 常见）时改走 curl。
    # 带凭据的 URL 直走 curl：urllib 不认 user:pass@，会把它当主机名，白失败一次。
    #
    # 但 urllib 只有一个 socket 超时（连接与每次读共用），分不出三档。所以**只要
    # 命令行里给了任意一档超时就走 curl** —— 只有它能把三档分别表达出来。
    # 没给任何一档时照旧优先标准库，默认行为与以前一致。
    global LAST_ERROR

    LAST_ERROR = ""
    # api.github.com 未认证只有 60 次/小时，CI 的 runner 共用出口 IP 很快就被限流
    # （表现为 `curl: (56) ... 403`，`wave selfupdate` 直接红）。有 token 就带上，
    # 与 pkg/pkginfohelper.py 的 github_api_headers 同一套规则：只给 api.github.com。
    token = ""
    if "api.github.com" in url:
        token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    auth = {"Authorization": f"Bearer {token}"} if token else {}
    if not raws and not domains._has_userinfo(url):
        try:
            request = urllib.request.Request(
                url, headers={"User-Agent": tls.user_agent(), **auth})
            with urllib.request.urlopen(request, timeout=budget.total,
                                        **tls.urlopen_kwargs()) as response:
                return response.read().decode()
        except (urllib.error.URLError, UnicodeDecodeError, OSError) as error:
            LAST_ERROR = str(error)

    header_args = []
    for key, value in auth.items():
        header_args += ["-H", f"{key}: {value}"]
    argv = [curl_tool.path(), '-fsSL', '--retry', '2', '--retry-delay', '2',
            '--retry-connrefused', *curl_limit_args(budget), *tls.curl_flags(),
            *header_args, url]
    result = subprocess.run(argv, capture_output=True, text=True)
    if result.returncode != 0:
        # curl 的 stderr 里带着真正的证书原因（"certificate has expired" 之类），
        # 比 urllib 那句 "CERTIFICATE_VERIFY_FAILED" 更好分诊；有就用它。
        LAST_ERROR = (result.stderr or "").strip() or LAST_ERROR
        return None
    return result.stdout


def release_candidate(channel, budget, raws=()):
    """从 GitHub 的发布里挑出「该装的那一版」，返回与原来 latest.toml 同形的 dict。

    正式渠道读 `/releases/latest`（GitHub 已经替我们跳过预发布）；
    预览渠道读发布列表，取最新的预发布 tag。tag 的解析只走 lib/taginfo.py 一处。
    """
    url = (domains.release_list_url() if channel == versioncompare.CHANNEL_PREVIEW
           else domains.release_latest_url())
    text = fetch_text(url, budget, raws)
    if text is None:
        return None, url

    try:
        payload = json.loads(text)
    except ValueError:
        return None, url
    releases = payload if isinstance(payload, list) else [payload]

    tags = []
    for item in releases:
        if not isinstance(item, dict):
            continue
        if item.get("draft"):
            continue
        tag = item.get("tag_name") or ""
        if channel != versioncompare.CHANNEL_PREVIEW and item.get("prerelease"):
            continue        # 正式渠道不认预发布
        tags.append(tag)

    picked = taginfo.pick_latest(tags, include_prerelease=(channel == versioncompare.CHANNEL_PREVIEW))
    if picked is None:
        return None, url
    tag, info = picked
    data = {
        "version": info.version,
        "build_number": info.stamp,     # 构建时刻即构建号（UTC，分钟精度）
        "tag": tag,
        "prerelease": info.is_prerelease,
    }
    data.update(_pointer_from_notes(tag, releases))
    return data, url


POINTER_KEYS = ("selfupdate", "selfupdate_reason")


def _pointer_from_notes(tag, releases):
    """发布说明里可以写 `selfupdate = "blocked"` 与 `selfupdate_reason = "..."`。

    旧渠道里这两个键在 latest.toml 里；换轨之后指针只有 GitHub 的发布本身，于是随
    发布说明走 —— 它对人可见、可复核，也不需要多一个签名文件。
    """
    for item in releases:
        if not isinstance(item, dict) or item.get("tag_name") != tag:
            continue
        found = {}
        for line in str(item.get("body") or "").splitlines():
            match = re.match(r"\s*(\w+)\s*=\s*\"?([^\"\n]*)\"?\s*$", line)
            if match and match.group(1) in POINTER_KEYS:
                found[match.group(1)] = match.group(2).strip()
        return found
    return {}


# 探针里的构建号字段名与已发布的 macwavedata/latest.toml 一致（`build_number`）。
# `build` 只作为读入时的兜底，不再写进任何文档或数据。
BUILD_KEYS = ("build_number", "build")


def data_build(data):
    """探针里的构建号；两个键都认，是为了不因为一次改名把已有数据读丢。"""
    for key in BUILD_KEYS:
        value = data.get(key, "")
        if value:
            return value
    return ""


# 指针可以用 selfupdate = "blocked" 声明「不要用自更新装进这一版」。
#
# 只留给真正做不到的情形（布局变更到 prune 也不敢自动删、需要新解释器、换了仓库或
# 分支、给老版本线的回溯修复包）。**缺省是允许** —— 字段缺失、写错、值为空，一律按
# 允许处理：一个笔误不该让所有客户端卡死。
#
# 它描述的是「装进这一版」这件事，不是「这一版能不能跑」：`install.sh` 直接装同一版
# 完全不受影响。
BLOCKED_VALUE = "blocked"

# 声明 blocked 时要给用户的出路。与安装文档、官网写的是同一条命令。
INSTALL_URL = "https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh"
INSTALL_TIMEOUT = "--max-time 60"


def selfupdate_blocked(data):
    """这份指针有没有声明「不能通过自更新装进去」。返回 (是否阻止, 原因)。"""
    raw = str(data.get("selfupdate", "") or "").strip().lower()
    if raw != BLOCKED_VALUE:
        return False, ""
    reason = str(data.get("selfupdate_reason", "") or "").strip()
    return True, reason


def refuse_blocked(current, latest, reason):
    """目标版本声明了 blocked：不下载任何东西，说清原因与出路。"""
    print(f"{YELLOW}🌊 The newest release ({latest}) cannot be installed with selfupdate.{RESET}")
    if reason:
        print(f"{YELLOW}🌊 Why       {reason}{RESET}")
    print(f"{YELLOW}🌊 Next      run the installer once; it replaces every file:{RESET}")
    print(f"{YELLOW}🌊           /bin/bash -c \"$(curl -fsSL {INSTALL_TIMEOUT} {INSTALL_URL})\"{RESET}")
    print(f"{GREEN}🌊 Your current installation ({current or 'unknown'}) has not been changed.{RESET}")


def probe_is_newer(data, current, current_build):
    """这份探针里的版本比本机新吗（版本优先，版本相同看构建号）。"""
    return versioncompare.newer_release(data.get("version", ""), data_build(data),
                                        current, current_build)


RELEASE_REPO = "SummerwaveOrg/Summerwave"


def is_github_release_api():
    """发布接口是不是 GitHub 官方那台（判定只有一处，在 net/domains.py）。

    形状不同决定了资产怎么寻址：
      * GitHub：`/releases/assets/<id>` —— id 是 GitHub 分配的整数，静态镜像
        造不出来，所以只能按 id 取；
      * 镜像：`/download/<tag>/<文件名>` —— 域名根就是发布数据的根，把文件摆好即可。
    """
    return domains.is_github_release()


def _asset_ids(tag):
    """查一次 Release，返回 {资产名: asset id}；镜像模式下返回空（用不着）。

    **默认必须走 api.github.com**：发布资产的规范地址是
    github.com/…/releases/download/…，而那个域名在校园网与家宽上十次有三次连不上。
    api 这条一直通，且拿到 id 之后可以用 octet-stream 直接取字节。
    """
    url = domains.release_path("tags", tag)
    # fetch_text 会在 URL 带 user:pass@ 时改走 curl —— urllib 不认 userinfo，
    # 会把它当成 host:port（镜像凭据写在 SUMMERWAVE_RELEASE_DOMAIN 里时必然失败）。
    text = domains.fetch_text(url, timeout=30)
    if text is None:
        raise RuntimeError(f"cannot read the release data for {tag}")
    payload = json.loads(text)
    return {asset.get("name"): asset.get("id") for asset in payload.get("assets", [])}


def _download_asset(asset, tag, destination):
    """下载一个发布资产到 destination。

    asset 是 `_asset_ids` 给出的那一项：GitHub 模式下是 asset id，镜像模式下是
    文件名本身（见 is_github_release_api 的说明）。

    先写 .part 再 rename：中途断网不能留下半个 install.sh —— 下一次 `wave selfupdate`
    会把它当成完好的脚本执行。
    """
    if is_github_release_api():
        url = domains.release_path("assets", asset)
        headers = {"Accept": "application/octet-stream"}
    else:
        url = domains.release_path("download", tag, asset)
        headers = {}
    headers["User-Agent"] = tls.user_agent()
    part = destination + ".part"
    try:
        if domains._has_userinfo(url):
            # urllib 不认 user:pass@：它会把 user:pass@host 当成 host:port，
            # 在 http.client 里抛 "nonnumeric port"。带凭据的镜像必须交给 curl。
            result = subprocess.run(
                [curl_tool.path(), "-fsSL", "--retry", "2", "--retry-delay", "2",
                 "--retry-connrefused", "--max-time", "600",
                 "--user-agent", headers["User-Agent"],
                 *tls.curl_flags(), "-o", part, url],
                capture_output=True, text=True)
            if result.returncode != 0:
                detail = (result.stderr or "").strip()
                raise RuntimeError(detail or f"curl exit {result.returncode}")
        else:
            request = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(request, timeout=600, **tls.urlopen_kwargs()) as response, \
                    open(part, "wb") as out:
                shutil.copyfileobj(response, out)
        os.replace(part, destination)
    except BaseException:
        try:
            os.unlink(part)
        except OSError:
            pass
        raise


def _trusted_pub():
    """可信公钥的路径。

    优先 MACWAVE_RSA_PUB（运维/测试自备）。否则从**当前安装树里的 lib/install.sh**
    里把内嵌的那份 PEM 抠出来 —— 与 bash 侧同一个锚点。

    为什么不用 <prefix>/Keys/macwave-rsa.pub.pem：那份与安装器/数据走同一条下载通道，
    能换数据的人也能换公钥，拿它验等于自证。
    """
    override = os.environ.get("MACWAVE_RSA_PUB")
    if override and os.path.isfile(override):
        return override
    if RSA_PUBLIC_KEY.strip():
        # 安装在 <prefix>/lib/install.sh 不存在的树上也能验：公钥随代码走，
        # 不再依赖 Keys/ 目录（安装器的 prune 可能把它当旧文件清掉）。
        handle, path = tempfile.mkstemp(prefix="macwave-pub-", suffix=".pem")
        with os.fdopen(handle, "w") as stream:
            stream.write(RSA_PUBLIC_KEY.strip() + "\n")
        return path
    candidates = (
        os.path.join(load_prefix(), "lib", "install.sh"),
        os.path.join(load_prefix(), "Keys", "macwave-rsa.pub.pem"),
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "install.sh"),
    )
    # 逐个候选找 PEM：老安装树里的 install.sh 可能还没有这一块，不能读到就停
    pem = None
    for script in candidates:
        try:
            with open(script, encoding="utf-8") as handle:
                text = handle.read()
        except OSError:
            continue
        match = re.search(r"-----BEGIN PUBLIC KEY-----.*?-----END PUBLIC KEY-----", text, re.S)
        if match is not None:
            pem = match.group(0)
            break
    if pem is None:
        return None
    handle, path = tempfile.mkstemp(prefix="macwave-pub-", suffix=".pem")
    with os.fdopen(handle, "w") as stream:
        stream.write(pem + "\n")
    return path


def openssl_executable():
    """用哪个 openssl 验签：自带的那个，找不到才算系统的。

    顺序是有意的。自 `<prefix>/libexec/openssl` 起找，而不是直接 `openssl`：
    一台 Mac 上 PATH 里常有三四份 openssl（SeaLane 的包、Homebrew、MacPorts、
    Apple 的 LibreSSL），让「谁在验我们的签名」取决于 PATH 顺序是没道理的；
    精简 Linux 容器里那份可能压根不存在。

    返回 (路径, 候选清单)。路径为空表示一个都找不到 —— 调用方必须**停下**，
    不能假装验签成功。
    """
    import configpaths

    candidates = [
        str(configpaths.libexec_dir() / "openssl"),
        "/usr/bin/openssl",
        "/bin/openssl",
        "/usr/local/bin/openssl",
        "/opt/homebrew/bin/openssl",
    ]
    found = shutil.which("openssl")
    if found:
        candidates.append(found)
    for candidate in candidates:
        if candidate and os.access(candidate, os.X_OK):
            return candidate, candidates
    return "", candidates


def _verify(script, signature, pub):
    executable, candidates = openssl_executable()
    if not executable:
        print(f"{RED_BOLD}🌊 Error: no openssl to verify the installer with.{RESET}")
        print(f"{RED_BOLD}🌊 Looked for: {', '.join(candidates)}{RESET}")
        print(f"{RED_BOLD}🌊 Refusing to run an installer whose signature cannot be checked.{RESET}")
        print(f"{YELLOW}🌊 Re-run the installer (it puts one in libexec/), "
              f"or install openssl.{RESET}")
        sys.exit(1)
    try:
        result = subprocess.run(
            [executable, "dgst", "-sha256", "-verify", pub,
             "-signature", signature, script],
            capture_output=True)
    except OSError as error:
        # 二进制存在但起不来（架构不符、被杀掉…）：同样不能当「验签通过」。
        print(f"{RED_BOLD}🌊 Error: cannot run {executable}: {error}{RESET}")
        print(f"{RED_BOLD}🌊 Refusing to run an installer whose signature cannot be checked.{RESET}")
        sys.exit(1)
    return result.returncode == 0


def run_installer(tag, environment, overall_timeout):
    """取目标 tag 的 install.sh + 它的 .sig，验签，然后执行。

    为什么不再有 lib/selfupdate.sh：换轨之后「怎么装」只有 install.sh 一份实现，
    版本号与逐文件清单都内嵌在它自己头部。自更新于是退化成「取那一份、验签、跑它」——
    多留一套 1200 行的编排脚本，只会让两条路慢慢分叉。
    """
    if not tag:
        print(f"{RED_BOLD}🌊 Error: the release data has no tag.{RESET}")
        sys.exit(1)

    work = tempfile.mkdtemp(prefix="macwave-selfupdate-")
    pub = None
    try:
        print("🌊 Downloading the installer for this version...")

        # 两种寻址：GitHub 只认 asset id（还要 octet-stream），静态镜像只认文件名。
        # 镜像模式下不去查 releases/tags/<tag> —— 那一份 JSON 镜像不一定有，而
        # 「有没有这个资产」本来就会在下载时以 404 的形式暴露。
        if is_github_release_api():
            try:
                assets = _asset_ids(tag)
            except (urllib.error.URLError, ValueError) as error:
                print(f"{RED_BOLD}🌊 Error: cannot read the release {tag}: {error}{RESET}")
                sys.exit(1)
            targets = {name: assets.get(name) for name in ("install.sh", "install.sh.sig")}
            for name, asset in targets.items():
                if not asset:
                    print(f"{RED_BOLD}🌊 Error: the release {tag} has no {name}.{RESET}")
                    sys.exit(1)
        else:
            targets = {"install.sh": "install.sh", "install.sh.sig": "install.sh.sig"}

        script = os.path.join(work, "install.sh")
        signature = script + ".sig"
        try:
            _download_asset(targets["install.sh"], tag, script)
            _download_asset(targets["install.sh.sig"], tag, signature)
        except (urllib.error.URLError, OSError) as error:
            print(f"{RED_BOLD}🌊 Error: cannot download the installer: {error}{RESET}")
            print(f"{RED_BOLD}🌊 Mirror layout: "
                  f"{domains.release_path('download', tag, 'install.sh')}{RESET}")
            sys.exit(1)

        pub = _trusted_pub()
        if pub is None:
            print(f"{RED_BOLD}🌊 Error: no trusted public key; refusing to run an unsigned installer.{RESET}")
            print(f"{RED_BOLD}🌊 Set MACWAVE_RSA_PUB=<pem path> if you are testing a mirror.{RESET}")
            sys.exit(1)
        if not _verify(script, signature, pub):
            if os.environ.get("MACWAVE_ALLOW_UNSIGNED") == "1":
                print(f"{YELLOW}🌊 Warning: the installer is not signed by the trusted key "
                      f"(MACWAVE_ALLOW_UNSIGNED=1, continuing).{RESET}")
            else:
                print(f"{RED_BOLD}🌊 Error: the installer is not signed by the trusted key.{RESET}")
                print(f"{RED_BOLD}🌊 Refusing to run it: the bytes may have been altered after signing.{RESET}")
                sys.exit(1)
        else:
            print("🌊 Installer signature OK.")

        # 升级模式：不打印首次安装才需要的 PATH 指引。
        environment = dict(environment)
        environment["MACWAVE_SELFUPDATE"] = "1"
        return subprocess.run(["/bin/bash", script], env=environment, timeout=overall_timeout)
    finally:
        shutil.rmtree(work, ignore_errors=True)
        if pub:
            try:
                os.unlink(pub)
            except OSError:
                pass


def version_data(text):
    # MacWave 4.0 的版本数据是 macwavedata/latest.toml，平铺的 key = "value"。
    # MacWave 3.x 那种「冒号 + 可选 update_command 块」的格式随 files_info 一起退休了。
    try:
        return domains.parse_simple_toml(text)
    except ValueError as error:
        print(f"{RED_BOLD}🌊 Error: The version data is not valid TOML ({error}).{RESET}")
        sys.exit(1)


# -------------------- 用户协议 --------------------
#
# MacWave 4.7 起**不再询问、也不再记录**同意：
#
#   * 全新安装时 install.sh 会问一次「Have you read and agreed …?」——
#     用户按下 y、程序继续，这本身就是同意。再把它写进磁盘读回来，只是给自己
#     制造一个「记录过期了要不要再问」的问题。
#   * 升级时用户执行 `wave selfupdate`，这本身就是选择继续使用新版本。
#
# 所以这里只留协议地址，用来在升级前说一句「协议在这儿」——
# 没有闸门、没有 AGREEMENT.json、没有「已同意过」这种状态。
AGREEMENT_URL = "https://summerwave.org/#agreement"


def print_agreement_notice():
    """升级前说一句协议地址。只说一次，不提问、不写文件。"""
    print(f"🌊 User agreement: {AGREEMENT_URL}")


# 版本比较只看一处（lib/versioncompare.py）。客户端版本是发布时刻，用 client_key；
# 软件包版本走 pkg 那一套 —— 两者混用会得出「老客户端比新客户端新」。
version_key = versioncompare.client_key

DRY_RUN_FLAG = "--dry-run"
CHECK_FLAG = "--check"


def wants_dry_run(input_string):
    return DRY_RUN_FLAG in (input_string or "").split()


def wants_check(input_string):
    return CHECK_FLAG in (input_string or "").split()


def report_check(input_string, current, current_build, latest, latest_build,
                 channel, update_available, blocked_reason=""):
    """`--check`：只回答「有没有新版本」，什么都不做、什么都不写。

    与 `--dry-run` 的分工：dry-run 打印「会怎么更新」（协议、超时、脚本），
    check 只回答一个问题。脚本用它时配 `--json`，退出码保持 0 —— 「有新版本」
    不是错误，用 update_available 分支比用退出码稳。

    为什么值得单独存在：`--check` 以前不在白名单里却被静默忽略，于是
    `wave selfupdate --check` 会**真的开始更新**。一个用来「先看看」的旗标不能
    反过来改系统。
    """
    as_json = "--json" in (input_string or "").split()
    payload = {
        "current": current or "",
        "latest": latest or "",
        "latest_build": latest_build or "",
        "current_build": current_build or "",
        "channel": channel,
        "update_available": update_available,
        "blocked": bool(blocked_reason),
    }
    if blocked_reason:
        payload["blocked_reason"] = blocked_reason

    if as_json:
        print(json.dumps(payload, indent=2, ensure_ascii=False))
        return

    if not update_available:
        print(f"{GREEN}🌊 Summerwave {current or '(unknown)'} is up to date "
              f"(latest: {latest}).{RESET}")
        return
    if blocked_reason:
        print(f"{YELLOW}🌊 {latest} exists but this build cannot self-update into it: "
              f"{blocked_reason}{RESET}")
        print("🌊 Run the installer for that version instead.")
        return
    print(f"{YELLOW}🌊 A newer Summerwave is available: {current or '(unknown)'} → {latest}"
          + (f" (build {latest_build})" if latest_build else "") + f"{RESET}")
    print(f"🌊 Run `wave selfupdate` to install it.")
    print(f"🌊 What changed: {GREEN}wave changelog{RESET}")


def report_dry_run(current, latest, data, options, overall_timeout,
                   channel=versioncompare.CHANNEL_STABLE, crossed=False):
    """`--dry-run`：把「会做什么」打印出来，然后什么都不做。

    只读：本地版本、刚取到的版本数据、命令行里的旗标。**不**问协议、**不**写
    AGREEMENT.json、**不**建临时脚本、**不**跑 selfupdate.sh —— 所以它在任何机器上
    都能安全地跑一遍（代价只有一次取 latest.toml 的 GET）。
    """
    budget = options.timeouts

    def line(label, text):
        print(f"🌊   {label:<12} {text}")

    print(f"🌊 Dry run: Summerwave would be updated from {current or 'unknown'} to {latest}.")

    if channel == versioncompare.CHANNEL_PREVIEW:
        line("channel", "preview (follows the newest prerelease tag)")
    else:
        line("channel", "stable")
    if data_build(data):
        line("build", data_build(data))
    if crossed:
        line("switch", "preview → stable as a *full* install (every file replaced)")
    blocked, blocked_reason = selfupdate_blocked(data)
    if blocked:
        line("selfupdate", "blocked by this release" + (f": {blocked_reason}" if blocked_reason else "")
             + " — run the installer instead")
    if data.get("branch"):
        line("branch", data["branch"])
    # MacWave 4.7 起不问也不记：安装时按过一次 y 就算同意，升级是用户主动执行的动作。
    line("agreement", f"not asked (notice only): {AGREEMENT_URL}")
    line("skip-ssl", "on" if tls.enabled() else "off")
    raws = ", ".join(f"{flag} {value}" for flag, value in options.timeout_raws.items())
    line("timeouts", f"connect {budget.connect:g}s, content {budget.content:g}s, "
                     f"total {budget.total:g}s" + (f" (from {raws})" if raws else " (defaults)"))
    line("script", f"the release install.sh for this version, overall timeout {overall_timeout}s")
    line("notes", "wave changelog")

    print(f"{GREEN}🌊 Nothing was downloaded and nothing was changed.{RESET}")




# -------------------- 主流程 --------------------

def handle_selfupdate(input_string=""):
    if internal_state_dir() is None:
        print(f"{RED_BOLD}🌊 Error: Summerwave is not installed at "
              f"{load_prefix()}. Run lib/install.sh first.{RESET}")
        sys.exit(1)

    # 自更新会替换安装树里的程序文件：与装包/卸载互斥，否则两边同时写 pkg/ 与 lib/。
    # --dry-run / --check 只看不动，不占锁。
    if wants_dry_run(input_string) or wants_check(input_string):
        return _handle_selfupdate_locked(input_string)
    from lock import tree_lock
    with tree_lock("selfupdate"):
        return _handle_selfupdate_locked(input_string)


def _handle_selfupdate_locked(input_string=""):

    # 先看本机装的是什么，再决定要不要联网 —— 判断渠道不需要网络，
    # 早退一步就少一次「Fetching the latest version...」之后的失败。
    #
    # 渠道是**这棵树跟的是哪条流**，记在 <prefix>/var/config.sh 的 MACWAVE_CHANNEL 里。
    # 0.1.0 起版本号是发布时刻，没有再能从版本串推出渠道的后缀。
    current = installed_version()
    current_build = installed_build()
    channel = versioncompare.normalize_channel(installed_channel())

    options = options_from(input_string)
    timeout_raws = options.timeout_raws
    budget = options.timeouts
    dry_run = wants_dry_run(input_string)
    check = wants_check(input_string)
    # --json 时只输出那一个 JSON 对象：进度行会把它冲成不能解析的文本
    quiet = check and "--json" in input_string.split()

    # 自更新的下载走 urllib（不能假设 requests/venv 还在）；HTTP 版本、协议白名单
    # 与 TLS 版本这些 curl 选项暂时没有接进来。明确拒绝，而不是收下再静默忽略。
    if options.uses_curl():
        print(f"{RED_BOLD}🌊 Error: --http-version / --proto* / --tls-* "
              f"are not supported by wave selfupdate yet.{RESET}")
        print(f"{RED_BOLD}🌊 They apply to package downloads (install / upgrade / reinstall).{RESET}")
        sys.exit(1)

    if not quiet:
        print("🌊 Fetching the latest version...")

    # 候选版本直接来自发布 tag（0.1.0 起没有 Selfupdate 仓库），见 docs/CONVENTIONS.md 第二节。
    # 预览渠道先看预发布；没有更新的预发布就回去看正式版 —— 预发布收尾之后，
    # 正式版就是出路。
    data = None
    crossed_stream = False
    stable_url = domains.release_latest_url()
    if channel == versioncompare.CHANNEL_PREVIEW:
        candidate, _ = release_candidate(channel, budget, timeout_raws)
        if candidate is not None and probe_is_newer(candidate, current, current_build):
            data = candidate

    if data is None:
        candidate, stable_url = release_candidate(versioncompare.CHANNEL_STABLE, budget, timeout_raws)
        if candidate is None:
            print(f"{RED_BOLD}🌊 Error: Cannot reach the release list.{RESET}")
            print(f"{RED_BOLD}🌊 {domains.redact_url(stable_url)}{RESET}")
            # 证书过期 / 自签 / 链不完整 / 主机名不匹配 / 纯网络：五种的下一步不同
            explained = tls.explain(LAST_ERROR, stable_url)
            if explained is not None:
                for index, line in enumerate([explained[0]] + explained[1]):
                    prefix = "🌊 Next      " if index == 0 else "🌊           "
                    print(f"{RED_BOLD}{prefix}{line}{RESET}")
            elif LAST_ERROR:
                # 分诊表没认出来时也要把底层原因交出来，否则「连不上」三个字
                # 什么也说明不了（DNS？代理？假站点没起？）
                print(f"{RED_BOLD}🌊 Reason    {LAST_ERROR}{RESET}")
            sys.exit(1)
        data = candidate
        crossed_stream = (channel == versioncompare.CHANNEL_PREVIEW
                          and probe_is_newer(data, current, current_build))
    latest = data.get("version", "")
    latest_build = data_build(data)
    if not latest:
        print(f"{RED_BOLD}🌊 Error: The version data has no 'version' field.{RESET}")
        sys.exit(1)

    if not quiet:
        if channel == versioncompare.CHANNEL_PREVIEW:
            print("🌊 Channel: preview — updates follow the newest prerelease tag")
        else:
            print("🌊 Channel: stable")
        print(f"🌊 Latest version found: {latest}"
              + (f" (build {latest_build})" if latest_build else ""))

    if check:
        blocked, blocked_reason = selfupdate_blocked(data)
        report_check(input_string, current, current_build, latest, latest_build,
                     versioncompare.CHANNEL_STABLE if crossed_stream else channel,
                     # 判「有没有更新」只用这一处（版本 + build），别在报告里再算一遍
                     update_available=probe_is_newer(data, current, current_build),
                     blocked_reason=blocked_reason if blocked else "")
        sys.exit(0)

    if not probe_is_newer(data, current, current_build):
        where = f"build {current_build}" if current_build else "no build number"
        print(f"{GREEN}🌊 Summerwave is already up to date (current: {current}, {where}).{RESET}")
        if dry_run:
            print("🌊 Dry run: nothing would be downloaded or changed.")
        sys.exit(0)

    # 目标版本声明了 blocked：新版确实存在，但不能用自更新装进去。这不是错误，
    # 是「换一种装法」，所以退出码是 0 —— 与「已是最新」同一个语义层。
    blocked, blocked_reason = selfupdate_blocked(data)
    if blocked:
        refuse_blocked(current, latest, blocked_reason)
        sys.exit(0)

    if channel == versioncompare.CHANNEL_PREVIEW and not crossed_stream:
        print("🌊 The preview channel has no newer build, and the stable release is not newer either.")

    if crossed_stream:
        print(f"{YELLOW}🌊 The preview channel has no newer build; the stable release "
              f"{latest} is newer.{RESET}")
        print(f"{YELLOW}🌊 Moving to it as a full install: every file is replaced, so no "
              f"preview and stable files end up in the same tree.{RESET}")

    # 试运行在**问协议之前**结束：它既不该弹询问，也不该写 AGREEMENT.json。
    # 这一段的判断全是只读的（版本比较、协议是否已记录）。
    if dry_run:
        report_dry_run(current, latest, data, options,
                       max(UPDATE_TIMEOUT, int(budget.total) * 20),
                       channel=versioncompare.CHANNEL_STABLE if crossed_stream else channel,
                       crossed=crossed_stream)
        sys.exit(0)

    # 「确实要更新」之后才问协议：没东西可装的时候不打扰人。
    # 也正因为这个位置，问的是「要不要跨过这道门槛去做这次更新」——
    # 与协议第 2 条给的选项（放弃更新 / 继续用已同意的那一版）对得上。
    # 只提示，不提问：同意已由「安装时按 y」或「主动执行本次升级」表达。
    print_agreement_notice()

    if current:
        print(f"🌊 Updating Summerwave from {current} to {latest}...")
    else:
        print(f"{YELLOW}🌊 No installed version found, updating to {latest}...{RESET}")

    # 分支与目标版本通过环境变量传给目标版本的 install.sh，避免脚本自己去猜。
    # --max-time 也这样传：原样传文本，让脚本自己解析（它才是真正发请求的那一层）。
    #
    # 安装根不传：它是写死的（config/platforminfo.py），脚本自己就知道，
    # 不必再靠环境变量捎带 —— 脚本会被复制到临时目录执行，传一个值反而多一处漂移。
    environment = dict(os.environ)
    environment["MACWAVE_UPDATE_VERSION"] = latest
    # 编排脚本还要自己取一份 latest.toml（验签与哈希都对着那份），所以渠道也得传，
    # 否则它会去读正式版探针，验的是另一份数据。
    environment["MACWAVE_UPDATE_CHANNEL"] = (
        versioncompare.CHANNEL_STABLE if crossed_stream else channel)
    if latest_build:
        environment["MACWAVE_UPDATE_BUILD"] = latest_build
    if crossed_stream:
        # 跨流必须全量：增量按目标分支的文件列表铺，盖在预发布树上就是两条线混装。
        environment["MACWAVE_FULL_INSTALL"] = "1"
    if data.get("branch"):
        environment["MACWAVE_UPDATE_BRANCH"] = data["branch"]
    # 三档超时原样交给脚本，由它自己再解析一次
    for flag, value in timeout_raws.items():
        environment[TIMEOUT_ENV[flag]] = value
    if tls.enabled():
        # 脚本里的 curl 也要知道：-k 与 requests 的 verify=False 同义
        environment["MACWAVE_SKIP_SSL"] = "1"

    # 一轮更新要串行下载十几个文件，每个最多重试几次；单次超时被调大时，
    # 整体上限也要跟着放大，否则会在一半的地方被这里杀掉。
    overall_timeout = max(UPDATE_TIMEOUT, int(budget.total) * 20)

    try:
        result = run_installer(data.get("tag", ""), environment, overall_timeout)
    except subprocess.TimeoutExpired:
        print(f"{RED_BOLD}🌊 Error: The update command timed out.{RESET}")
        sys.exit(1)

    if result.returncode != 0:
        print(f"{RED_BOLD}🌊 Error: The update command failed (exit code {result.returncode}).{RESET}")
        sys.exit(1)

    # 下载由发布里的 install.sh 完成，它可能在某些路径上吞掉非零退出码，
    # 所以这里以树内状态（var/config.sh）的实际内容为准，避免误报成功
    final = installed_version()
    final_build = installed_build()
    reached = bool(final) and version_key(final) >= version_key(latest) and (
        version_key(final) != version_key(latest)
        or not versioncompare.is_newer_build(latest_build, final_build))
    if not reached:
        print(f"{RED_BOLD}🌊 Error: The update did not complete (still on "
              f"{final or 'unknown'}"
              f"{f', build {final_build}' if final_build else ''}).{RESET}")
        sys.exit(1)

    print("")
    print(f"{GREEN}🌊 Summerwave has been updated to {final}"
          f"{f' (build {final_build})' if final_build else ''}!{RESET}")

    # wave.py 会被覆盖，但当前进程已经加载完了，直接退出即可
    sys.exit(0)


if __name__ == "__main__":
    handle_selfupdate()
