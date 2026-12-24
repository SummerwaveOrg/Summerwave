#!/usr/bin/env python3

# changelog.py
# `wave changelog [<version>] [--zh|--en]` —— 把 release 正文打印到终端。
#
# 发布说明写进 GitHub Release 的正文（来源是 docs/RELEASE-<版本>.md），用户
# 想知道「这一版为什么值得升」不必去开浏览器。默认取最新正式版；给出版本号
# 则从发布列表里按 tag 的版本段匹配。正文中英文两段用 `---` 分隔，按界面语言
# 只打印对应的一段。

import json
import re
import sys

import common
import domains
import selfupdate
import taginfo
import tls


RED_BOLD = '\033[1;31m'
GREEN = '\033[32m'
YELLOW = '\033[33m'
RESET = '\033[0m'


def _words(input_string):
    return (input_string or "").split()[2:]


def _lang(words):
    if "--zh" in words:
        return "zh"
    if "--en" in words:
        return "en"
    from uilang import detect_lang
    return detect_lang()


def _version_arg(words):
    for word in words:
        if not word.startswith("-"):
            return word
    return None


def _get_json(url, input_string):
    options = common.parse(input_string)
    text = selfupdate.fetch_text(url, options.timeouts, options.timeout_raws)
    if text is None:
        print(f"{RED_BOLD}🌊 Error: cannot reach the release data.{RESET}")
        print(f"{RED_BOLD}🌊 {domains.redact_url(url)}{RESET}")
        if selfupdate.LAST_ERROR:
            explained = tls.explain(selfupdate.LAST_ERROR, url)
            if explained is not None:
                for index, line in enumerate([explained[0]] + list(explained[1:])):
                    prefix = "🌊 Next      " if index == 0 else "🌊           "
                    print(f"{RED_BOLD}{prefix}{line}{RESET}")
            else:
                print(f"{RED_BOLD}🌊 Reason    {selfupdate.LAST_ERROR}{RESET}")
        sys.exit(1)
    try:
        return json.loads(text)
    except ValueError:
        print(f"{RED_BOLD}🌊 Error: the release data is not valid JSON.{RESET}")
        print(f"{YELLOW}🌊 {domains.redact_url(url)}{RESET}")
        sys.exit(1)


def _pick_release(payload, wanted):
    releases = payload if isinstance(payload, list) else [payload]
    releases = [item for item in releases
                if isinstance(item, dict) and not item.get("draft")]
    if not releases:
        return None
    if wanted is None:
        return releases[0]

    target = wanted.strip()
    for item in releases:
        tag = item.get("tag_name") or ""
        if tag in (target, "v" + target):
            return item
        try:
            info = taginfo.parse(tag)
        except ValueError:
            continue
        base = target[1:] if target.startswith("v") else target
        if info.version in (base, target):
            return item
    return None


_CJK_RE = re.compile(r"[\u4e00-\u9fff]")


def notes_for(body, lang):
    """从 release 正文里取对应语言的一段；没有分段标记时原样返回。"""
    body = (body or "").replace("\r\n", "\n").strip()
    parts = [part.strip() for part in re.split(r"(?m)^---\s*$", body) if part.strip()]
    if not parts:
        return ""
    if len(parts) == 1:
        return parts[0]
    if lang == "zh":
        for part in parts:
            if "中文说明" in part:
                return part
        chinese = [part for part in parts if len(_CJK_RE.findall(part)) > 10]
        if chinese:
            return max(chinese, key=lambda part: len(_CJK_RE.findall(part)))
    return parts[0]


def handle_changelog(input_string=""):
    words = _words(input_string)
    lang = _lang(words)
    wanted = _version_arg(words)
    url = (domains.release_latest_url() if wanted is None
           else domains.release_list_url(per_page=100))

    item = _pick_release(_get_json(url, input_string), wanted)
    if item is None:
        if wanted is None:
            print(f"{RED_BOLD}🌊 Error: no release found.{RESET}")
        else:
            print(f"{RED_BOLD}🌊 Error: no release named {wanted!r}.{RESET}")
            print(f"🌊 Next      wave changelog            shows the latest release notes")
        sys.exit(1)

    tag = item.get("tag_name") or ""
    body = notes_for(item.get("body") or "", lang)
    if not body:
        print(f"{YELLOW}🌊 {tag} has no release notes.{RESET}")
        return 0
    print(body)
    return 0
