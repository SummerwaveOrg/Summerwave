#!/usr/bin/env python3

# uilang.py
# 界面语言：`wave -h`、`wave manual`、`--help` 这些文案该用中文还是英文。
#
# 判定与 lib/install.sh 的 mw_detect_lang **逐条一致**（顺序、认不出的处理、
# 非 UTF-8 中文退回英文都在内）—— 安装器问中文、装完 `wave -h` 却是英文，
# 是同一台机器上最刺眼的不一致。

import os
import subprocess

__all__ = ["detect_lang", "lang_of_tag"]


def lang_of_tag(tag):
    """locale/语言标签 → "zh" / "en"；空串或认不出返回 None。"""
    if not tag:
        return None
    lang, _, charset = tag.partition(".")
    lowered = lang.lower()
    if not (lowered == "zh" or lowered.startswith(("zh_", "zh-"))):
        return "en"
    # 非 UTF-8 的中文 locale（zh_CN.eucCN、zh_TW.Big5）下 UTF-8 文案会糊成一片
    # 问号，那还不如给英文。
    if not charset:
        return "zh"
    normalized = charset.lower().replace("-", "").replace("_", "")
    return "zh" if normalized.startswith("utf8") else "en"


def detect_lang():
    """判定顺序：MACWAVE_LANG → LC_ALL/LC_MESSAGES/LANG → macOS 首选语言。

    第 2 步一旦有值就以它为准，**不再看系统语言**：系统设成中文、LANG 却特意
    留在 en_US.UTF-8 的人（日志、CI、工具链要英文）通常是真不想要中文。
    """
    for tag in (os.environ.get("MACWAVE_LANG", ""),
                os.environ.get("LC_ALL", ""),
                os.environ.get("LC_MESSAGES", ""),
                os.environ.get("LANG", "")):
        chosen = lang_of_tag(tag)
        if chosen:
            return chosen
    # `defaults read` 打出来是 plist 数组，第一项就是排在最前面的语言。
    # 取不到（容器里没有 defaults、被沙箱挡掉）就当没设过。
    try:
        out = subprocess.run(["defaults", "read", "-g", "AppleLanguages"],
                             capture_output=True, text=True, timeout=2).stdout
    except (OSError, subprocess.SubprocessError):
        out = ""
    parts = out.split('"')
    if len(parts) > 1:
        chosen = lang_of_tag(parts[1])
        if chosen:
            return chosen
    return "en"


if __name__ == "__main__":
    print(detect_lang())
