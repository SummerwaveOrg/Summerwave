#!/usr/bin/env python3

# versioncompare.py
# Summerwave 全项目版本号解析、比较、排序的**唯一实现**。
#
# 以前这里有三份：lib/versioncompare.py（Summerwave 自身版本）、
# pkg/pkgversionparser.py（软件包版本）、surfboard/depsversionparser.py（依赖版本）。
# 三份的规则各写各的，同一个版本串在「自身版本」与「包版本」两条路上可能给出相反
# 的结论 —— 那种分歧最后表现为「指针说已最新、客户端说该升级」这种最难查的状态。
# 现在合成一份，两个领域都调用 _parse()。
#
# 为什么不能只比数字段：版本号不是数字串。把 `4.4.0-beta1` 读成 [4, 4, 0, 1]，
# 于是它比 `4.4.0` = [4, 4, 0, 0] **大** —— 一个 beta 排在正式版之上。后果是实打
# 实的：装过 beta 的人永远等不到正式版（selfupdate 认为已经最新），而且这种错只在
# 「有预发布版本」时才显形，平时怎么测都看不出来。
#
# 所以序用 PEP 440（packaging），它给的是：
#
#     4.4.0.dev1 < 4.4.0a1 < 4.4.0b1 < 4.4.0rc1 < 4.4.0 < 4.4.1
#
# `packaging` 已经是硬依赖（见 pyproject.toml 与 lib/configerror.py 的自检），
# 所以这里直接用它，不再自造一套「差不多」的比较。
#
# 软件包还有一类历史写法（`procursus` / `macwaveteam` / `Xteam` 后缀），先在这里
# 归一化成 `X.Y.Z.N` 再比较，避免它们退化成「读不出数字 = 0」。
#
# -------------------- 两套规则，别混用 --------------------
#
# 从 0.1.0 起**客户端版本**与**软件包版本**是两种东西：
#
#   客户端版本   发布时刻，`2026.11.26-15:52:43`。只为排序存在，秒级唯一，
#                没有 alpha/beta/rc 后缀（渠道见 pointer 里的 channel 字段）。
#   软件包版本   PEP 440，`1.8.2` / `4.4.0-beta1` / `1.0-procursus7`，规则不变。
#
# 两个入口：client_key() 与 pkg_key()。用错会得到「老客户端比新客户端新」这种
# 结论，所以不要拿 _parse() 直接比客户端版本。

import logging
import re

from packaging.version import InvalidVersion, Version


_ZERO = Version("0")

# 社区特有的版本后缀。命中后由 safe_parse_special_version() 归一化。
_SPECIAL_RE = re.compile(r"(procursus|macwaveteam|linuxwaveteam|team|Xteam)", re.IGNORECASE)


def is_special_version(value):
    """版本号是否带社区特有后缀（procursus / macwaveteam / linuxwaveteam / Xteam …）。"""
    return bool(_SPECIAL_RE.search(str(value)))


def _pad_release(base):
    """两段版本补成三段，于是 `1.0` 与 `1.0.0` 等价。"""
    return base + ".0" if base.count(".") == 1 else base


def extract_special_info(value):
    """从特殊版本号中提取基础数字和后缀编号。"""
    text = str(value)
    info = {"base": None, "suffix_type": None, "suffix_num": 0}

    # `1.0-procursus7` 或 `2.1.5-procursus7`
    proc_match = re.search(r"(\d+\.\d+(?:\.\d+)?)[-_]?procursus(\d+)", text, re.IGNORECASE)
    if proc_match:
        info["base"] = _pad_release(proc_match.group(1))
        info["suffix_type"] = "procursus"
        info["suffix_num"] = int(proc_match.group(2))
        return info

    # `1.0-macwaveteam2` 或 `1.0-Xteam2`
    team_match = re.search(
        r"(\d+\.\d+(?:\.\d+)?)[-_]?(?:macwaveteam|linuxwaveteam|Xteam)(\d+)", text, re.IGNORECASE
    )
    if team_match:
        info["base"] = _pad_release(team_match.group(1))
        # 后缀原样保留：同一棵树里可能混着两个社区打包的版本，判定只需要"它有后缀"，
        # 具体是哪个社区不影响比较规则。
        found = re.search(r"(macwaveteam|linuxwaveteam)", text, re.IGNORECASE)
        info["suffix_type"] = found.group(1).lower() if found else "team"
        info["suffix_num"] = int(team_match.group(2))
        return info

    # 兜底：只取数字主体，后缀编号记 0
    base_match = re.search(r"(\d+\.\d+(?:\.\d+)?)", text)
    if base_match:
        info["base"] = _pad_release(base_match.group(1))
        info["suffix_type"] = "unknown"
        info["suffix_num"] = 0
        return info

    return None


