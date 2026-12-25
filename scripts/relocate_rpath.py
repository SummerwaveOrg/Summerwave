#!/usr/bin/env python3

# relocate_rpath.py

# 把 staging 树里的 Mach-O 改成"位置无关"，供构建流水线在**打包之前**跑一次。
#
# 目标形态（推导见 docs/RELOCATION.md）：
#   - dylib 的 LC_ID_DYLIB  -> @rpath/<basename>
#   - 每条非系统引用        -> @loader_path/<相对路径>
#
# 改完之后产物里没有任何绝对路径，于是：
#   - 装到任意 PREFIX 都成立，安装时不必再改写，也不必重签；
#   - 整棵树可以整体搬走（相对关系跟着走）；
#   - 发布时的 sha256 与用户机器上的字节一致。
#
# 用法：
#   python3 scripts/relocate_rpath.py <stage-dir>            改写（默认 ad-hoc 重签）
#   python3 scripts/relocate_rpath.py <stage-dir> --check    只检查；有绝对路径则 exit 1
#   python3 scripts/relocate_rpath.py <stage-dir> --no-sign  只改不签（实验用）
#
# <stage-dir> 必须是**运行时布局**：里面有 Shore/<名>/<版本>/（包与依赖同构）。
# 相对路径按这个布局算，所以 staging 时就要摆成这个样子
# （和 MacPorts 的 destroot 一个意思）。
#
# 只处理 Mach-O 与 ELF；系统库（macOS 的 /usr/lib、/System、/Library/Apple，Linux 的
# glibc 核心库）不动，因为它们在系统里，既改不了也不需要改。
#
# Linux 侧不一样的地方（详见 docs/RELOCATION.md 第 5 节）：ELF 的 DT_NEEDED 只存**库名**，
# 搜索路径单独放在 DT_RUNPATH 里，而且是**每个文件各自一份**（不沿加载链继承）。所以这里
# 为每个 ELF 算出它真正需要的那些 `$ORIGIN/…` 目录写进 RUNPATH —— 谁引用谁就把那条目录
# 补到自己的搜索路径上，靠 `$ORIGIN` 相对到 staging 树里同一个位置。

import os
import subprocess
import sys

MAGICS = {
    "cffaedfe", "cefaedfe", "feedfacf", "feedface", "cafebabe", "bebafeca",
}

ELF_MAGIC = b"\x7fELF"

# Linux 侧由系统提供的库：glibc 那几件 + 动态加载器。名字按前缀匹配（`libc.so.6` 这种带
# soname 后缀）。其余全部必须在 staging 树里找到提供者 —— 与 Mach-O 的 is_system 同一套
# 思路：版本可漂的第三方库（libstdc++ / libgcc_s / libzlib …）交给 SeaLane 的 deps。
ELF_SYSTEM_LIBS = (
    "libc.so.", "libm.so.", "libdl.so.", "librt.so.", "libpthread.so.",
    "libresolv.so.", "libutil.so.", "libnsl.so.", "libanl.so.", "libmvec.so.",
    "libBrokenLocale.so.", "libthread_db.so.", "ld-linux", "linux-vdso.so.",
    # GCC 的运行库：和 macOS 保留系统的 libc++ 同一个道理 —— 每个 Linux 都带，
    # 而且混两套 C++ 运行库比用系统那份更危险。
    "libgcc_s.so.", "libstdc++.so.", "libgomp.so.",
)

SYSTEM_PREFIXES = ("/usr/lib/", "/System/", "/Library/Apple/")
POSITION_INDEPENDENT_PREFIXES = ("@loader_path/", "@executable_path/", "@rpath/")


def is_system(path):
    return path.startswith(SYSTEM_PREFIXES)


def rpaths(path):
    """文件自己的 LC_RPATH 列表。"""
    code, out = run(["otool", "-l", path])
    if code != 0:
        return []
    found = []
    want = False
    for line in out.splitlines():
        fields = line.split()
        if len(fields) >= 2 and fields[0] == "cmd" and fields[1] == "LC_RPATH":
            want = True
            continue
        if want and fields and fields[0] == "path":
            found.append(fields[1])
            want = False
    return found


