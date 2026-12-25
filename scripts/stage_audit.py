#!/usr/bin/env python3

# stage_audit.py —— 上传前的体检。**上游产物也要体检，不只是自编的。**
#
# 为什么需要它：绝大多数载荷不是我们编的，是上游 release / conda-forge 的产物
# 搬过来重打包（`scripts/prepare_bottle.py`）。字节来自别人，所以我们既不知道
# 它是用什么 sdk 编的，也不知道它有没有把构建机的东西烘进去：
#
#   * conda 包自带 `info/`（recipe、git、test、licenses，ncurses 一个就 848K）；
#   * `.la` 是 libtool 的描述文件，里面写着构建时的绝对路径；
#   * `__pycache__/` 与解释器版本绑定，换一个 Python 就是垃圾；
#   * 最要命的是 Mach-O 里 `LC_LOAD_DYLIB` 指向 `/opt/anaconda3/...` 这种绝对路径 ——
#     用户机上没有那个目录，`dyld` 直接拒开。这类问题「装得上」这一步完全正常，
#     只有真跑才暴露。
#
# 分级：
#   ERROR 会让包在用户机上坏掉 —— 悬空符号链接、`bin/` 下没有执行位、
#         Mach-O 引用构建机的绝对路径、conda 占位符没替换干净。
#   WARN  脏但不影响运行 —— 上游元数据目录、`.pyc`、`.la`、`.DS_Store`、
#         调试字符串里的构建机路径、空目录。
#
# 用法：
#   python3 scripts/stage_audit.py --stage /tmp/prepare-xxx/stage
#   python3 scripts/stage_audit.py --archive out/jq@1.8.2.macos-arm64.tar.bz2
#   python3 scripts/stage_audit.py --stage <dir> --smoke      # 再跑一遍 bin/ 里的命令
#   python3 scripts/stage_audit.py --stage <dir> --json
#
# 退出码：0 = 干净或只有 WARN；1 = 有 ERROR；2 = 用法错误。

import argparse
import json
import os
import shutil
import stat
import subprocess
import sys
import tarfile
from pathlib import Path

# -------------------- 判据 --------------------

# Apple 自带的第三方库：能换成 SeaLane 包，就不该直接链系统副本。
# 键是 install name 的文件名前缀；值是 SeaLane 里对应的包名。
APPLE_THIRD_PARTY_LIBS = {
    "libz.": "zlib",
    "libiconv.": "libiconv",
    "libcharset.": "libiconv",
    "libcurl.": "libcurl",
    "libxml2.": "libxml2",
    "libexpat.": "libexpat",
    "libncurses.": "ncurses",
    "libpanel.": "ncurses",
    "libmenu.": "ncurses",
    "libbz2.": "bzip2",
    "libffi.": "libffi",
    "libssl.": "openssl",
    "libcrypto.": "openssl",
    "libsqlite3.": "sqlite",
    "libpcre.": "pcre",
    "libicucore.": "icu",
    "liblzma.": "xz",
    "libzstd.": "zstd",
    "libssh2.": "libssh2",
    "libnghttp2.": "libnghttp2",
    "libpsl.": "libpsl",
    "libidn2.": "libidn2",
    "libbrotli": "brotli",
    "libarchive.": "libarchive",
    "libedit.": "libedit",
    "libxslt.": "libxslt",
}

# macOS 自己的 ABI，允许直接链。这里不是“所有 /usr/lib” —— 那正是以前漏掉
# Apple 自带第三方库的原因。
SYSTEM_ABI_ALLOWED = (
    "/usr/lib/libSystem.B.dylib",
    "/usr/lib/libobjc.A.dylib",
    "/usr/lib/libresolv.9.dylib",
    "/usr/lib/libcompression.dylib",
    "/usr/lib/libIOReport.dylib",
)


def is_system_abi_ref(ref):
    if ref in SYSTEM_ABI_ALLOWED:
        return True
    # libc++/libc++abi 是 macOS 的 C++ ABI；自己带一套 LLVM libc++ 容易和系统框架
    # 的 ODR/ABI 打架，所以保留系统的。
    if ref.startswith(("/usr/lib/libc++.", "/usr/lib/libc++abi.")):
        return True
    return ref.startswith(("/System/", "/Library/Apple/", "/usr/lib/swift/"))


