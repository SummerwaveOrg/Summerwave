#!/usr/bin/env python3

# write_mirror_policy.py
# 把镜像的保留策略写成站点上的 mirror.json（纯说明文件，客户端不读）。
#
# 为什么单独一个文件而不是写在 mirror-sync.sh 里的 heredoc：那段 Python 里要写
# JSON 与时间戳，塞进一个已经被别处引用的 shell 脚本里既难读也难测；而且这份
# 内容将来可能被 `wave mirror` 读出来展示，单独成文件才好加参数。
#
# 不写进 <api>/ 那一层：那一层由 rsync --delete 对齐回 git 树，写进去下次同步就没了。
#
# 用法：
#   python3 scripts/write_mirror_policy.py --root <mirror root> --keep-versions 3
#   python3 scripts/write_mirror_policy.py --root <mirror root> --clear

import argparse
import datetime
import json
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
import prune_payloads  # noqa: E402 —— 按包名例外的唯一一份在这里

FILE_NAME = "mirror.json"


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Record a mirror's payload retention policy in mirror.json.")
    parser.add_argument("--root", required=True, type=Path,
                        help="mirror root; the file is written next to bottle/")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--keep-versions", type=int,
                       help="versions kept per package and platform (1 or more)")
    group.add_argument("--clear", action="store_true",
                       help="remove the file (no retention, everything kept)")
    args = parser.parse_args(argv)

    if not args.root.is_dir():
        print(f"🌊 Error: {args.root} is not a directory", file=sys.stderr)
        return 2

    target = args.root / FILE_NAME
    if args.clear:
        target.unlink(missing_ok=True)
        print(f"🌊 removed {target}")
        return 0

    if args.keep_versions < 1:
        print("🌊 Error: --keep-versions must be at least 1", file=sys.stderr)
        return 2

    overrides = dict(prune_payloads.KEEP_OVERRIDES)
    document = {
        "retention": {"versions": args.keep_versions},
        # 按包名的例外（单件太大的包留得少）。跟 prune_payloads.py 是同一张表。
        "package_overrides": overrides,
        "payloads": "pruned",
        "client_behaviour": ("a version whose payload was pruned still resolves from the "
                             "index; the client asks before fetching it from the upstream "
                             "release"),
        "generated_at": datetime.datetime.now(datetime.timezone.utc)
                        .strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    with open(target, "w", encoding="utf-8") as handle:
        json.dump(document, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    print(f"🌊 wrote {target}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