def loader_expand(file_path, rpath):
    """把一条 `@loader_path` 形式的 LC_RPATH 展开成目录。

    两种写法都合法且**等价**：`@loader_path` 就是本文件所在目录，
    `@loader_path/…` 是它下面的相对路径。上游 ollama 的 CPU 后端 .so 写的正是
    不带斜杠的那种，只认 `@loader_path/` 会把它们判成「解析不了」。
    """
    rest = rpath[len("@loader_path"):].lstrip("/")
    base = os.path.dirname(file_path)
    return os.path.join(base, rest) if rest else base


def rpath_resolves(file_path, base):
    """这个文件的 LC_RPATH 里有没有一条能解析到 base。

    与客户端 surfboard/transfer.sh 的 rpath_target_resolves 同一套口径：
    只认 @loader_path 形式（相对文件自身，本地可判定）与绝对路径；
    @executable_path 取决于谁加载它，静态判断会误判，按"解析得到"放行。
    """
    for rpath in rpaths(file_path):
        if rpath == "@loader_path" or rpath.startswith("@loader_path/"):
            expanded = loader_expand(file_path, rpath)
        elif rpath.startswith("@executable_path/"):
            return True
        elif rpath.startswith("/"):
            expanded = rpath
        else:
            continue
        if os.path.exists(os.path.join(expanded, base)):
            return True
    return False


def is_position_independent(path, file_path=None):
    """这个引用在这个文件身上算不算已经就位。

    `@rpath/<名>` 不能无条件算数：conda 产物普遍是「引用写 @rpath/<名>、LC_RPATH
    指向 @loader_path/../lib」，那个 ../lib 是相对包自己的老布局；依赖实际装在
    Shore/<依赖>/<版本>/lib 下，必须由重定位改写才对得上。
    客户端 MacWave 4.6 就是因为「@rpath 一律放过」导致装完 Library not loaded
    （2026-11-24 的 htop / ncdu / tmux）。构建端必须用同一套判据，
    否则会给 conda 产物打上"已就位"的标记，客户端于是跳过改写，装完跑不起来。
    """
    if path == "@loader_path" or path.startswith("@loader_path/"):
        if file_path is None:
            return True
        # 「相对」不等于「对得上」：MacWave 4.x 的产物写的是
        # @loader_path/../../../deps/ncurses/ncurses@6.6/lib/…，而 0.1.0 的依赖在
        # Shore/ncurses/6.6/lib/ 下 —— 前缀没错，但那棵树已经不存在了。
        # 旧瓶子重编时就是靠这一条才不会被当成「已经就位」放过。
        target = os.path.normpath(loader_expand(file_path, path))
        return os.path.exists(target)
    if path.startswith("@executable_path/"):
        # 运行时才定的相对基准，构建时判不了，按「就位」处理
        return True
    if path.startswith("@rpath/"):
        if file_path is None:
            return True
        return rpath_resolves(file_path, path[len("@rpath/"):])
    return False


def is_signed(path):
    """文件里有没有有效的代码签名。

    arm64 上 dyld 拒绝加载**未签名**的 Mach-O，而症状极具误导性：它不会说
    "unsigned"，而是把同名符号解析到系统里另一份库上，于是报
    `Symbol not found: _libiconv`（2026-11-24 的 gwget / libidn2 就是这样）。
    conda 的产物普遍没签名，所以「位置无关」还不够 —— 必须同时签过，
    客户端才真的可以一步不做。
    """
    return subprocess.run(["codesign", "--verify", path],
                          capture_output=True).returncode == 0


def is_position_independent_id(value):
    """install name（LC_ID_DYLIB）是否已经就位。

    ID 是"别人加载我时用的名字"，不参与本次加载路径的解析，所以
    `@rpath/<文件名>` 本来就是惯例写法，不要求它能解析得到 —— 只有**引用**
    那边才查解析（见 is_position_independent）。
    """
    return value.startswith(("@loader_path/", "@executable_path/", "@rpath/"))