def system_library_replacement(ref):
    """返回这条 /usr/lib 依赖应由哪个 SeaLane 包替代；不是 Apple 第三方库则返回空串。"""
    if not ref.startswith("/usr/lib/"):
        return ""
    name = os.path.basename(ref)
    for prefix, package in APPLE_THIRD_PARTY_LIBS.items():
        if name.startswith(prefix):
            return package
    return ""


# 上游元数据与缓存：脏，但不影响运行
# 判据按**路径段**而不是整串前缀：conda 的 info/ 落在 `Shore/<名>/<版本>/info`，
# 整串匹配永远够不着它（曾经就是这么漏的）。
JUNK_RULES = (
    ("conda 元数据 info/", lambda parts: len(parts) >= 4 and parts[3] == "info"),
    ("conda-meta/", lambda parts: "conda-meta" in parts),
    ("字节码缓存", lambda parts: parts[-1].endswith(".pyc") or "__pycache__" in parts),
    ("libtool .la", lambda parts: parts[-1].endswith(".la")),
    ("Finder 垃圾", lambda parts: parts[-1] == ".DS_Store"),
)

# 构建机路径。出现在**文本**里只是脏；出现在 Mach-O 的 load command 里是致命。
BUILD_PATH_NEEDLES = (
    b"/opt/anaconda3/conda-bld",
    b"/usr/local/Cellar",
    b"/opt/homebrew/Cellar",
    b"/private/tmp/",
    b"/var/folders/",
    b"_h_env_placehold",
)

# conda 的占位符只该出现在替换之前；到了打包这一步还没换干净就是 bug
FATAL_NEEDLES = (b"_h_env_placehold",)

# `--version` 跑出来这些说明动态链接失败 —— 这才是「装完坏了」的直接证据
# dyld / AMFI 失败的特征串。**必须写得足够长**：这些是拿整段输出做子串匹配，
# 短词会命中正常文本 —— `code signature` 就命中了 ICU 的 genbrk 帮助里的
# "Uni**code signature** byte sequence"，于是一个跑得好好的工具被判成
# 「起不来」，整个 cmake 打不出来（2026-12-03）。
# 同理不要用裸 `dyld: `：macOS 12 起格式变成 `dyld[1234]: Library not loaded: …`，
# 前缀变了，短语没变。
DYLD_FAILURES = (
    "Library not loaded",
    "Symbol not found",
    "bad CPU type in executable",
    "Killed: 9",
    "code signature invalid",
    "invalid code signature",
    "Abort trap: 6",
)

# 重打包标记：内容就是一行 `@loader_path`，13 字节。repack() 必须把它排除掉
# （见 scripts/prepare_bottle.py），到了产物里就是缺陷 —— 单文件产物的归档根上
# 躺着它时，客户端会把它当成那个程序。
PACKAGING_MARKER = "_RELOCATED"

MACHO_MAGICS = (
    b"\xcf\xfa\xed\xfe",  # 64 位小端
    b"\xce\xfa\xed\xfe",  # 32 位小端
    b"\xfe\xed\xfa\xcf",  # 64 位大端
    b"\xfe\xed\xfa\xce",  # 32 位大端
    b"\xca\xfe\xba\xbe",  # universal / fat
)

CHUNK = 1 << 20
# 任何外部命令（lipo / otool / arch）都不许无限等
SUBPROCESS_TIMEOUT = 10


class Report:
    def __init__(self):
        self.errors = []
        self.warnings = []

    def error(self, kind, where, detail=""):
        self.errors.append({"kind": kind, "path": where, "detail": detail})

    def warn(self, kind, where, detail=""):
        self.warnings.append({"kind": kind, "path": where, "detail": detail})

    @property
    def clean(self):
        return not self.errors and not self.warnings


# -------------------- 统一遍历：目录与归档走同一套规则 --------------------


