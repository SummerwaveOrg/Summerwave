#!/usr/bin/env python3

# tagger.py
#
# 依赖目录下的 `.depped_*` 标记文件（记录「谁依赖了我」）的唯一实现。
# 标记是空文件，一个依赖者一个：`.depped_{名字}@{版本号}`。
#
# 不再区分依赖者是「包」还是「依赖」：0.1.0 起两者在布局上同构
# （Shore/<名>/<版本>，见 configpaths），而「谁依赖我」这个问题的答案与它
# 本身是什么无关。要判断某个东西是不是用户主动装的，看它的 Note.requested。
#
# Python 侧（uninstaller / depsinstaller）直接 import；depsmanager.sh 仍用命令行：
#   python3 pkg/tagger.py create <标记目录> <名字> <版本号>
#   python3 pkg/tagger.py delete <标记目录> <名字> <版本号>
#   python3 pkg/tagger.py has-marks <标记目录>   # 退出码 0=还有标记，1=无标记
#
# 原 surfboard/tagger.sh 已删除；错误文案与退出码与它逐字一致。

import sys
from pathlib import Path

MARK_PREFIX = ".depped_"
RED_BOLD = '\033[1;31m'
RESET = '\033[0m'


class TaggerError(Exception):
    """可报告的失败（标记目录不存在），调用方负责打印。"""


def mark_name(name, version):
    return f"{MARK_PREFIX}{name}@{version}"


def create(directory, name, version):
    """建一个空标记；重复创建不报错。目录不存在时抛 TaggerError。"""
    target = Path(directory)
    if not target.is_dir():
        raise TaggerError(f"Tag directory not found: {directory}")
    (target / mark_name(name, version)).touch()


def delete(directory, name, version):
    """删标记；不存在时静默跳过（与 rm -f 一致）。"""
    (Path(directory) / mark_name(name, version)).unlink(missing_ok=True)


def has_any(directory):
    """目录里还有没有任意 `.depped_*` 标记。"""
    return any(Path(directory).glob(f"{MARK_PREFIX}*"))


def main(argv):
    action = argv[0] if argv else ""

    if not action:
        print(f"{RED_BOLD}🌊 Error: No action received.{RESET}")
        return 1

    if action in ("create", "delete"):
        if len(argv) < 4:
            print(f"{RED_BOLD}🌊 Error: Missing arguments for {action}.{RESET}")
            return 1
        try:
            (create if action == "create" else delete)(argv[1], argv[2], argv[3])
        except TaggerError as error:
            print(f"{RED_BOLD}🌊 Error: {error}{RESET}")
            return 1
        return 0

    if action == "has-marks":
        if len(argv) < 2:
            print(f"{RED_BOLD}🌊 Error: Missing directory for has-marks.{RESET}")
            return 1
        return 0 if has_any(argv[1]) else 1

    print(f"{RED_BOLD}🌊 Error: Unknown action '{action}'.{RESET}")
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
