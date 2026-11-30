#!/usr/bin/env python3
"""对归档里的每个 Mach-O 重新做 ad-hoc 签名，再原样打包回去。

为什么需要它：重定位会改写 Mach-O 的 LC_RPATH，改完字节、原签名立刻失效。
macOS 对签名无效的动态库是直接杀进程（`Killed: 9`），连报错都没有 ——
所以「重定位过的 dylib」必须重新签一次名，否则谁加载谁死。

用法：
  python3 scripts/sign_bottle.py <in.tar.bz2> <out.tar.bz2>
"""

import io
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

MACHO_MAGICS = (
    b"\xcf\xfa\xed\xfe",  # MH_MAGIC_64 (little endian)
    b"\xce\xfa\xed\xfe",  # MH_MAGIC (little endian)
    b"\xfe\xed\xfa\xcf",  # MH_MAGIC_64 (big endian)
    b"\xfe\xed\xfa\xce",  # MH_MAGIC (big endian)
    b"\xca\xfe\xba\xbe",  # fat
)


def is_macho(data: bytes) -> bool:
    return data[:4] in MACHO_MAGICS


def sign_bytes(data: bytes) -> bytes:
    with tempfile.TemporaryDirectory() as tmp:
        f = Path(tmp) / "blob"
        f.write_bytes(data)
        f.chmod(0o755)
        r = subprocess.run(["codesign", "-f", "-s", "-", "--timestamp=none", str(f)],
                           capture_output=True)
        if r.returncode != 0:
            raise SystemExit(f"codesign failed: {r.stderr.decode()[:200]}")
        return f.read_bytes()


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    src, dst = Path(sys.argv[1]), Path(sys.argv[2])

    signed = 0
    out = []
    with tarfile.open(src, "r:bz2") as tar:
        for m in tar.getmembers():
            data = tar.extractfile(m).read() if m.isfile() else None
            if data is not None and is_macho(data):
                data = sign_bytes(data)
                m.size = len(data)
                signed += 1
            out.append((m, data))

    with tarfile.open(dst, "w:bz2", compresslevel=9) as tar:
        for m, data in out:
            tar.addfile(m, io.BytesIO(data) if data is not None else None)

    print(f"   signed {signed} Mach-O file(s) → {dst}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