def _walk_stage(root):
    """产出 (相对路径, kind, 绝对路径或链接目标)。kind ∈ file/dir/symlink。"""
    root = Path(root)
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        for name in list(dirnames):
            full = Path(dirpath) / name
            rel = str(full.relative_to(root))
            if full.is_symlink():
                yield rel, "symlink", os.readlink(full)
                dirnames.remove(name)  # 不跟进去，避免成环
            else:
                yield rel, "dir", full
        for name in filenames:
            full = Path(dirpath) / name
            rel = str(full.relative_to(root))
            yield (rel, "symlink", os.readlink(full)) if full.is_symlink() else (rel, "file", full)


def _walk_archive(path):
    """归档版：把成员流式读出来，返回 (rel, kind, payload_loader)。

    调用方只在真的要看内容时才 loader()，否则大包会被整份读进内存。
    """
    archive = tarfile.open(path)
    for member in archive:
        rel = member.name
        while rel.startswith("./"):
            rel = rel[2:]
        rel = rel.rstrip("/")
        if member.isdir():
            yield rel, "dir", None
        elif member.issym():
            yield rel, "symlink", member.linkname
        elif member.islnk():
            yield rel, "hardlink", member.linkname
        elif member.isfile():
            yield rel, "file", member
    archive.close()


def _read_member(archive, member):
    """从一个**已经打开**的归档里读一个成员。

    必须复用同一个 handle：`.tar.bz2` 不能随机访问，`tarfile.open()` 每次都要从
    头开始解压。之前的写法是「每个成员开一次」，于是 4000 个文件的 ruby 瓶把
    这一条检查跑成了 O(n²) —— 实测 15 分钟还没完。调用方按归档顺序遍历，
    所以这里的 seek 只会向前，代价可以忽略。
    """
    stream = archive.extractfile(member)
    return stream.read() if stream else b""


# -------------------- 各项检查 --------------------


def _check_junk(report, entries):
    """上游元数据与缓存。已报过的目录里的东西不再逐个报 —— `__pycache__` 下有
    一百个 `.pyc` 时，一百行警告只会把真正的 ERROR 顶出屏幕。"""
    reported = []
    for rel, kind, _payload in entries:
        if any(rel.startswith(seen + "/") for seen in reported):
            continue
        parts = rel.split("/")
        for label, rule in JUNK_RULES:
            if rule(parts):
                report.warn(label, rel)
                reported.append(rel)
                break


def _check_packaging_marker(report, entries):
    """产物里不该有 _RELOCATED。只在归档（= 产物）上查，暂存树里它是正常中间物。"""
    for rel, kind, _payload in entries:
        if kind == "file" and rel == PACKAGING_MARKER:
            report.error("重打包标记", rel,
                         detail="repack() 没排除掉，客户端会把它当成程序装上")


def _check_empty_dirs(report, entries):
    """空目录：装完的用户树里躺着一片空壳，多半是上游打包时有目录没内容。"""
    dirs, populated = [], set()
    for rel, kind, _payload in entries:
        if kind == "dir":
            dirs.append(rel)
        elif rel:
            parts = rel.split("/")
            for i in range(1, len(parts)):
                populated.add("/".join(parts[:i]))
    for d in dirs:
        if d not in populated:
            report.warn("空目录", d)


def _resolve_in_tree(rel, by_rel, depth=(0,)):
    """在树里解析一个相对路径，返回 (ok, 错误类型)。

    链接可以指向另一个链接（conda 的 `libzstd.dylib → libzstd.1.dylib →
    libzstd.1.5.7.dylib` 就是链式），**也可以指向目录** —— icu 79.1 的
    `lib/icu/pkgdata.inc → current/pkgdata.inc` 就穿过了目录符号链接
    `lib/icu/current → 79.1`。只按整条路径查表会把后者误判成悬空，所以这里逐段解析：
    路径不在表里时，找最长的「已在树里且是符号链接」的前缀，把它展开再续上剩余部分。
    """
    depth = (depth[0] + 1,)
    if depth[0] > 40:
        return False, "loop"
    entry = by_rel.get(rel)
    if entry is not None:
        kind, payload = entry
        if kind != "symlink":
            return True, None       # 落到 file / dir / hardlink：实体存在
        if os.path.isabs(payload):
            return False, "absolute"
        nxt = os.path.normpath(os.path.join(os.path.dirname(rel), payload))
        return _resolve_in_tree(nxt, by_rel, depth)
    parts = rel.split("/")
    for index in range(len(parts) - 1, 0, -1):
        prefix = "/".join(parts[:index])
        entry = by_rel.get(prefix)
        if entry is None:
            continue
        kind, payload = entry
        if kind != "symlink":
            return False, "dangling"   # 实体目录，但剩下的路径段不存在
        if os.path.isabs(payload):
            return False, "absolute"
        expanded = os.path.normpath(os.path.join(os.path.dirname(prefix), payload))
        rest = "/".join(parts[index:])
        return _resolve_in_tree(os.path.join(expanded, rest), by_rel, depth)
    return False, "dangling"