def local_lookalike(value, root):
    """把「装完之后的绝对路径」映射成 staging 树里的同一位置。

    源码编出来的产物会把 `--prefix`（装完之后的 `/opt/macwave/Shore/<名>/<版本>`）
    写进 `LC_RPATH` 与 `LC_LOAD_DYLIB`。那不是构建机残留，而是**正确的运行地址** ——
    只是它在 stage 里不存在，于是被判成"外来"。这类引用应当改写成
    `@loader_path/…`：运行时等价，且在沙箱里也能跑。

    判据是路径里出现 `Shore/<名>/<版本>` 这一段，并且在 stage 里真的找得到对应位置。
    """
    parts = value.split("/")
    if "Shore" not in parts:
        return None
    candidate = os.path.join(root, *parts[parts.index("Shore"):])
    return candidate if os.path.exists(candidate) else None


def is_foreign_rpath(value):
    """这条 `LC_RPATH` 该不该删。

    `LC_RPATH` 是 **dyld 读的值**，和 `LC_LOAD_DYLIB` 归同一套规矩：只允许
    `@loader_path` / `@executable_path` / `@rpath` 形式与系统位置（`/usr/lib`、
    `/System`、`/Library/Apple` —— 例：Swift 运行库在 `/usr/lib/swift`，mint 这类
    Swift 产物靠它解析，不能删）。其余绝对路径一律算"外来"：

      * `/opt/macwave/Shore/<名>/<版本>` —— 把"安装根写死"又抄了一份进 dyld 命令，
        根一旦不是这个值就先试它、失败、再落到 `@loader_path`；
      * `/Users/runner/miniforge3/...` —— conda 的构建机前缀，用户机上根本不存在。

    这类 RPATH 平时是**死重量**（引用已经改写成 `@loader_path/…`，用不到它），
    但 `@rpath/<名>` 形式的引用会退回到它去找 —— 那时就是装得上、跑起来才炸。
    """
    if value.startswith(("@loader_path/", "@executable_path/", "@rpath/")):
        return False
    return value.startswith("/") and not is_system(value)


def rpath_references(path):
    """文件里 `@rpath/<名>` 形式的**引用**（`otool -L` 首行是自身 ID，不算）。"""
    ident = dylib_id(path)
    return [ref for ref in references(path)
            if ref.startswith("@rpath/") and ref != ident]


def rpath_resolvable(file_path, rpath, base):
    """一条 `LC_RPATH` 能否让文件找到 `base`。判据与 rpath_resolves 同一套。"""
    if rpath == "@loader_path" or rpath.startswith("@loader_path/"):
        expanded = loader_expand(file_path, rpath)
    elif rpath.startswith("@executable_path/"):
        return True                 # 运行时才定，静态判不了，按"能解析"放行
    elif rpath.startswith("/"):
        expanded = rpath
    else:
        return False
    return os.path.exists(os.path.join(expanded, base))



def needs_conda_libiconv(path):
    """产物是否用了只有 conda 那份 libiconv 才导出的符号。

    判据是符号名不是文件名：`libiconv`/`libiconv_open`/`libiconv_close` 只有
    conda 那份导出；`iconv`/`iconv_open`/`iconv_close` 两组都该留在系统那份。
    """
    code, out = run(["nm", "-u", path])
    if code != 0:
        return False
    for line in out.splitlines():
        symbol = line.strip()
        if symbol in ("_libiconv", "_libiconv_open", "_libiconv_close", "_libiconv_open_into"):
            return True
    return False


def iter_macho(root):
    """树里所有 Mach-O（跳过符号链接本身：它指向的真实文件会被单独处理）。"""
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            path = os.path.join(dirpath, name)
            if os.path.islink(path):
                continue
            try:
                with open(path, "rb") as handle:
                    if handle.read(4).hex() in MAGICS:
                        yield path
            except OSError:
                continue


