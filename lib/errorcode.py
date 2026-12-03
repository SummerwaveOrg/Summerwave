#!/usr/bin/env python3

# errorcode.py
# 失败原因的分类码 —— 给图形界面与脚本分支用，别让人去匹配英文句子。
#
# 为什么需要：WaveUI 现在只能看退出码 1 加一堆文案。想区分「网络连不上」「索引里没有
# 这个包」「用户在提示里拒绝」「没有写权限」，只能正则匹配人话 —— 那是会跟着翻译
# 一起变的东西。码是契约：**只加不改**，改含义才换新码。
#
# 谁在用：
#   · `--json-progress` 的 NDJSON 事件：`{"event":"error","code":"E_NETWORK",…}`
#   · `steplog.fail(code=...)`：一条命令唯一的失败出口
#
# 词表故意小。分类太细，客户端要么不认、要么分错；够用就好。

NETWORK = "E_NETWORK"          # 连不上、超时、DNS、代理不通
TLS = "E_TLS"                  # 证书过期/自签/链不完整/主机名不符
HTTP = "E_HTTP"                # 对端回了非 2xx（404 另有专用码）
NOT_FOUND = "E_NOT_FOUND"      # 索引里没有这个包 / 这个版本 / 这个文件
DATA = "E_DATA"                # 索引记录本身有缺陷（缺字段、校验和对不上）
PERMISSION = "E_PERMISSION"    # 需要提权、或安装树不可写
DISK = "E_DISK"                # 空间不足、写盘失败
LOCKED = "E_LOCKED"            # 另一个 wave 正在跑
DECLINED = "E_DECLINED"        # 用户在询问里答否，或没有终端可问
USAGE = "E_USAGE"              # 命令行本身写错（未知旗标、命令用错）
FAILED = "E_FAILED"            # 归不进上面任何一类

# 一句话说明，用作文档与 `wave doctor` 式的自查；不上终端。
DESCRIPTIONS = {
    NETWORK: "cannot reach the server (network, DNS, timeout, proxy)",
    TLS: "the TLS certificate was rejected (expired, self-signed, wrong host)",
    HTTP: "the server answered with an error status",
    NOT_FOUND: "the index or the mirror does not have this name",
    DATA: "the index record is broken (missing field, bad checksum)",
    PERMISSION: "not allowed to write where the install tree lives",
    DISK: "out of space, or the write failed",
    LOCKED: "another wave process holds the lock",
    DECLINED: "declined at a prompt, or there was no terminal to ask",
    USAGE: "the command line itself is wrong",
    FAILED: "failed, and it does not fit any other code",
}


def for_exception(error, url=""):
    """把一次网络异常归到 NETWORK 或 TLS。

    证书问题要能用码分开：两者的下一步完全不同（换网络/等一会儿 vs 换证书/找管理员）。
    分类实现只有 net/tls.py 一份 —— 注意 `tls.classify` 对「纯网络问题」也返回一个
    分类（NETWORK），所以不能拿「explain 有没有结论」当判据。
    """
    import tls
    return NETWORK if tls.classify(error) in (None, tls.NETWORK) else TLS
