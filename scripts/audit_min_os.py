#!/usr/bin/env python3

# audit_min_os.py
# 回答一个问题：**这些产物到底能不能在 macOS 15 上跑？**
#
# 为什么要单独一个工具：`selfbuilt_check.sh --max-minos` 只查自建端口（十几个包），
# 而绝大多数产物是上游的 / conda 重打的（几百个），那部分的 minos 从来没人看过。
# 而它恰恰是「能装、跑起来就炸」最隐蔽的一种死法 —— 装的时候一切正常。
#
# 读什么：
#   * Mach-O 的 `LC_BUILD_VERSION.minos`（arm64 用 `LC_VERSION_MIN_MACOSX` 的更老）
#   * 没有 minos 的（脚本、纯数据）跳过，不算问题
#
# 两种用法：
#   1. 对着镜像的本地目录跑（推荐 —— 几千个文件也不用下载，跑完几十秒）
#        python3 scripts/audit_min_os.py --mirror /www/wwwroot/mirror.repohub.top/Summerwave
#   2. 对着一个解开的包目录跑（检查单个产物）
#        python3 scripts/audit_min_os.py --tree /tmp/x/Shore/python3/3.15.2
#
# 判据：mos 高于地板就是问题。地板按架构取（与 build/ports/scripts/build-env.sh 一致）：
#   arm64 = 15.0   x86_64 = 12.0
#
# 注意：minos ≤ 地板只是**必要条件**。它能证明「没声明要更新的系统」，
# 但证明不了「在旧系统上真的能跑」—— 那需要真机（或 CI 的固定版本 runner）。
# 两者是两层，别混。

import argparse
import os
import struct
import sys
from pathlib import Path

# 与 build/ports/scripts/build-env.sh 同一组值。改那里时这里一起改。
FLOOR = {"arm64": "15.0", "amd64": "12.0"}

MACHO_MAGICS = {
    "feedface", "feedfacf", "cefaedfe", "cffaedfe", "cafebabe", "cafebabf",
}

LC_VERSION_MIN_MACOSX = 0x24
LC_BUILD_VERSION = 0x32
PLATFORM_MACOS = 1
PLATFORM_IOSSIMULATOR = 7
PLATFORM_TVOSSIMULATOR = 8
PLATFORM_WATCHOSSIMULATOR = 9
PLATFORM_VISIONOSSIMULATOR = 12


def version_of(value):
    """32 位打包的版本号（xxxx.yy.zz）→ 'X.Y' 字符串。"""
    major = (value >> 16) & 0xFFFF
    minor = (value >> 8) & 0xFF
    return f"{major}.{minor}"


def fat_slices(data):
    """fat 二进制拆成 [(offset, size)]；非 fat 返回 [(0, len(data))]。

    arm64 的产物常是 thin，但 Homebrew / 上游偶尔发 universal —— 每一段都要看，
    只看第一段会把 amd64 那半的 minos 漏掉。
    """
    magic = data[:4].hex()
    if magic in ("cafebabe", "cafebabf"):
        if len(data) < 8:
            return []
        count = struct.unpack(">I", data[4:8])[0]
        wide = magic == "cafebabf"
        step = 32 if wide else 20
        need = 24 if wide else 16
        slices = []
        for index in range(count):
            base = 8 + index * step
            if base + need > len(data):
                break                      # 截断的 fat 头：能读几段算几段
            if wide:
                _cpu, _sub, offset, size = struct.unpack(">IIQQ", data[base:base + need])
            else:
                _cpu, _sub, offset, size = struct.unpack(">IIII", data[base:base + need])
            slices.append((offset, size))
        return slices
    return [(0, len(data))]


