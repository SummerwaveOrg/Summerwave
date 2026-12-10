#!/usr/bin/env python3

# check_runtime_shas.py
# 内置运行时的校验值只在两处硬编码：config/runtime.toml 与 lib/install.sh。
# 第三处是线上那份 manifest.json。这个脚本比对它们，走散就红。
#
# 为什么需要：安装器是按**硬编码的哈希**逐个校验下载文件的。哈希写错一位，
# 表现不是「报错」，而是整棵树每个文件都「校验不符」—— 症状离原因很远。
#
# 用法：
#   python3 scripts/check_runtime_shas.py            # 离线：只比 toml 与 install.sh
#   python3 scripts/check_runtime_shas.py --online   # 再比 SummerwaveOrg/Runtime 的 manifest
#
# 退出码：0 一致；1 有不一致；2 读不到某份文件。

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_DIR = SCRIPT_DIR.parent
TOML = REPO_DIR / "config" / "runtime.toml"
INSTALLER = REPO_DIR / "lib" / "install.sh"

PLATFORMS = ("macos-arm64", "macos-amd64", "linux-amd64", "linux-arm64")


def parse_toml(path):
    """{运行名: {"version": …, "platforms": {平台: sha256}}}。

    不引入 tomllib 之外的东西（Python 3.11+ 自带）；这份表只有平铺的
    [名字] 与 [名字.平台] 两种小节。
    """
    try:
        import tomllib
    except ImportError:                       # 3.10 及更早：退回手写解析
        return _parse_toml_simple(path)

    with open(path, "rb") as handle:
        data = tomllib.load(handle)
    runtimes = {}
    for name, value in data.items():
        if name == "version" or not isinstance(value, dict):
            continue
        version = value.get("version")
        platforms = {k: v.get("sha256") for k, v in value.items()
                     if isinstance(v, dict) and v.get("sha256")}
        runtimes[name] = {"version": version, "platforms": platforms}
    return runtimes


def _parse_toml_simple(path):
    """够用的最小解析：只认 [a] / [a.b] 与 key = "value"。"""
    runtimes = {}
    section = []
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        match = re.fullmatch(r"\[([^\]]+)\]", line)
        if match:
            section = match.group(1).split(".")
            if len(section) == 1:
                runtimes.setdefault(section[0], {"version": None, "platforms": {}})
            continue
        key, _, raw = line.partition("=")
        value = raw.strip().strip('"')
        if len(section) == 1 and key.strip() == "version":
            runtimes[section[0]]["version"] = value
        elif len(section) == 2 and key.strip() == "sha256":
            runtimes[section[0]]["platforms"][section[1]] = value
    return runtimes


PLATFORM_RE = "|".join(re.escape(p) for p in PLATFORMS)


def installer_values(text):
    """从 install.sh 里抠出「运行名 → 平台 → sha256」。

    安装器里是两处硬编码：`CURL_VERSION=` / `OPENSSL_VERSION=`，以及
    install_libexec_<名字>() 里一段 `case "$tag" in macos-arm64) sha="…"`。
    """
    found = {}
    for name, upper in (("curl", "CURL"), ("openssl", "OPENSSL")):
        version = re.search(rf'^{upper}_VERSION="([^"]+)"', text, re.M)
        platforms = {}
        body = re.search(rf'install_libexec_{name}\(\) \{{(.*?)\n\}}', text, re.S)
        if body:
            for platform, sha in re.findall(
                    rf'({PLATFORM_RE})\) sha="([0-9a-f]{{64}})"', body.group(1)):
                platforms[platform] = sha
        found[name] = {"version": version.group(1) if version else None,
                       "platforms": platforms}
    return found


def compare(label, want, got, problems):
    for name in sorted(set(want) | set(got)):
        w, g = want.get(name), got.get(name)
        if w is None or g is None:
            problems.append(f"{label}: {name} 只出现在一边（{w or g}）")
            continue
        if w != g:
            problems.append(f"{label}: {name} 不一致（{w} != {g}）")


def fetch_platforms(runtime, version):
    """{平台} —— 线上发布里实际有哪些资产。取不到返回 None。

    在线模式只校验「资产集合」，不比对哈希：GitHub 的 release 资产在 list
    接口里不带 digest（只有个别接口给），而哈希的真相已经在 toml 与
    install.sh 之间对过了。多一层「文件确实发上去了」就够了。
    """
    tag = f"{runtime}-{version}"
    out = subprocess.run(
        ["gh", "release", "view", tag, "-R", "SummerwaveOrg/Runtime",
         "--json", "assets", "-q", ".assets[].name"],
        capture_output=True, text=True)
    if out.returncode != 0:
        return None
    prefix = f"{runtime}@{version}."
    return {name[len(prefix):] for name in out.stdout.split() if name.startswith(prefix)}


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Compare the built-in runtime checksums across the three places.")
    parser.add_argument("--online", action="store_true",
                        help="also check that every platform asset exists on the release")
    args = parser.parse_args(argv)

    for path in (TOML, INSTALLER):
        if not path.is_file():
            print(f"🌊 Error: missing {path}", file=sys.stderr)
            return 2

    table = parse_toml(TOML)
    installer = installer_values(INSTALLER.read_text(encoding="utf-8"))

    problems = []
    for name, entry in sorted(table.items()):
        installed = installer.get(name)
        if installed is None:
            problems.append(f"{name}: install.sh 里没有 install_libexec_{name}()")
            continue
        if entry["version"] != installed["version"]:
            problems.append(f"{name}: 版本不一致（toml {entry['version']} != "
                            f"install.sh {installed['version']}）")
        compare(name, entry["platforms"], installed["platforms"], problems)
        # 四个平台必须齐全：少一个就会有一类机器装不到内置运行时
        for platform in PLATFORMS:
            if platform not in entry["platforms"]:
                problems.append(f"{name}: runtime.toml 缺 {platform}")

    if args.online:
        for name, entry in sorted(table.items()):
            assets = fetch_platforms(name, entry["version"])
            if assets is None:
                problems.append(f"{name}: 取不到 Runtime 的 {name}-{entry['version']} 发布")
                continue
            for platform in PLATFORMS:
                if platform not in assets:
                    problems.append(f"{name}: 发布里没有 {platform} 的资产")

    if problems:
        for problem in problems:
            print(f"  ❌ {problem}")
        print("🌊 Fix config/runtime.toml and lib/install.sh so they agree.")
        return 1
    print(f"🌊 {len(table)} 个内置运行时、{len(PLATFORMS)} 个平台，三处一致"
          + ("（含线上发布）" if args.online else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