def _check_dangling(report, entries):
    """悬空符号链接：沿链接链解析到实体后，目标在树里不存在。装到用户机上必断。"""
    by_rel = {rel: (kind, payload) for rel, kind, payload in entries}
    for rel, kind, target in entries:
        if kind != "symlink":
            continue
        # 归档里的链接可能是相对（相对所在目录）或绝对（绝对的一律可疑）
        if os.path.isabs(target):
            report.error("符号链接指向绝对路径", rel, target)
            continue
        ok, problem = _resolve_in_tree(rel, by_rel)
        if ok:
            continue
        if problem == "loop":
            report.error("符号链接成环", rel, target)
        elif problem == "absolute":
            report.error("符号链接指向绝对路径", rel, target)
        else:
            report.error("悬空符号链接", rel, target)


def _is_macho(head):
    return any(head.startswith(magic) for magic in MACHO_MAGICS)


def _check_build_paths(report, entries, read_bytes):
    """构建机路径：文本里是脏，Mach-O 里是致命（dyld 会去不存在的目录找库）。"""
    for rel, kind, payload in entries:
        if kind != "file":
            continue
        # `info/` 是 conda 的安装元数据（paths.json、has_prefix、recipe 之类），
        # 运行时一个字节都不会读到。它们**记录**着替换前的占位符是正常的 ——
        # 在这里报错只会逼人去改元数据，而真正该改的是 has_prefix 点名的文件。
        if "/info/" in rel or rel.startswith("info/"):
            continue
        data = read_bytes(rel, payload)
        if data is None:
            continue
        fatal = [n for n in FATAL_NEEDLES if n in data]
        for needle in fatal:
            report.error("conda 占位符没替换", rel, needle.decode("utf-8", "replace"))
        hits = [n for n in BUILD_PATH_NEEDLES if n in data and n not in FATAL_NEEDLES]
        if not hits:
            continue
        detail = ", ".join(n.decode("utf-8", "replace") for n in hits[:3])
        # 编译期烘进去的 `__FILE__`、调试串在文本段里，运行时不读 —— 只算脏。
        # 但 Mach-O 的 load command 里出现就是致命，那一项交给 otool 判（见下）。
        report.warn("构建机路径", rel, detail)


def _check_exec_bits(report, entries):
    """`Shore/<名>/<版本>/bin/` 下的东西必须有执行位 —— 否则装完敲不出来。"""
    for rel, kind, payload in entries:
        if kind != "file":
            continue
        parts = rel.split("/")
        # Shore/<名>/<版本>/bin/<文件>
        if len(parts) != 5 or parts[0] != "Shore" or parts[3] != "bin":
            continue
        if isinstance(payload, Path):
            mode = payload.stat().st_mode
            if not mode & stat.S_IXUSR:
                report.error("bin/ 下没有执行位", rel)
        else:
            if not payload.mode & stat.S_IXUSR:
                report.error("bin/ 下没有执行位", rel)