def run(argv):
    result = subprocess.run(argv, capture_output=True, text=True, errors="replace")
    return result.returncode, result.stdout


def is_system_elf(name):
    return name.startswith(ELF_SYSTEM_LIBS)


def iter_elf(root):
    """树里所有 ELF（跳过符号链接本身：它指向的真实文件会被单独处理）。"""
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            path = os.path.join(dirpath, name)
            if os.path.islink(path):
                continue
            try:
                with open(path, "rb") as handle:
                    if handle.read(4) == ELF_MAGIC:
                        yield path
            except OSError:
                continue


def iter_elf_symlink_names(root):
    """树里指向 ELF 的符号链接 —— soname（`libz.so.1`）与真实文件（`libz.so.1.3.2`）靠它连起来。"""
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            path = os.path.join(dirpath, name)
            if not os.path.islink(path):
                continue
            try:
                with open(os.path.realpath(path), "rb") as handle:
                    if handle.read(4) != ELF_MAGIC:
                        continue
            except OSError:
                continue
            yield name, path


def elf_needed(path):
    """DT_NEEDED 列表（只有库名，没有路径）。"""
    code, out = run(["patchelf", "--print-needed", path])
    if code != 0:
        return []
    return [line.strip() for line in out.splitlines() if line.strip()]


def elf_uses_old_rpath(path):
    """这个 ELF 用的是老的 DT_RPATH（而不是 DT_RUNPATH）。

    RPATH 会被沿加载链继承、且优先于 LD_LIBRARY_PATH；我们只认"每个文件写自己的
    搜索路径"这套模型（DT_RUNPATH，见 docs/RELOCATION.md），所以遇到 RPATH 一律
    重写一次 —— patchelf 的 --set-rpath 默认写出 RUNPATH。
    """
    code, out = run(["readelf", "-d", path])
    if code != 0:
        return False
    return "(RPATH)" in out


def elf_rpath_entries(path):
    """DT_RUNPATH（或 DT_RPATH）的条目列表。"""
    code, out = run(["patchelf", "--print-rpath", path])
    if code != 0:
        return []
    return [piece for piece in out.strip().split(":") if piece]


def elf_expand_origin(entry, dir_name):
    """把 `$ORIGIN` / `${ORIGIN}` 换成文件所在目录；不是 ORIGIN 形式就原样返回。"""
    return entry.replace("${ORIGIN}", dir_name).replace("$ORIGIN", dir_name)


def dylib_id(path):
    """LC_ID_DYLIB；可执行文件与 MH_BUNDLE 没有，返回空串。"""
    code, out = run(["otool", "-D", path])
    if code != 0:
        return ""
    # otool -D 的头部是 `<路径> (architecture <arch>):`，universal 文件每个架构一行。
    # 没有 LC_ID_DYLIB 时它**只打头部**，于是「取第二行」会把文件名本身当成 id ——
    # universal 的 ollama / llama-server 就是这样被误判成「有绝对 id」，然后
    # install_name_tool -id 去改一个不存在的 id，--check 又按那个假 id 拒绝打包。
    # 头部一律以冒号结尾，跳过它们之后剩下的才是真 id。
    for line in out.splitlines():
        value = line.strip()
        if not value or value.endswith(":"):
            continue
        return value
    return ""


def references(path):
    """otool -L 里的依赖路径（不含首行的文件名）。"""
    code, out = run(["otool", "-L", path])
    if code != 0:
        return []
    refs = []
    for line in out.splitlines()[1:]:
        if not line.startswith((" ", "\t")):
            continue
        fields = line.split()
        if fields:
            refs.append(fields[0])
    return refs


def package_root(path, root):
    """0.1.0 起只有一种：<根>/Shore/<名>/<版本>（包与依赖同构）。

    MacWave 4.x 的 bin/<名>@<版本> 与 deps/<名>/<名>@<版本> 也认，好让旧 bottle 还能跑
    一遍重定位；判据是路径开头那一段。
    """
    rel = os.path.relpath(path, root)
    parts = rel.split(os.sep)
    if len(parts) >= 3 and parts[0] == "Shore":
        return os.path.join(*parts[:3])
    if len(parts) >= 3 and parts[0] == "deps":
        return os.path.join(*parts[:3])
    if len(parts) >= 2:
        return os.path.join(*parts[:2])
    return parts[0]


