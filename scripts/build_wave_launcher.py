#!/usr/bin/env python3

# build_wave_launcher.py
# 把 install.sh 里的启动器模板渲染成仓库里的 `lib/wave`（生成物）。
#
# 为什么仓库里要有一份启动器：真装上之后 `wave` 命令跑的是 `lib/wave`（sh 启动器，
# `bin/wave -> ../lib/wave`），不是 `lib/wave.py`。有人在仓库里跑
# `python3 lib/wave.py …` 时，走的是另一条路 —— 少了 `shellenv` / `-V` 的 shell
# 快路径，也少了「venv → 便携 Python → 记录的解析器 → PATH」的解释器挑选。
# 要复现 / 测试安装后的行为，就得有一份 `lib/wave` 可跑。
#
# 它**不是**安装产物的一部分：`scripts/build_update_commands.py` 的 EXCLUDED 里
# 有 `lib/wave`，发版清单不会下载它（安装树里的那份由 install.sh 的
# `write_launcher` 生成）。仓库这一份只是给 checkout 用的。
#
# 所以内容必须与 install.sh 的模板逐字一致 —— 模板改了忘了重生成，仓库里的启动器
# 就悄悄落后。这是真会发生的（而且没有任何报错），所以：
#   python3 scripts/build_wave_launcher.py --check   # 只比对，不一致就非零退出
# `test/cli/shellenv_test.bash` 跑这条检查。
#
# 与安装时的区别只有一处：`#__MACWAVE_PYTHON__` 那一行留成 `MACWAVE_PYTHON=""`。
# 安装器会把当时那个解释器的路径烘进去；仓库里没有「当时的解释器」，留空即
# 「不指定」，启动器自己落到 PATH 上的 python3。

import argparse
import re
import sys
from pathlib import Path

REPO_DIR = Path(__file__).resolve().parent.parent
INSTALL_SH = REPO_DIR / "lib" / "install.sh"
TARGET = REPO_DIR / "lib" / "wave"

# 与 install.sh 的 `cat > "$tmp" <<'LAUNCHER'` … `LAUNCHER` 同一个边界。
# 非贪婪 + 行首 `LAUNCHER` 收尾：正文里也出现 LAUNCHER 这个词（注释里），
# 只有独占一行的那个才是终止符。
HEREDOC = re.compile(r"^[ \t]*cat > \"\$tmp\" <<'LAUNCHER'\n(.*?)\nLAUNCHER\n", re.S | re.M)

PLACEHOLDER = "#__MACWAVE_PYTHON__"


def extract_template():
    """从 install.sh 抽出启动器正文（未渲染）。找不到就抛 SystemExit。"""
    text = INSTALL_SH.read_text(encoding="utf-8")
    match = HEREDOC.search(text)
    if not match:
        raise SystemExit(f"🌊 Error: no LAUNCHER heredoc found in {INSTALL_SH}")
    return match.group(1) + "\n"


def render(template):
    """把模板渲染成仓库里的那一份：解释器留空（见文件头）。"""
    if PLACEHOLDER not in template:
        raise SystemExit(f"🌊 Error: {PLACEHOLDER} not found in the launcher template")
    return template.replace(PLACEHOLDER, 'MACWAVE_PYTHON=""')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true",
                        help="only compare; exit non-zero when lib/wave is stale")
    args = parser.parse_args()

    expected = render(extract_template())
    current = TARGET.read_text(encoding="utf-8") if TARGET.exists() else None

    if args.check:
        if current != expected:
            print("🌊 lib/wave is stale (or missing). Run:", file=sys.stderr)
            print("   python3 scripts/build_wave_launcher.py", file=sys.stderr)
            return 1
        if not (TARGET.stat().st_mode & 0o111):
            print("🌊 lib/wave is not executable. Run:", file=sys.stderr)
            print("   chmod 755 lib/wave", file=sys.stderr)
            return 1
        print("🌊 lib/wave is up to date")
        return 0

    TARGET.write_text(expected, encoding="utf-8")
    TARGET.chmod(0o755)
    print(f"🌊 Wrote {TARGET.relative_to(REPO_DIR)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