def _check_macho_refs(report, root, strict_system_libs=False):
    """Mach-O 的 `LC_LOAD_DYLIB` / `LC_ID_DYLIB` 不许指向构建机的绝对路径。

    这一项只在 stage 是真实目录、且有 `otool` 时做 —— 归档里没有可执行的二进制。
    与 `SummerwaveOrg/Ports` 的 `scripts/selfbuilt_check.sh` 同类检查判据一致，只是那边是给
    自编产物用的闸门，这里一样要拦上游产物。

    `strict_system_libs` 打开时，Apple 自带的第三方库（libz/libiconv/libcurl/...）
    也算错误：它们应该由 SeaLane 的 deps 包提供，而不是跟着 macOS 版本漂。
    """
    if not shutil.which("otool"):
        return
    root = Path(root)
    third_party = {}
    warned = set()
    for path in sorted(root.rglob("*")):
        if not path.is_file() or path.is_symlink():
            continue
        try:
            with open(path, "rb") as handle:
                if not _is_macho(handle.read(4)):
                    continue
        except OSError:
            continue
        code, out, _err, timed_out = _run_capture(["otool", "-L", str(path)])
        if timed_out or code != 0:
            continue
        for ref in _macho_dependencies(out):
            if _is_build_path_ref(ref):
                report.error("Mach-O 引用构建机绝对路径",
                             str(path.relative_to(root)), ref)
                continue
            if is_system_abi_ref(ref):
                continue
            package = system_library_replacement(ref)
            if package:
                third_party.setdefault(ref, [package, 0])[1] += 1
                if not strict_system_libs and ref not in warned:
                    report.warn("Apple 自带第三方库（待替换）",
                                str(path.relative_to(root)), f"{ref} → {package}")
                    warned.add(ref)
                continue
            if ref.startswith("/usr/lib/"):
                # 白名单外的 /usr/lib：可能是新库，也可能是漏掉的第三方库。
                third_party.setdefault(ref, ["未登记", 0])[1] += 1
                if not strict_system_libs and ref not in warned:
                    report.warn("未登记的 /usr/lib 依赖",
                                str(path.relative_to(root)), ref)
                    warned.add(ref)
    if strict_system_libs:
        for ref, (package, count) in sorted(third_party.items()):
            report.error("Apple 自带第三方库", f"{count} 个 Mach-O",
                         f"{ref} → {package}")

def _macho_dependencies(otool_output):
    """从 `otool -L` 的输出里取出依赖引用。

    为什么不能直接 `splitlines()[1:]`：**通用（fat）二进制**的每一段前面都有一行
    架构标题，而且那一行带的是被检查文件的**完整路径**：

        /var/folders/.../stage/Shore/ninja/1.13.2/ninja (architecture x86_64):
        \t/usr/lib/libc++.1.dylib (compatibility version …)
        /var/folders/.../stage/Shore/ninja/1.13.2/ninja (architecture arm64):
        \t/usr/lib/libSystem.B.dylib (compatibility version …)

    以前只丢掉第一行，于是第二段的标题被当成一条「指向构建机绝对路径的依赖」，
    任何 universal 产物（ninja、ccache、fastfetch…）都会被打包闸门拒掉 ——
    而它们其实一个绝对引用都没有。

    判据用缩进：依赖行以 tab 开头，架构标题行不缩进。一个缩进行都没有时退回老写法。
    """
    lines = otool_output.splitlines()
    refs = [line.strip().split(" (")[0] for line in lines if line.startswith("\t")]
    if refs:
        return [ref for ref in refs if ref]
    return [line.strip().split(" (")[0] for line in lines[1:] if line.strip()]



def _is_build_path_ref(ref):
    """允许的系统库与相对路径；其余绝对路径一律可疑。"""
    allowed_prefixes = ("/usr/lib/", "/System/", "/Library/Apple/")
    if ref.startswith(("@loader_path", "@rpath", "@executable_path")):
        return False
    if ref.startswith(allowed_prefixes):
        return False
    return ref.startswith("/")


# -------------------- 冒烟：真跑一次 --------------------


