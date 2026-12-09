#!/usr/bin/env python3

# curl.py
# Summerwave 自带 curl 的定位与参数拼装。
#
# 为什么要有这个模块：`--http-version` / `--proto` / `--tls-version` 这些
# 请求级策略 requests 表达不了（requests 只会 HTTP/1.1，也不支持按协议白名单
# 跟随重定向）。需要它们时改走 curl。
#
# curl 的位置固定为 <安装根>/libexec/curl，不指向 Shore/：
#   * 它不是普通软件包，`wave uninstall` 不会把网络能力一起卸掉；
#   * 和用户自己的 curl 隔离，PATH 上的 curl 被换掉也不影响 wave；
#   * sbin/ 留给「需要 sudo 的用户命令」，内部工具不该占那个命名；
#   * macOS 是 /opt/macwave/libexec/curl，Linux 是 /home/linuxwave/.linuxwave/libexec/curl ——
#     所以这里只用 load_base_dir() 拼绝对路径，不写死任何一个。
#
# 找不到自带 curl 时才退回 PATH 上的 curl。新旗标（HTTP 版本 / 协议 / TLS）
# 要求自带 curl：用户明确要求隔离，静默用系统 curl 会让参数看起来生效了，
# 实际跑的是另一份二进制。

import os
import shutil
from pathlib import Path


class Missing(Exception):
    """没有可用的 curl。"""


def bundled_path(base_dir=None):
    if base_dir is None:
        from configpaths import load_base_dir
        base_dir = load_base_dir()
    return Path(base_dir) / "libexec" / "curl"


def path(base_dir=None):
    """自带 curl 的绝对路径；没有就返回 PATH 上的 curl；都没有返回空串。"""
    candidate = bundled_path(base_dir)
    if candidate.is_file() and os.access(str(candidate), os.X_OK):
        return str(candidate)
    return shutil.which("curl") or ""


def require(base_dir=None):
    """需要**自带** curl 的场合：不回退到 PATH。"""
    candidate = bundled_path(base_dir)
    if candidate.is_file() and os.access(str(candidate), os.X_OK):
        return str(candidate)
    raise Missing(f"bundled curl is missing: {candidate}")


def _http_version_args(value):
    if not value or value == "auto":
        return []
    return {
        "1.0": ["--http1.0"],
        "1.1": ["--http1.1"],
        "2": ["--http2"],
        "2-prior": ["--http2-prior-knowledge"],
    }.get(value, [])


def _tls_args(version, maximum):
    args = []
    if version:
        args.append({
            "1.0": "--tlsv1.0",
            "1.1": "--tlsv1.1",
            "1.2": "--tlsv1.2",
            "1.3": "--tlsv1.3",
        }[version])
    if maximum:
        args += ["--tls-max", maximum]
    return args


def policy_args(config):
    """把「协议/版本」类选项翻成 curl 参数；与 config 的其它字段解耦。"""
    args = []
    args += _http_version_args(config.get("http_version"))
    if config.get("proto"):
        args += ["--proto", config["proto"]]
    if config.get("proto_redir"):
        args += ["--proto-redir", config["proto_redir"]]
    if config.get("proto_default"):
        args += ["--proto-default", config["proto_default"]]
    args += _tls_args(config.get("tls_version"), config.get("tls_max"))
    return args


# 重试的默认值。给了 `--retry` / `--retry-delay` 就用给的 —— 0 是「不重试」，
# 必须与「没给」区分开，所以判据是 is not None 而不是真值。
DEFAULT_RETRY = 2
DEFAULT_RETRY_DELAY = 2


def base_args(config, executable):
    """下载与探测共用的参数：TLS、代理、超时、重试、UA，以及 --retry/-4 那一组。"""
    import tls

    budget = config["timeout"]
    retry = config.get("retry")
    retry_delay = config.get("retry_delay")
    args = [
        executable,
        "-q",                 # 不读 ~/.curlrc
        "-fSL",               # 失败即退出、静默、跟随重定向
        "--max-redirs", "20",
        "--retry", str(DEFAULT_RETRY if retry is None else retry),
        "--retry-delay", str(DEFAULT_RETRY_DELAY if retry_delay is None else retry_delay),
        "--retry-connrefused",
        "--connect-timeout", str(max(1, int(round(budget.connect)))),
        "--max-time", str(max(1, int(round(budget.total)))),
        "--user-agent", tls.user_agent(),
    ]
    # 网络路径的选择：这几个在 requests 里没有对应物，只能到这一层。
    if config.get("ip_version") in ("4", "6"):
        args.append("-" + config["ip_version"])
    for resolve in config.get("resolves") or []:
        args += ["--resolve", resolve]
    if config.get("interface"):
        args += ["--interface", config["interface"]]
    if config.get("ciphers"):
        args += ["--ciphers", config["ciphers"]]
    if config.get("tls13_ciphers"):
        args += ["--tls13-ciphers", config["tls13_ciphers"]]
    if getattr(budget, "content", 0):
        # curl 没有「等下一块数据」的独立开关；用最低速率近似：
        # 1 字节/秒持续 N 秒 = N 秒没有任何有效数据。
        args += ["--speed-limit", "1", "--speed-time",
                 str(max(1, int(round(budget.content))))]
    if config.get("limit_rate"):
        args += ["--limit-rate", str(int(config["limit_rate"]))]
    if config.get("proxy"):
        args += ["--proxy", config["proxy"]]
    tls_args = tls.curl_flags()
    # 自带 curl 用 OpenSSL，不读 macOS Keychain。没有显式 CA 时给它一份
    # certifi 的根证书；系统 curl 不动，仍用平台自己的信任库。
    if not tls_args:
        try:
            if Path(executable) == bundled_path():
                import certifi
                tls_args = ["--cacert", certifi.where()]
        except Exception:
            pass
    args += tls_args
    args += policy_args(config)
    return args