def iter_symlink_names(root):
    """树里指向 Mach-O 的符号链接，产出 (链接名, 链接路径)。

    为什么也要进索引：产物里引用的是 **soname**（`libz.1.dylib`），而真实文件叫
    `libz.1.2.13.dylib`，两者靠一层符号链接连起来。只按真实文件名建索引的话，
    `not provided by staging tree: libz.1.dylib` 会把每一个「带版本号的 dylib」
    都判成缺依赖 —— 而那是 conda 产物的常态。
    链接会被原样打进产物（tar 存的是链接本身），所以指向链接就是指向运行时可用的路径。
    """
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            path = os.path.join(dirpath, name)
            if not os.path.islink(path):
                continue
            target = os.path.realpath(path)
            try:
                with open(target, "rb") as handle:
                    if handle.read(4).hex() not in MAGICS:
                        continue
            except OSError:
                continue
            yield name, path


def build_index(root):
    """basename -> [绝对路径]；同名多份时留给调用方去按"同包优先"裁决。

    soname 与真实文件名都在里面：引用写哪个名字都能找到目标。
    """
    index = {}
    for path in iter_macho(root):
        index.setdefault(os.path.basename(path), []).append(path)
    for path in iter_elf(root):
        index.setdefault(os.path.basename(path), []).append(path)
    for name, path in iter_symlink_names(root):
        index.setdefault(name, []).append(path)
    for name, path in iter_elf_symlink_names(root):
        index.setdefault(name, []).append(path)
    return index


def rpath_dirs(file_path):
    """文件自己的 LC_RPATH 展开成目录列表（只算 @loader_path 与绝对路径）。

    @executable_path 取决于谁加载它，静态判定会误判，这里刻意不收。
    """
    found = []
    for rpath in rpaths(file_path):
        if rpath == "@loader_path" or rpath.startswith("@loader_path/"):
            found.append(os.path.normpath(loader_expand(file_path, rpath)))
        elif rpath.startswith("/"):
            found.append(os.path.normpath(rpath))
    return found


def pick_candidate(candidates, file_path, root, dirs=None):
    """同名多份时的裁决，顺序与 dyld 的搜索顺序一致，逐级收紧：

    1. 只有一个候选 —— 就是它；
    2. 和引用者同一个包（一个包里同名两次几乎不可能，留作兜底）；
    3. 和引用者**同一个目录** —— `@rpath/libmlx.dylib` 配 `LC_RPATH=@loader_path` 的情形；
    4. 落在引用者某条 LC_RPATH 指向的目录里；
    5. 仍有歧义才报错。

    为什么不能「同名就报错」：ollama 把 MLX 后端按版本分目录放
    （`mlx_metal_v3/libmlx.dylib`、`mlx_metal_v4/libmlx.dylib`），两个后端各自引用
    同名的 `libmlx.dylib`。只按 basename 找必然歧义，但那两个引用**本来就该各找各的**——
    报错会让这一整类包（ollama / xclogparser / mint）永远打不出来。
    """
    if len(candidates) == 1:
        return candidates[0], None

    mine = package_root(file_path, root)
    same = [c for c in candidates if package_root(c, root) == mine]
    if len(same) == 1:
        return same[0], None
    pool = same or candidates

    referrer_dir = os.path.normpath(os.path.dirname(file_path))
    same_dir = [c for c in pool if os.path.normpath(os.path.dirname(c)) == referrer_dir]
    if len(same_dir) == 1:
        return same_dir[0], None

    if dirs is None:
        dirs = rpath_dirs(file_path)
    if dirs:
        via_rpath = [c for c in pool if os.path.normpath(os.path.dirname(c)) in dirs]
        if len(via_rpath) == 1:
            return via_rpath[0], None

    listed = "\n".join("    " + os.path.relpath(c, root) for c in candidates)
    return None, f"{os.path.relpath(file_path, root)}: ambiguous dependency name, candidates:\n{listed}"