def _run_capture(argv, timeout=SUBPROCESS_TIMEOUT):
    """跑一个外部命令，**保证返回**。返回 (returncode 或 None, stdout, stderr, timed_out)。

    为什么不用 `subprocess.run(..., timeout=)`：它在超时后 kill 子进程、再无条件
    `communicate()` —— 子进程若卡在内核/系统服务里不退出，这一步会**永久阻塞**，
    实测遇过（签名损坏的 Mach-O 会挂在 amfid 的评估上，`lipo` 跟着一起挂）。
    体检是"顺手跑一下"的东西，绝不该因为它把整批重打拖死。
    """
    try:
        proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                stdin=subprocess.DEVNULL, text=True, errors="replace")
    except OSError as exc:
        return None, "", str(exc), False
    try:
        out, err = proc.communicate(timeout=timeout)
        return proc.returncode, out or "", err or "", False
    except subprocess.TimeoutExpired:
        proc.kill()
        try:
            out, err = proc.communicate(timeout=2)
            return None, out or "", err or "", True
        except subprocess.TimeoutExpired:
            # 杀不掉就放弃这两根管道，绝不再等
            for stream in (proc.stdout, proc.stderr):
                try:
                    stream.close()
                except Exception:
                    pass
            return None, "", "", True


def _macho_archs(path):
    """用 `lipo -archs` 读产物架构；读不到返回空集。

    **必须带超时**：签名损坏的 Mach-O 会让 `amfid` 评估挂住，没有超时就会把整次
    体检（乃至批量重打）一起拖死 —— 这不是理论，是实测踩过的。
    """
    if not shutil.which("lipo"):
        return set()
    code, out, _err, timed_out = _run_capture(["lipo", "-archs", str(path)])
    if timed_out or code != 0:
        return set()
    return {a for a in out.split() if a in ("arm64", "x86_64", "aarch64", "amd64")}


def _shebang(path):
    """读脚本首行的 `#!` 解释器；不是脚本就返回空串。"""
    try:
        with open(path, "rb") as handle:
            first = handle.readline(200)
    except OSError:
        return ""
    if not first.startswith(b"#!"):
        return ""
    return first[2:].strip().decode("utf-8", "replace")


def _read_head(path, size=4):
    try:
        with open(path, "rb") as handle:
            return handle.read(size)
    except OSError:
        return b""


def smoke(stage, timeout=5, host_arch=None, warmup=20):
    """把 `Shore/<名>/<版本>/bin/` 里每个可执行文件跑一次 `--version`。

    这是「装完是不是完好」最直接的判据：动态链接失败会以 dyld 报错的形式出现，
    而这类问题在静态检查里看不见（二进制看起来完全正常）。

    单文件产物（归档根就是那个可执行文件，没有 `bin/`）也要跑 —— 它们在 stage 里
    躺在版本目录根上，正是 147 个上游产物「装完一条链接都不建」的那种形状。

    返回 [{path, status, detail}]，status ∈ ok / dyld-error / timeout /
    exec-failed / skipped-cross-arch。**非 ok 的都不算通过，但也不在这里 exit** ——
    调用方决定是拦还是只报告（上游工具有的 `--version` 就是返回非零）。
    """
    host_arch = host_arch or os.uname().machine
    results = []
    root = Path(stage)
    if warmup:
        # 预热：刚重签名的产物第一次执行要过一遍系统校验，实测 python3 的 pip 在
        # stage 里第一次跑用了 8.4 秒，第二次 0.08 秒 —— 5 秒的判据会把它误判成
        # 「起不来」。这里先带长超时跑一遍，只为了把首次开销付掉，结果不看。
        for exe in sorted(root.glob("Shore/*/*/bin/*")):
            if exe.is_symlink() or not exe.is_file() or not os.access(exe, os.X_OK):
                continue
            try:
                subprocess.run([str(exe), "--version"], capture_output=True, timeout=warmup)
            except (subprocess.TimeoutExpired, OSError):
                pass
    candidates = sorted(root.glob("Shore/*/*/bin/*"))
    if not candidates:
        candidates = sorted(p for p in root.glob("Shore/*/*/*") if p.is_file())
    for exe in candidates:
        if exe.is_symlink() or not exe.is_file():
            continue
        if not os.access(exe, os.X_OK):
            continue
        if not _is_macho(_read_head(exe)):
            # 不是 Mach-O：这是脚本（sh/perl/python），能否启动取决于**系统解释器**。
            # conda 上游的 perl 脚本 shebang 常指向构建机 croot 路径（openssl 的
            # c_rehash 就是这样），那个解释器在用户机上同样不存在 —— 跳过，不算失败。
            # 解释器在本机存在时照常跑：它对 --version 的反应一样能暴露问题。
            shebang = _shebang(exe)
            interpreter = shebang.split()[0] if shebang else ""
            if not interpreter or not os.path.exists(interpreter):
                results.append({"path": str(exe.relative_to(root)),
                                "status": "skipped-script",
                                "detail": shebang or "not a Mach-O binary"})
                continue
        archs = _macho_archs(exe)
        if archs and host_arch not in archs and not _rosetta_can_run(archs):
            results.append({"path": str(exe.relative_to(root)),
                            "status": "skipped-cross-arch",
                            "detail": ",".join(sorted(archs))})
            continue
        code, out, err, timed_out = _run_capture([str(exe), "--version"], timeout=timeout)
        if timed_out:
            results.append({"path": str(exe.relative_to(root)), "status": "timeout",
                            "detail": f"no answer within {timeout}s"})
            continue
        if code is None:
            results.append({"path": str(exe.relative_to(root)), "status": "exec-failed",
                            "detail": err.strip()[:160]})
            continue
        blob = err + out
        if code < 0:
            # 被信号打死（-9 = Killed）：签名失效或 AMFI 拒绝，用户机上一样起不来
            results.append({"path": str(exe.relative_to(root)), "status": "dyld-error",
                            "detail": f"killed by signal {-code}"})
            continue
        bad = next((marker for marker in DYLD_FAILURES if marker in blob), None)
        if bad:
            first = next((ln for ln in blob.splitlines() if bad in ln), bad)
            results.append({"path": str(exe.relative_to(root)), "status": "dyld-error",
                            "detail": first.strip()[:160]})
        else:
            results.append({"path": str(exe.relative_to(root)), "status": "ok", "detail": ""})
    return results