def safe_parse_special_version(value):
    """把特殊版本号归一化成 X.Y.Z.N 后解析；无法识别时退回 0.0.0。"""
    info = extract_special_info(str(value))
    if not info:
        logging.warning(f"Invalid special version string '{value}', falling back to 0.0.0")
        return Version("0.0.0")
    return Version(f"{info['base']}.{info['suffix_num']}")


def handle_pre_release(value):
    """给 `-alpha` / `-beta` / `-rc` 这类没编号的预发布补上 0，使之可解析。"""
    text = str(value)
    text = re.sub(r"-(alpha|beta|rc)$", r"-\1 0", text)
    return text.replace(" 0", "0")


# -------------------- 客户端版本：版本号 + 构建时刻 --------------------
#
# 两种写法都要认：
#
#   0.1.0@2026-11-29T0247Z      0.1.0 起：明确的版本号 + 构建时刻
#   2026.11.26-15:52:43         早期设计：版本号本身就是发布时刻
#
# 为什么必须有构建时刻：同一个版本号会重发（修打包错误、换 SDK 重编），只靠版本号
# 分不出新旧。时刻在 tag 里，排序即时间排序。
#
# 排序实现：映射成带 **epoch 99** 的 PEP 440 版本。epoch 让任何发布标志都大于任何
# 老式版本号（MacWave `4.7.0` 的 epoch 是 0），于是「从老版本升上来」天然单向；同时仍然
# 复用 packaging 的比较，不自造第二套排序。
#
# `<版本>@<时刻>` 的归一是 `<epoch>!<版本段>.<时刻数字>`：
#   0.1.0@2026-11-29T0247Z → 99!0.1.0.202611290247
# 于是「先比版本、同版本比时刻」是 PEP 440 的自然结果（第 3 段 0 < 1；
# 第 4 段是发行时刻的数字），不需要单独的复合键。
_STAMP_RE = re.compile(
    r"^(?P<y>\d{4})\.(?P<mo>\d{1,2})\.(?P<d>\d{1,2})"
    r"-(?P<h>\d{1,2}):(?P<mi>\d{2}):(?P<s>\d{2})$"
)
_VERSION_STAMP_RE = re.compile(
    r"^(?P<ver>[0-9][0-9A-Za-z.+_\-]*)@(?P<stamp>\d{4}-\d{2}-\d{2}T\d{4}Z)$"
)
_STAMP_EPOCH = 99


def is_release_stamp(value):
    """是不是发布标志（`2026.11.26-15:52:43` 或 `0.1.0@2026-11-29T0247Z`）。"""
    text = str(value or "").strip()
    return bool(_STAMP_RE.match(text) or _VERSION_STAMP_RE.match(text))


def _stamp_version(text):
    # 合法时间 → 带 epoch 的 Version；日期时间越界（13 月、25 点）当没认出来。
    # 版本段固定为 `0.0.1`：这种写法没有版本号，只能视为最早期那一档，
    # 于是 `<版本>@<时刻>`（版本段真实存在）永远排在它之后。
    match = _STAMP_RE.match(text)
    if not match:
        return None
    parts = {key: int(match.group(key)) for key in ("y", "mo", "d", "h", "mi", "s")}
    if not (1 <= parts["mo"] <= 12 and 1 <= parts["d"] <= 31
            and 0 <= parts["h"] <= 23 and 0 <= parts["mi"] <= 59 and 0 <= parts["s"] <= 59):
        return None
    release = (f"0.0.1.{parts['y']:04d}{parts['mo']:02d}{parts['d']:02d}"
               f"{parts['h']:02d}{parts['mi']:02d}{parts['s']:02d}")
    return Version(f"{_STAMP_EPOCH}!{release}")


