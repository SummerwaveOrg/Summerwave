#!/usr/bin/env python3
"""把 prepare_bottle 的产物修剪成「只留我们要的那几个 bin」并重算 sha256。

为什么需要这一步：
  conda 的 make 包里同时有 bin/gmake 与 bin/make，findutils 有 find/xargs，
  diffutils 有 diff/cmp/diff3/sdiff。整树安装会把它们全部链进 <根>/bin/，
  于是一个叫「gmake」的包顺手把系统 make 的名字也占了 —— 这正是 g-前缀
  约定要避免的事。

做法：解出 prepare_bottle 产物 → 按 rename 表改名/删除 bin 下的文件 →
按原样（相对路径、同样的压缩）重新打包 → 打印新的 file/sha256。
"""
import argparse
import bz2
import hashlib
import io
import shutil
import sys
import tarfile
from pathlib import Path


def load_members(path):
    with tarfile.open(path, "r:bz2") as tar:
        out = []
        for m in tar.getmembers():
            data = tar.extractfile(m).read() if m.isfile() else None
            out.append((m, data))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("archive")
    ap.add_argument("--keep", default="", help="逗号分隔：只保留这些 bin 下的文件名")
    ap.add_argument("--rename", default="", help="a=b,c=d：bin 下的改名")
    ap.add_argument("--drop", default="", help="逗号分隔：删掉这些路径前缀（相对归档根）")
    args = ap.parse_args()

    src = Path(args.archive)
    keep = {x for x in args.keep.split(",") if x}
    drop = tuple(x for x in args.drop.split(",") if x)
    rename = {}
    for pair in args.rename.split(","):
        if "=" in pair:
            a, b = pair.split("=", 1)
            rename[a] = b

    members = load_members(src)
    kept = []
    for m, data in members:
        name = m.name
        if drop and name.startswith(drop):
            continue
        parts = name.split("/")
        if keep and len(parts) >= 2 and parts[-2] == "bin" and m.isfile():
            if parts[-1] not in keep:
                continue
            m.name = "/".join(parts[:-1] + [rename.get(parts[-1], parts[-1])])
        elif m.isfile() and len(parts) >= 2 and parts[-2] == "bin" and parts[-1] in rename:
            m.name = "/".join(parts[:-1] + [rename[parts[-1]]])
        kept.append((m, data))

    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tar:
        for m, data in kept:
            if data is not None:
                m.size = len(data)
                tar.addfile(m, io.BytesIO(data))
            else:
                tar.addfile(m)
    packed = bz2.compress(buf.getvalue(), 9)
    src.write_bytes(packed)
    digest = hashlib.sha256(packed).hexdigest()

    names = [m.name for m, _ in kept if "/bin/" in m.name]
    print(f"   bin 剩: {' '.join(sorted(names))}")
    print(f'   sha256: "{digest}"')
    print(f'   size:   {len(packed)}')


if __name__ == "__main__":
    main()