def _rosetta_can_run(archs):
    """宿主是 arm64、产物只有 x86_64 时，看 Rosetta 装了没有。"""
    if os.uname().machine != "arm64" or "x86_64" not in archs:
        return False
    code, _out, _err, timed_out = _run_capture(["arch", "-x86_64", "/usr/bin/true"])
    return code == 0 and not timed_out


# -------------------- 入口 --------------------


def _check_macho_signatures(report, root):
    """每个 Mach-O 的签名都必须在**磁盘上**有效。

    为什么是「每个」而不是只看主程序：签名只在缺页时校验，一个签坏的库可以静静躺在
    产物里几个月，直到某条代码路径第一次摸到那一页 —— 内核当场 SIGKILL 整个进程。
    实测事故：ncurses 的 libtinfo.6.dylib 因为 has_prefix 改写后没重签，python3
    一旦 `import readline`（→ libedit → libtinfo → terminfo）就 "zsh: killed"，
    而 `python3 --help` 一切正常 —— 因为 `-h` 在解释器初始化之前就退出了。
    `codesign --verify`（不带 --strict）只看 CodeDirectory 结构，不逐页比对，
    所以这里必须用 --strict。

    codesign 只有 Darwin 上有；Linux 产物的 Mach-O 检查本来也不适用。
    """
    if sys.platform != "darwin" or shutil.which("codesign") is None:
        return
    for rel, kind, payload in _walk_stage(root):
        if kind != "file" or not isinstance(payload, Path):
            continue
        if payload.is_symlink():
            continue
        try:
            if not _is_macho(_read_head(payload)):
                continue
        except OSError:
            continue
        result = subprocess.run(["codesign", "--verify", "--strict", str(payload)],
                                capture_output=True, text=True, errors="replace")
        if result.returncode != 0:
            detail = (result.stderr or "").strip().splitlines()
            report.error("Mach-O 签名无效", rel,
                         detail[0] if detail else "codesign --verify --strict 失败")