def plan(root, index):
    """算出要做的改动。返回 (actions, problems)。

    actions: [(file, kind, old, new)]，kind 是 "change" 或 "id"。
    problems: [(file, description)]，指无法安全处理的情况。
    """
    actions = []
    problems = []

    for path in iter_macho(root):
        current_id = dylib_id(path)
        dir_name = os.path.dirname(path)
        conda_libiconv = None

        for ref in references(path):
            if is_system(ref):
                # 系统库不动，只有一个例外：产物用的是 conda 那份 libiconv 才导出的
                # 符号（_libiconv*），而系统那份没有 —— 那种必须改指依赖树里的
                # libiconv，否则装完就是 "Symbol not found: _libiconv"。
                if ref != "/usr/lib/libiconv.2.dylib":
                    continue
                if conda_libiconv is None:
                    conda_libiconv = needs_conda_libiconv(path)
                if not conda_libiconv:
                    continue
            elif is_position_independent(ref, path):
                continue
            elif ref.startswith("/") and local_lookalike(ref, root):
                # 源码编的产物：绝对路径指向的是装完之后的位置，改写成相对
                rel = os.path.relpath(local_lookalike(ref, root), dir_name)
                actions.append((path, "change", ref, "@loader_path/" + rel))
                continue
            elif (ref.startswith("@rpath/libc++") or ref == "@rpath/libobjc.A.dylib") \
                    and os.path.basename(ref) not in index:
                # conda 的 C++ 产物把系统 libc++ 写成了 `@rpath/libc++.1.dylib`（它自己
                # 在构建 prefix 里放了一份 stub）。系统库里本来就有 `/usr/lib/libc++.1.dylib`，
                # 改指它即可 —— 留着 @rpath 形式，用户机上没有 rpath 可退，装完就炸。
                system_lib = "/usr/lib/" + os.path.basename(ref)
                actions.append((path, "change", ref, system_lib))
                continue
            elif (ref.startswith("@rpath/libswift")
                  and os.path.basename(ref) not in index):
                # macOS 12 起 Swift 运行库随系统走（在 dyld 共享缓存里），
                # 所以 `@rpath/libswift_Concurrency.dylib` 这类引用**不需要**包内提供，
                # dyld 自己会从缓存里解析。只有「树里确实没人提供它」时才放行 ——
                # 真有包自带 libswift*.dylib 时，仍然按正常规则改写成 @loader_path。
                continue
            if ref == current_id:
                continue

            candidates = index.get(os.path.basename(ref), [])
            if not candidates:
                problems.append((path, f"not provided by staging tree: {ref}"))
                continue

            target, error = pick_candidate(candidates, path, root)
            if error:
                problems.append((path, error))
                continue

            rel = os.path.relpath(target, dir_name)
            actions.append((path, "change", ref, "@loader_path/" + rel))

        if current_id and not is_position_independent_id(current_id):
            actions.append((path, "id", current_id, "@rpath/" + os.path.basename(path)))

        # 外来的 LC_RPATH 一律删。删之前先确认"删掉之后还有东西依赖它吗"：
        # `@rpath/<名>` 形式的引用会退回 RPATH 去找，若它只能靠这条外来 RPATH
        # 解析，删掉就是当场炸 —— 那种情况当 problem 报出来，宁可拒绝出包。
        own_rpaths = rpaths(path)
        for value in own_rpaths:
            mapped = local_lookalike(value, root) if value.startswith("/") else None
            if mapped and os.path.isdir(mapped):
                rel = os.path.relpath(mapped, dir_name)
                target = "@loader_path/" + rel
                # 改完和已有的某条指向同一目录时只删不加 —— 否则同一个文件里会出现两条
                # 等价 LC_RPATH（dyld 会都试一遍，纯浪费，也让 otool 输出难读）。
                # 比较要按**展开后的目录**来，不能比字符串：`@loader_path/` 与
                # `@loader_path/.` 是同一个地方，字面量却不相等。
                def same_place(candidate, want=mapped):
                    if candidate == "@loader_path" or candidate.startswith("@loader_path/"):
                        expanded = loader_expand(path, candidate)
                    elif os.path.isabs(candidate):
                        expanded = candidate
                    else:
                        return False
                    return os.path.normpath(expanded) == os.path.normpath(want)
                actions.append((path, "rpath", value,
                                None if any(same_place(old) for old in own_rpaths) else target))
        foreign = [value for value in own_rpaths
                   if is_foreign_rpath(value) and not local_lookalike(value, root)]
        if foreign:
            keep = [value for value in own_rpaths
                    if not is_foreign_rpath(value) or local_lookalike(value, root)]
            orphans = [ref for ref in rpath_references(path)
                       if not any(rpath_resolvable(path, value, os.path.basename(ref))
                                  for value in keep)]
            for ref in orphans:
                problems.append((path, f"{ref} resolves only through a foreign LC_RPATH "
                                       f"({foreign[0]}) that has to be removed"))
            if not orphans:
                for value in foreign:
                    actions.append((path, "rpath", value, None))

    return actions, problems