def _version_stamp_key(text):
    """`<版本>@<时刻>` → 带 epoch 的 Version；不是这个形状返回 None。

    归一是 `<epoch>!<版本段>.<时刻数字>`，见本区块开头的说明。版本段取 `_parse`
    解析出的 release 段（社区后缀之类已归一化），时刻取 `YYYYMMDDHHMM`。
    """
    match = _VERSION_STAMP_RE.match(text)
    if not match:
        return None
    base = _parse(match.group("ver"))
    pieces = ".".join(str(part) for part in base.release) or "0"
    digits = re.sub(r"\D", "", match.group("stamp"))
    try:
        return Version(f"{_STAMP_EPOCH}!{pieces}.{digits}")
    except InvalidVersion:
        return None


def client_key(value):
    """客户端版本的可比较键。

    发布标志（两种写法）→ epoch 99；其它（老的 MacWave `4.7.0`、空的）→ 普通 PEP 440
    （epoch 0），所以任何发布标志都排在任何老版本号之后。
    """
    text = str(value or "").strip()
    versioned = _version_stamp_key(text)
    if versioned is not None:
        return versioned
    stamped = _stamp_version(text)
    if stamped is not None:
        return stamped
    return _parse(text)


def client_is_newer(candidate, current):
    """candidate 这个客户端版本是不是比 current 新。current 为空算「没装」。"""
    if not current:
        return True
    return client_key(candidate) > client_key(current)


def _parse(value):
    """**软件包**版本的解析入口（PEP 440 + 社区后缀）。"""
    text = str(value).strip()
    if is_special_version(text):
        return safe_parse_special_version(text)

    text = handle_pre_release(text)
    try:
        return Version(text)
    except InvalidVersion:
        pass

    # 不是合法 PEP 440：取出前三个数字段当作版本号（`1.8.2_1` → `1.8.2`，
    # 读不出数字就当成 0）。这么做是因为报错要指向真正的问题 —— 版本数据里写了
    # 个怪字符串时，比较不该先崩，让上层给出「版本无效」这种能看懂的提示。
    parts = re.findall(r"\d+", text)[:3]
    if not parts:
        return _ZERO
    return Version(".".join(parts))


def version(value):
    """把版本串解析成可比较的 Version。"""
    return _parse(value)


def safe_parse_pkg_version(value):
    """软件包版本解析（含社区后缀与预发布补全），返回可比较的 Version。"""
    return _parse(value)


def sort_key(value):
    """给 sorted() / max() 用的键。"""
    return _parse(value)


def compare(left, right):
    """-1 / 0 / 1。"""
    a, b = _parse(left), _parse(right)
    return (a > b) - (a < b)


def is_prerelease(value):
    """是不是预发布版（`4.4.0-beta2`、`4.4.0rc1`、`4.4.0.dev1` …）。

    beta 与正式版走**不同的分支**，所以 `wave selfupdate` 不能碰 beta —— 它按
    latest.toml 里的 branch 取文件，那是一条正式版分支，把它的增量盖在一棵 beta
    树上就成了两条线混在一起（2026-11-15 那次事故的成因）。判定放在这里，
    与版本比较同一处，shell 侧那份见 lib/selfupdate.sh 的 is_prerelease()。
    """
    return _parse(value).is_prerelease


def is_newer(candidate, current):
    """客户端版本的 candidate 是否比 current 新。current 为空视为「没装」。"""
    return client_is_newer(candidate, current)


# -------------------- 发布渠道与构建号 --------------------
#
# 渠道（channel）不是一个客户端开关，而是**装的是什么东西**推出来的结论：
# 预发布版本（`4.4.1-rc`、`4.4.0-beta2`）只跟 RC 渠道，其余跟正式渠道。
# 这样 RC 的发布节奏不会把正式版用户卷进来，客户端也无需记住任何额外状态。
# 只有两条流。beta / rc 不再是一种「版本属性」，而是「这条流里的第几次构建」——
# 版本号就是时间，不用再区分质量阶段；不稳定的东西本来就只该进 preview。
CHANNEL_STABLE = "stable"
CHANNEL_PREVIEW = "preview"
CHANNELS = (CHANNEL_STABLE, CHANNEL_PREVIEW)


