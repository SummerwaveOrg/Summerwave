#!/usr/bin/env python3
"""共享代码块的逐字节比对。

为什么需要它：有些正文必须在多个「被 curl 下来直接执行」的脚本里各带一份 —— 那些
脚本没法 source 同一个文件。副本一旦漂移，表现不是崩溃，而是「某一条路径上少了半句
判断」，最难发现、后果最重。所以正文只写在 scripts/shared/<名>.sh 里，宿主文件里
那一份必须与它逐字节一致，由这里盯着。

标记约定（正本与副本都用同一对）：

    # >>> SHARED: <名>
    ...正文...
    # <<< SHARED

检查三件事：

  1. 正本里的标记成对、只出现一次、顺序正确；
  2. HOSTS 里登记的每个宿主文件都存在，且带且仅带这一块；
  3. 每一块正文与正本逐字节相同（不同就指出第一处差异的行号）。

HOSTS 目前是空的：0.1.0 删掉 lib/selfupdate.sh 之后，共享块只剩正本，
lib/install.sh 里的验签实现是另一套（函数名、输出函数都不同，不共用正文）。
留着这个检查器与 CI 里的那一步，是为了**下次真的出现第二份副本时**它已经在岗 ——
「等有了再写」的结果通常是：有了，但没人记得写。
"""

import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CANONICAL = REPO / "scripts" / "shared" / "signature_verify.sh"
BLOCK = "signature-verify"

# 宿主文件 → 它应该带的块名。加一份副本时在这里登记，CI 就会比对。
HOSTS = {}


def read_block(path, name):
    """取 path 里 # >>> SHARED: name 与 # <<< SHARED 之间的正文（含标记行）。

    返回 (正文行列表, 问题描述)。问题描述非空表示标记不合法或文件不存在。
    """
    if not path.exists():
        return [], f"{path.relative_to(REPO)} 不存在"

    lines = path.read_text(encoding="utf-8").splitlines()
    start_marker = f"# >>> SHARED: {name}"
    starts = [i for i, line in enumerate(lines) if line.strip() == start_marker]
    ends = [i for i, line in enumerate(lines) if line.strip() == "# <<< SHARED"]

    if not starts:
        return [], f"{path.relative_to(REPO)} 里找不到起始标记 {start_marker}"
    if len(starts) > 1:
        return [], f"{path.relative_to(REPO)} 里有 {len(starts)} 个起始标记（只应有一个）"
    if not ends:
        return [], f"{path.relative_to(REPO)} 里找不到结束标记 # <<< SHARED"
    if len(ends) > 1:
        return [], f"{path.relative_to(REPO)} 里有 {len(ends)} 个结束标记（只应有一个）"
    if ends[0] < starts[0]:
        return [], f"{path.relative_to(REPO)} 的结束标记在起始标记之前"

    return lines[starts[0] : ends[0] + 1], ""


def first_difference(expected, actual):
    """返回第一处差异的 (行号, 期望, 实际)；完全相同返回 None。"""
    for i in range(max(len(expected), len(actual))):
        want = expected[i] if i < len(expected) else "<行已结束>"
        got = actual[i] if i < len(actual) else "<行已结束>"
        if want != got:
            return i + 1, want, got
    return None


def main():
    problems = []

    canonical, problem = read_block(CANONICAL, BLOCK)
    if problem:
        # 正本自己坏了就没法比对，直接报。
        print(f"🌊 {problem}")
        return 1

    checked = 0
    for host_name, block_name in HOSTS.items():
        host = REPO / host_name
        if block_name != BLOCK:
            problems.append(f"{host_name}: 登记了未知的块名 {block_name}")
            continue
        body, problem = read_block(host, block_name)
        if problem:
            problems.append(problem)
            continue
        checked += 1
        diff = first_difference(canonical, body)
        if diff:
            line_no, want, got = diff
            problems.append(
                f"{host_name}: 第 {line_no} 行起与正本不同\n"
                f"    正本：{want}\n"
                f"    副本：{got}"
            )

    if problems:
        for problem in problems:
            print(f"🌊 {problem}")
        print()
        print("🌊 共享块必须逐字节一致。改正文请改 scripts/shared/signature_verify.sh，")
        print("🌊 再把那一块原样抄进宿主文件（不要手改任何一边的措辞）。")
        return 1

    print(f"🌊 共享块 {BLOCK}：正本 {len(canonical)} 行，已比对 {checked} 个宿主")
    print("🌊 Shared code blocks are in sync")
    return 0


if __name__ == "__main__":
    sys.exit(main())