def plan_elf(root, index):
    """算出 ELF 的 RUNPATH 改写。返回 (actions, problems)。

    actions: [(file, "set_rpath", 旧值, 新值)]；problems 与 plan() 同一个形状。
    """
    actions = []
    problems = []

    for path in iter_elf(root):
        dir_name = os.path.dirname(path)
        original = elf_rpath_entries(path)

        # 1. 保留已有的相对项（`$ORIGIN` 形式）；绝对路径一律丢掉 —— 要么是 conda 的
        #    构建机前缀（用户机上不存在），要么是写死的安装根（换个位置就找不到）。
        keep, keep_dirs = [], []
        for entry in original:
            if not (entry.startswith("$ORIGIN") or entry.startswith("${ORIGIN}")):
                continue
            expanded = os.path.normpath(elf_expand_origin(entry, dir_name))
            if not os.path.isdir(expanded) or expanded in keep_dirs:
                continue
            keep.append("$ORIGIN" if expanded == dir_name
                        else "$ORIGIN/" + os.path.relpath(expanded, dir_name))
            keep_dirs.append(expanded)

        # 2. 每个非系统的 DT_NEEDED 都在 staging 树里找到提供者，把它的目录补进搜索路径。
        for name in elf_needed(path):
            if is_system_elf(name):
                continue
            candidates = index.get(name, [])
            if not candidates:
                problems.append((path, f"not provided by staging tree: {name}"))
                continue
            target, error = pick_candidate(candidates, path, root, dirs=keep_dirs)
            if error:
                problems.append((path, error))
                continue
            target_dir = os.path.normpath(os.path.dirname(target))
            if target_dir in keep_dirs:
                continue
            keep_dirs.append(target_dir)
            keep.append("$ORIGIN" if target_dir == dir_name
                        else "$ORIGIN/" + os.path.relpath(target_dir, dir_name))

        if keep != original or elf_uses_old_rpath(path):
            actions.append((path, "set_rpath", ":".join(original), ":".join(keep)))

    return actions, problems