def normalize_channel(value):
    """读渠道字段：只认 stable / preview，其它（含空）按 stable 算。"""
    text = str(value or "").strip().lower()
    return CHANNEL_PREVIEW if text == CHANNEL_PREVIEW else CHANNEL_STABLE

# 构建号（build number）的格式：3 位年内第几天 + 一个字母 + HHMM。
#
#     323D1250   正式版：第四位是周几（周一=A … 周日=G）
#     323R1250   RC：第四位固定是 R
#
# 第四位只给人看，排序只用「天数 + 时分」—— 同一天不会有两份同日同分的发布，
# 而跨渠道比较构建号本来就没有意义（各渠道各读自己的探针）。
_BUILD_RE = re.compile(r"^([0-9]{3})([A-Z])([0-9]{4})$")


def build_key(value):
    """把构建号解析成可比较的 (天数, 时分)；格式不对返回 None。"""
    match = _BUILD_RE.match(str(value or "").strip().upper())
    if not match:
        return None
    return int(match.group(1)), int(match.group(3))


def is_newer_build(candidate, current):
    """candidate 构建号是否比 current 新。

    任一边读不出来时按「无法判断」处理：current 读不出来视为「没有可比对象」，
    返回 True（宁可让 RC 换一次，也不要因为一个脏的本地字段卡住整个渠道）；
    candidate 读不出来返回 False（探针里的构建号坏了，不该触发更新）。
    """
    probe = build_key(candidate)
    if probe is None:
        return False
    now = build_key(current)
    if now is None:
        return True
    return probe > now


def newer_release(probe_version, probe_build, current_version, current_build):
    """探针里那一份是不是比本机这份新。

    两边形状**不一样**，必须先归一：探针是「版本」与「构建时刻」两个字段，
    本机 `var/config.sh` 里存的是合成过的 `<版本>@<时刻>`。不归一就会出现
    2026-12-03 那次：本机 `0.1.1@2026-11-29T0500Z`（epoch 99），探针 `0.1.3`
    （epoch 0）—— 发布标志永远大于普通版本号这条规则把结论翻成了
    「已是最新」，于是 `wave selfupdate` 永远升不动。

    版本相同时再看构建号 —— 秒级已经足够区分，构建号只是给「同一秒真的发了两版」兜底。
    """
    if not current_version:
        return True
    probe = stamped(probe_version, probe_build)
    current = stamped(current_version, current_build)
    if client_key(probe) != client_key(current):
        return client_key(probe) > client_key(current)
    return is_newer_build(probe_build, current_build)


def stamped(version, build):
    """把「版本 + 构建号」拼成 `<版本>@<时刻>`；拼不出来就原样返回版本。

    构建号只在它本身是 `<YYYY-MM-DDTHHMMZ>` 时才拼 —— MacWave 4.x 的 `323R1250` 那种
    周次编号拼上去谁也解析不了，那种情况保持原样（它本来就该靠 build_key 比）。
    """
    text = str(version or "").strip()
    stamp = str(build or "").strip()
    if not text or not stamp or is_release_stamp(text):
        return text
    candidate = f"{text}@{stamp}"
    return candidate if _VERSION_STAMP_RE.match(candidate) else text


def sort_versions(versions, reverse=True):
    """按版本序排序；默认从高到低。"""
    return sorted(versions, key=_parse, reverse=reverse)


def get_max_version(versions):
    """取最高版本；空输入返回 None。"""
    if not versions:
        return None
    return sort_versions(versions)[0]


def main():
    test_versions = [
        "1.0.0-rc", "1.0.0", "2.1.5-procursus7", "1.0-Xteam1",
        "1.0.0-alpha", "1.0.0-beta", "1.0.0-rc1",
    ]
    print("原始版本列表:", test_versions)
    print("排序后的版本:", sort_versions(test_versions))
    print("最高版本:", get_max_version(test_versions))


if __name__ == "__main__":
    main()