def audit_stage(root, with_macho_refs=True, strict_system_libs=False, system_libs_only=False):
    report = Report()
    entries = list(_walk_stage(root))

    def read_bytes(rel, payload):
        try:
            return payload.read_bytes() if isinstance(payload, Path) else None
        except OSError:
            return None

    if system_libs_only:
        _check_macho_refs(report, root, strict_system_libs=True)
        return report

    _check_junk(report, entries)
    _check_empty_dirs(report, entries)
    _check_dangling(report, entries)
    _check_build_paths(report, entries, read_bytes)
    _check_exec_bits(report, entries)
    _check_macho_signatures(report, root)
    if with_macho_refs:
        _check_macho_refs(report, root, strict_system_libs=strict_system_libs)
    return report


def audit_archive(path, with_macho_refs=False):
    report = Report()
    entries = list(_walk_archive(path))

    cache = {}

    with tarfile.open(path) as archive:
        def read_bytes(rel, member):
            if member not in cache:
                cache[member] = _read_member(archive, member)
            return cache[member]

        _check_junk(report, entries)
        _check_empty_dirs(report, entries)
        _check_dangling(report, entries)
        _check_build_paths(report, entries, read_bytes)
        _check_exec_bits(report, entries)
        _check_packaging_marker(report, entries)
    return report


def _print_human(report, smoke_results):
    if report.clean and not smoke_results:
        print("🌊 Audit: clean")
        return
    for item in report.errors:
        detail = f" — {item['detail']}" if item["detail"] else ""
        print(f"🌊 ERROR  {item['kind']}: {item['path']}{detail}")
    for item in report.warnings:
        detail = f" — {item['detail']}" if item["detail"] else ""
        print(f"🌊 warn   {item['kind']}: {item['path']}{detail}")
    for item in smoke_results:
        if item["status"] == "ok":
            continue
        detail = f" — {item['detail']}" if item["detail"] else ""
        print(f"🌊 smoke  {item['status']}: {item['path']}{detail}")
    ok = sum(1 for item in smoke_results if item["status"] == "ok")
    if smoke_results:
        print(f"🌊 smoke: {ok}/{len(smoke_results)} executable(s) started cleanly")
    print(f"🌊 Audit: {len(report.errors)} error(s), {len(report.warnings)} warning(s)")


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Audit a staging tree or a repacked archive before it is uploaded.")
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--stage", help="staging tree (…/stage)")
    source.add_argument("--archive", help="repacked .tar.bz2 / .tar.gz / .tar.xz")
    parser.add_argument("--smoke", action="store_true",
                        help="also run every Shore/*/*/bin/* once (needs a real stage)")
    parser.add_argument("--json", action="store_true", dest="as_json")
    parser.add_argument("--allow-info", action="store_true",
                        help="treat conda's info/ as acceptable (it is only a warning anyway)")
    parser.add_argument("--strict-system-libs", action="store_true",
                        help="treat Apple's bundled third-party libraries "
                             "(libz/libiconv/libcurl/...) as errors; they should come "
                             "from SeaLane deps packages")
    parser.add_argument("--system-libs-only", action="store_true",
                        help="only check Mach-O system-library dependencies "
                             "(implies --strict-system-libs; useful for auditing an "
                             "existing install tree)")
    args = parser.parse_args(argv)

    if args.archive:
        if args.smoke:
            parser.error("--smoke needs --stage (an archive has no runnable tree)")
        if args.strict_system_libs or args.system_libs_only:
            parser.error("--strict-system-libs/--system-libs-only need --stage "
                         "(an archive has no runnable tree)")
        report = audit_archive(args.archive)
    else:
        if not os.path.isdir(args.stage):
            parser.error(f"not a directory: {args.stage}")
        report = audit_stage(args.stage,
                             strict_system_libs=args.strict_system_libs or args.system_libs_only,
                             system_libs_only=args.system_libs_only)

    if args.allow_info:
        report.warnings = [w for w in report.warnings if w["kind"] != "conda 元数据 info/"]

    results = smoke(args.stage) if args.smoke else []

    if args.as_json:
        print(json.dumps({"errors": report.errors, "warnings": report.warnings,
                          "smoke": results}, indent=2, ensure_ascii=False))
    else:
        _print_human(report, results)

    return 0 if not report.errors else 1


if __name__ == "__main__":
    sys.exit(main())