def apply_actions(actions, sign):
    """执行改动；返回失败列表。同一个文件的多条改动合成一次 install_name_tool。"""
    by_file = {}
    for file_path, kind, old, new in actions:
        by_file.setdefault(file_path, []).append((kind, old, new))

    failures = []
    for file_path in sorted(by_file):
        items = by_file[file_path]
        if items and items[0][0] == "set_rpath":
            # ELF：RUNPATH 是整条替换的（没有"逐条增删"的语义）
            new_value = items[-1][2]
            result = subprocess.run(["patchelf", "--set-rpath", new_value, file_path],
                                    capture_output=True, text=True, errors="replace")
            if result.returncode != 0:
                reason = result.stderr.strip().splitlines()
                failures.append((file_path, reason[0] if reason else "patchelf failed"))
            continue

        argv = ["install_name_tool"]
        for kind, old, new in by_file[file_path]:
            if kind == "change":
                argv += ["-change", old, new]
            elif kind == "rpath":
                # new 为 None = 删掉这条外来 RPATH；有 new = 改写成相对路径。
                # 改写必须先删后加：同一条路径已经存在时 `-add_rpath` 会失败。
                argv += ["-delete_rpath", old]
                if new is not None:
                    argv += ["-add_rpath", new]
            else:
                argv += ["-id", new]
        argv.append(file_path)

        result = subprocess.run(argv, capture_output=True, text=True, errors="replace")
        if result.returncode != 0:
            reason = result.stderr.strip().splitlines()
            failures.append((file_path, reason[0] if reason else "install_name_tool failed"))
            continue

        if sign:
            result = subprocess.run(
                ["codesign", "--force", "--sign", "-", file_path],
                capture_output=True, text=True, errors="replace",
            )
            if result.returncode != 0:
                failures.append((file_path, "codesign failed"))

    return failures


def main(argv):
    if len(argv) < 2 or argv[1] in ("-h", "--help"):
        print("usage: relocate_rpath.py <stage-dir> [--check] [--no-sign]")
        return 2 if len(argv) < 2 else 0

    root = os.path.abspath(argv[1])
    check_only = "--check" in argv[2:]
    sign = "--no-sign" not in argv[2:]

    if not os.path.isdir(root):
        print(f"🌊 Error: stage directory not found: {root}")
        return 1

    index = build_index(root)
    actions, problems = plan(root, index)
    elf_actions, elf_problems = plan_elf(root, index)
    actions += elf_actions
    problems += elf_problems

    for path, description in problems:
        print(f"🌊 Error: {os.path.relpath(path, root)}: {description}")
    if problems:
        print("🌊 Refusing to continue: every reference must resolve inside the staging tree.")
        return 1

    unsigned = [path for path in iter_macho(root) if not is_signed(path)]

    if check_only:
        if actions or unsigned:
            if actions:
                print(f"🌊 Not position-independent: {len(actions)} absolute reference(s)/identifier(s)")
                for file_path, kind, old, _new in actions[:20]:
                    print(f"🌊   {os.path.relpath(file_path, root)}: {kind} {old}")
            if unsigned:
                print(f"🌊 Unsigned Mach-O: {len(unsigned)} file(s) (dyld refuses those on Apple silicon)")
                for file_path in unsigned[:20]:
                    print(f"🌊   {os.path.relpath(file_path, root)}")
            return 1
        print(f"🌊 OK: all Mach-O/ELF files are position-independent ({root})")
        return 0

    if not actions and not unsigned:
        print(f"🌊 Already position-independent and signed, nothing to do ({root})")
        return 0

    # 只差签名的那批：没有引用要改，但 arm64 上不签就不能加载
    if unsigned and sign:
        print(f"🌊 Signing {len(unsigned)} unsigned Mach-O file(s)")
        for path in unsigned:
            if not is_signed(path) and subprocess.run(
                    ["codesign", "--force", "--sign", "-", path],
                    capture_output=True).returncode != 0:
                print(f"🌊 Error: codesign failed: {os.path.relpath(path, root)}")
                return 1

    failures = apply_actions(actions, sign)
    for path, reason in failures:
        print(f"🌊 Error: {os.path.relpath(path, root)}: {reason}")

    if failures:
        print("🌊 Failed: the artifact would not load at runtime. It was most likely built")
        print("🌊 without header space (no -headerpad_max_install_names) for the longer path.")
        return 1

    touched = len({file_path for file_path, _kind, _old, _new in actions})
    print(f"🌊 Relocated {touched} file(s) to relative paths "
          f"(@loader_path / $ORIGIN; Mach-O signed: {'yes' if sign else 'no'})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