def minos_of_slice(chunk):
    """一段 Mach-O 里的 (平台, minos)；读不到返回 (None, None)。"""
    magic = chunk[:4].hex()
    little = magic in ("cefaedfe", "cffaedfe")
    is64 = magic in ("feedfacf", "cffaedfe")
    endian = "<" if little else ">"
    if magic not in MACHO_MAGICS:
        return None, None

    header_size = 32 if is64 else 28
    if len(chunk) < header_size:
        return None, None
    ncmds = struct.unpack(endian + "I", chunk[16:20])[0]
    offset = header_size
    for _ in range(ncmds):
        if offset + 8 > len(chunk):
            break
        cmd, cmdsize = struct.unpack(endian + "II", chunk[offset:offset + 8])
        if cmdsize < 8:
            break
        if cmd == LC_BUILD_VERSION:
            platform, minos = struct.unpack(endian + "II", chunk[offset + 8:offset + 16])
            return platform, version_of(minos)
        if cmd == LC_VERSION_MIN_MACOSX:
            minos = struct.unpack(endian + "I", chunk[offset + 8:offset + 12])[0]
            return PLATFORM_MACOS, version_of(minos)
        offset += cmdsize
    return None, None


def version_tuple(text):
    return tuple(int(part) for part in text.split(".") if part.isdigit())


def newer_than(minos, floor):
    return version_tuple(minos) > version_tuple(floor)


def scan_file(path):
    """返回 [(arch, platform, minos)]；不是 Mach-O 返回 []。"""
    try:
        with open(path, "rb") as handle:
            data = handle.read(4096 * 64)      # 头部足够；不用读整份
    except OSError:
        return []
    if data[:4].hex() not in MACHO_MAGICS:
        return []
    found = []
    for offset, _size in fat_slices(data):
        if offset >= len(data):
            continue                        # fat 头里写了偏移，但文件没那么多字节
        chunk = data[offset:offset + 4096 * 32]
        platform, minos = minos_of_slice(chunk)
        if minos:
            found.append((platform, minos))
    return found


def walk(root):
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            path = os.path.join(dirpath, name)
            if os.path.islink(path):
                continue
            yield path


def audit_tree(root, arch, floor, verbose):
    problems, checked, oldest = [], 0, None
    for path in walk(root):
        for platform, minos in scan_file(path):
            checked += 1
            if oldest is None or version_tuple(minos) > version_tuple(oldest):
                oldest = minos
            if platform not in (PLATFORM_MACOS,):
                problems.append((path, f"built for another platform ({platform})"))
                continue
            if newer_than(minos, floor):
                problems.append((path, f"minos {minos} > floor {floor}"))
            elif verbose:
                print(f"   ok  {minos}  {path}")
    return problems, checked, oldest


def main():
    parser = argparse.ArgumentParser(
        description="Check the macOS deployment floor baked into every Mach-O we ship.")
    parser.add_argument("--mirror", help="镜像站根（含 bottle/ 与 deps/）")
    parser.add_argument("--tree", action="append", default=[],
                        help="一个解开的包目录（可重复）")
    parser.add_argument("--arch", default="arm64", choices=("arm64", "amd64"))
    parser.add_argument("--floor", default=None,
                        help="覆盖地板（默认 arm64=15.0 / amd64=12.0，与 build-env.sh 一致）")
    parser.add_argument("--verbose", action="store_true", help="每个文件都打一行")
    args = parser.parse_args()

    floor = args.floor or FLOOR[args.arch]
    roots = list(args.tree)
    if args.mirror:
        for sub in ("bottle", "deps"):
            candidate = Path(args.mirror) / sub
            if candidate.is_dir():
                roots.append(str(candidate))
    if not roots:
        parser.error("give --mirror and/or --tree")

    print(f"🌊 floor: macOS {floor} ({args.arch})")
    total_problems = 0
    for root in roots:
        print(f"🌊 scanning {root}")
        problems, checked, oldest = audit_tree(root, args.arch, floor, args.verbose)
        total_problems += len(problems)
        print(f"   {checked} Mach-O slice(s), highest minos seen: {oldest or '(none)'}")
        for path, detail in problems[:40]:
            relative = os.path.relpath(path, root)
            print(f"   ❌ {relative}: {detail}")
        if len(problems) > 40:
            print(f"   … 另有 {len(problems) - 40} 条")

    if total_problems:
        print(f"\n🌊 {total_problems} problem(s). 这些产物在 macOS {floor} 上会拒跑。")
        print("   修法：重打时显式给部署目标（见 build/ports/scripts/build-env.sh），"
              "或者在索引里用 min_os 声明真实要求。")
        return 1
    print(f"\n🌊 全部通过：没有产物的 minos 超过 macOS {floor}。")
    print("   注意这只是**必要条件** —— 真能不能跑要在那台系统上实跑一次。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
