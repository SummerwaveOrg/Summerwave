#!/usr/bin/env python3

# prepare_bottle.py
# 把一个上游原样搬运的产物重打成「构建时就重定位好」的 prebuilt 产物。
#
# 为什么需要它：Deps / 一部分 Bottle 的字节与上游一致（conda、上游 release），
# 它们的引用是 `@rpath/<名>` + `LC_RPATH=@loader_path/../lib/` —— 装完之后库在
# `Shore/<名>/<版本>/lib/` 下，那串 rpath 解析不到，所以必须改写。
# 本脚本在**服务端**把这一步做掉，产物里就是显式的 `@loader_path/../../<名>/<版本>/lib/...`，
# 客户端只剩「下载 + 解包」——运行时不再改字节，也就不再需要 `wave transfer`。
#
# 布局必须是运行时布局（0.1.0 起包与依赖同构，见 config/configpaths.py）：
#
#     <stage>/Shore/<名>/<版本>/...            软件包与依赖都在这里
#
# 于是相对路径在用户机上同样成立（安装根写死也不受影响：全相对）。
#
# 用法：
#   python3 scripts/prepare_bottle.py --kind deps --name libidn2 --version 2.3.8
#   python3 scripts/prepare_bottle.py --kind pkg  --name htop   --version 3.5.3 --arch arm64
#
# 只下载、重打、打印结果；**不上传、不改索引**。打印出来的就是需要写进记录的三行：
#   sha256、file、relocated: "loader_path"（外加 install: "tree"）。
#
# 索引记录默认从本地 infosource 检出读（--infosource 指定，默认 ~/Projects/SummerwaveOrg/SeaLane），
# 产物默认从镜像站取（与客户端同一组环境变量）。

import argparse
import bz2
import gzip
import hashlib
import os
import re
import lzma
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from pathlib import Path
from urllib.parse import quote, unquote

REPO = Path(__file__).resolve().parent.parent
RELOCATE = REPO / "scripts" / "relocate_rpath.py"
sys.path.insert(0, str(REPO / "scripts"))
import components  # noqa: E402

components.add_to_sys_path()

import domains  # noqa: E402  —— 产物命名只此一份（与客户端同一个函数）
# 平台标签与客户端同源（config/platforminfo.bottle_tag），不在这里再抄一份词表。
import platforminfo  # noqa: E402
import stage_audit  # noqa: E402  —— 上传前的体检与冒烟（上游产物同样要过）
DEFAULT_INFOSOURCE = Path.home() / "Projects" / "SummerwaveOrg" / "SeaLane"
MARKER = "_RELOCATED"


# -------------------- 索引 --------------------

def record_path(infosource, kind, arch, name, version, os_name=None):
    # 0.1.0 起索引是单一命名空间：包与依赖同一个目录结构，平台标签编在记录名里。
    # kind 只用来区分「这条记录是包还是依赖」，不再影响落盘位置。
    tag = platforminfo.bottle_tag(arch, os_name=os_name)
    return infosource / name / f"_{name}@{version}.{tag}"


def parse_fields(text):
    # infosource 的简易 DSL，与客户端 pkg/pkginfohelper 的 parse_common_fields 同一套规则：
    # 行内第一个引号前有 `字段:` 就开一个新字段；否则这一行是上一个字段的续行
    # （`deps:` 就是这样跨多行的，漏了续行会把依赖边丢掉）。
    fields = {}
    current = None
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        head = line.split('"', 1)[0]
        if ':' in head:
            current = head.split(':', 1)[0].strip()
            values = [part.strip('"') for part in line[len(head):].split('"') if part.strip('"')]
            fields.setdefault(current, [])
            fields[current].extend(values)
        elif current and line.startswith('"'):
            fields[current].append(line.strip('"'))
    return {key: "\n".join(values) for key, values in fields.items()}


def read_record(infosource, kind, arch, name, version, os_name=None):
    path = record_path(infosource, kind, arch, name, version, os_name=os_name)
    if not path.is_file():
        sys.exit(f"🌊 Error: no index record at {path}")
    return parse_fields(path.read_text(encoding="utf-8"))


def dep_list(fields):
    raw = fields.get("deps", "")
    return [line.strip() for line in raw.splitlines() if line.strip()]


# -------------------- 取产物 --------------------

def domain(kind):
    name = "SUMMERWAVE_BOTTLE_DOMAIN" if kind == "pkg" else "SUMMERWAVE_DEPS_DOMAIN"
    base = os.environ.get(name, "").rstrip("/")
    if not base:
        sys.exit(f"🌊 Error: {name} is not set; point it at a mirror or leave the tool to "
                 f"download from the record's url (not implemented yet)")
    return base


def legacy_stored_name(name, version, arch, filename):
    """MacWave 4.x 时代存在 Bottle/Deps Release 里的名字：<名>@<版本>.<架构><扩展名>。

    0.1.0 的产物名换了（带完整瓶子标签），但**旧资产还在**能被这里取件 ——
    重编不依赖任何人先改名。
    """
    for marker in (".tar.xz", ".tar.bz2", ".tar.gz", ".conda", ".zip"):
        if filename.endswith(marker):
            ext = marker
            break
    else:
        ext = os.path.splitext(filename)[1]
    return f"{name}@{version}.{arch}{ext}"


def repacked_name(name, version, arch, os_name=None):
    """重打之后的产物名：<名>@<版本>.<os>-<arch>.tar.bz2（repack 只出 bz2）。

    os_name 不传时按宿主推断（macOS 上就是 macos），所以老用法完全不变。
    """
    out = f"{name}@{version}.{platforminfo.bottle_tag(arch, os_name=os_name)}.tar.bz2"
    # 与客户端拼地址用的是同一个函数，这里当场对齐 —— 一旦两边漂了，宁可在打包时炸
    assert domains.payload_filename(name, version, arch, out, os_name=os_name) == out, out
    return out


def extension_of(filename):
    for marker in (".tar.zst", ".tar.xz", ".tar.bz2", ".tar.gz", ".conda", ".zip"):
        if filename.endswith(marker):
            return marker
    return os.path.splitext(filename)[1]


def candidate_sources(kind, name, version, arch, fields, source, os_name=None):
    """可能存着我们这份字节的地方，按可信度排好。

    为什么不止一个：索引记录里的 `sha256` 描述的是**我们发布的那个文件**，而
    `file:` 记的是**上游**文件名（客户端靠它推扩展名）。两者不是同一个名字 ——
    历史上 `prepare_bottle` 一次就把记录从上游名改成了重打包的 `.tar.bz2`，
    于是「再跑一遍」没有唯一入口可猜。这里把可能的名字都列出来，用 sha256 挑出对的那份：
    对得上就用，对不上就换下一个。sha256 一直在校验，所以猜名字不降低安全性。
    """
    ext = extension_of(fields.get("file", ""))
    tag = platforminfo.bottle_tag(arch, os_name=os_name)
    storage = [
        f"{name}@{version}.{arch}.tar.bz2",     # prepare_bottle 曾经产出的名字
        f"{name}@{version}.{tag}.tar.bz2",      # 0.1.0 改名之后
        f"{name}@{version}.{arch}{ext}",        # 字节原样搬运的旧名字
        f"{name}@{version}.{tag}{ext}",         # 字节原样搬运的新名字
    ]
    candidates = []
    base = os.environ.get("SUMMERWAVE_BOTTLE_DOMAIN" if kind == "pkg" else "SUMMERWAVE_DEPS_DOMAIN", "").rstrip("/")
    if base and source in ("auto", "storage"):
        for stored in dict.fromkeys(storage):        # dict 保序 + 去重
            candidates.append((f"{base}/{name}/{quote(stored)}", stored))
    url = fields.get("url", "")
    if url.startswith("https://") and source in ("auto", "upstream"):
        candidates.append((url, url.split("/")[-1]))
    return candidates


def fetch(kind, name, version, arch, fields, work, source="auto", cache=None, os_name=None):
    """取一份「索引里写的 sha256」对应的字节。

    source=auto     ：先问我们自己的存储（按几个可能的名字试），再回记录里的 url。
    source=storage  ：只问存储。
    source=upstream ：只回上游（字节原样搬运的记录才是同一次哈希）。
    """
    filename = fields.get("file")
    if not filename:
        sys.exit(f"🌊 Error: record for {name}@{version} has no file field")
    expect = fields.get("sha256", "")
    if not expect:
        sys.exit(f"🌊 Error: record for {name}@{version} has no sha256; cannot verify")

    candidates = candidate_sources(kind, name, version, arch, fields, source, os_name=os_name)
    if not candidates:
        sys.exit(f"🌊 Error: no source for {name}@{version} "
                 f"(set SUMMERWAVE_BOTTLE_DOMAIN / SUMMERWAVE_DEPS_DOMAIN, or the record needs a url)")

    for url, basename in candidates:
        out = (cache or work) / f"{name}@{version}.{arch}-{basename}"
        if out.is_file():
            if hashlib.sha256(out.read_bytes()).hexdigest() == expect:
                print(f"🌊 cached  {out.name}")
                return out, filename
            out.unlink()
        print(f"🌊 fetching {url[:120]}", flush=True)
        if not download_to(url, out):
            continue
        if hashlib.sha256(out.read_bytes()).hexdigest() == expect:
            return out, filename
        out.unlink(missing_ok=True)

    sys.exit(f"🌊 Error: none of the {len(candidates)} candidate(s) matched sha256 {expect[:12]}… "
             f"for {name}@{version}.{arch}")


# GitHub release 资产的规范地址：`…/releases/download/<tag>/<file>`。
# 取件的上限。必须设：`gh release download` 与 curl 都没有默认超时，一个卡住的
# 连接会把整批重打永久挂在那里 —— 实测遇上过（flyctl 的包在 10 分钟里一动不动，
# 而批处理只是「在等」）。
FETCH_TIMEOUT = 900

GH_RELEASE_RE = re.compile(
    r"^https://github\.com/(?P<owner>[^/]+)/(?P<repo>[^/]+)/releases/download/"
    r"(?P<tag>[^/]+)/(?P<asset>.+)$")


def download_to(url, out):
    """把 url 取到 out，成功返回 True。

    GitHub 的 release 资产优先走 `gh release download`：它先打 api.github.com 拿重定向，
    完全不碰 github.com 这个域名。实测同一条链路里 `github.com:443` 十次有三次超时
    （校园网与家宽都会掐它），而 api 一直通 —— 批量重打时那三次就是一整批失败。

    `gh` 不可用、或地址不是 GitHub release 形态时回落 curl，行为与以前完全一致。
    """
    out.parent.mkdir(parents=True, exist_ok=True)
    match = GH_RELEASE_RE.match(url)
    if match and shutil.which("gh"):
        asset = unquote(match.group("asset"))
        try:
            result = subprocess.run(
                ["gh", "release", "download", unquote(match.group("tag")),
                 "-R", f"{match.group('owner')}/{match.group('repo')}",
                 "-p", asset, "-D", str(out.parent), "--clobber"],
                capture_output=True, timeout=FETCH_TIMEOUT)
        except subprocess.TimeoutExpired:
            print(f"🌊   gh timed out after {FETCH_TIMEOUT}s; falling back to curl",
                  file=sys.stderr)
            result = None
        if result is not None and result.returncode == 0:
            produced = out.parent / asset
            if produced.is_file():
                if produced != out:
                    produced.replace(out)
                return True
    return subprocess.run(
        ["curl", "-fsSL", "--http1.1", "--retry", "3",
         "--max-time", str(FETCH_TIMEOUT), "-o", str(out), url]).returncode == 0


# -------------------- 解包 / 打包 --------------------

def _extract_zstd_tar(member, dest):
    """解 `.tar.zst`，按「依赖越少越好」的顺序试：

      1. `tarfile.open()` —— Python 3.14 起 tarfile 自己认 zstd（PEP 784），零外部依赖；
      2. `compression.zstd` + tarfile —— 3.14 的构建里 tarfile 没接上时兜底；
      3. `tar --zstd` —— GNU tar ≥ 1.31，以及 macOS 的 bsdtar；
      4. `zstd -dc | tar -x` —— 老 GNU tar 只能靠外部命令（1.31 之前不认 --zstd）。

    以前这里只走第 3、4 步，而且 `extract()` 根本没把 `.tar.zst` 路由过来 ——
    打包机是 Python 3.10 时 `tarfile.open()` 直接抛异常，表现为 ollama 的
    Linux 产物永远打不出来（issue #14）。现在两条路都接上了。

    流式管道而不是先把整个 tar 落盘：ollama 的 Linux 产物解压后接近 1 GB。
    """
    try:
        with tarfile.open(member) as archive:
            archive.extractall(dest)
        return True
    except Exception:
        pass

    try:
        from compression import zstd  # 3.14+；老 Python 上直接跳过
    except ImportError:
        zstd = None
    if zstd is not None:
        try:
            with zstd.open(str(member), "rb") as raw:
                with tarfile.open(fileobj=raw, mode="r|") as archive:
                    archive.extractall(dest)
            return True
        except Exception:
            pass

    for argv in (["/usr/bin/tar", "--zstd"],
                 ["tar", "--zstd"],
                 ["tar", "--use-compress-program=unzstd"]):
        if "/" in argv[0] and not os.path.exists(argv[0]):
            continue
        done = subprocess.run([*argv, "-xf", str(member), "-C", str(dest)],
                              capture_output=True)
        if done.returncode == 0:
            return True

    for decompressor in (["zstd", "-dc"], ["unzstd", "-c"], ["/usr/bin/zstd", "-dc"]):
        binary = decompressor[0] if "/" in decompressor[0] else shutil.which(decompressor[0])
        if not binary or not os.path.exists(binary):
            continue
        with subprocess.Popen([binary, *decompressor[1:], str(member)],
                              stdout=subprocess.PIPE) as decoder:
            tar_rc = subprocess.run(["tar", "-xf", "-", "-C", str(dest)],
                                    stdin=decoder.stdout).returncode
            decoder.stdout.close()
            decoder.wait()
        if tar_rc == 0 and decoder.returncode == 0:
            return True
    return False


def restore_zip_modes(path, dest):
    """按 zip 里记的权限位还原执行位与符号链接。

    Python 的 `ZipFile.extractall()` **只写内容、不还原 mode** —— 而 zip 是存了
    mode 的（`external_attr >> 16`）。上游用 `zip -X` 或任何正常工具打的包都会带
    0555 / 0755，解出来却一律是 0644，于是静态闸门报「bin/ 下没有执行位」，
    装到用户机上则是 `Permission denied`。protoc 36.2 的 `bin/protoc` 就这样被拦下
    （2026-12-03）。

    zip 里的符号链接（`S_IFLNK`）同样只被 `extractall()` 写成「内容为链接目标的
    普通文件」。V 的 macOS 包就靠 `thirdparty/tcc/lib/libgc.dylib -> libgc.1.dylib`
    这类链接才能用自带的 tcc，所以这里一并还原。

    只还原普通文件的权限，且只取低 9 位：setuid/setgid 位一律丢掉 —— 从外部归档里
    继承特权位不是这里该做的事。绝对链接照原样还原，由静态闸门决定要不要拒。
    """
    try:
        archive = zipfile.ZipFile(path)
    except (OSError, zipfile.BadZipFile):
        return
    with archive:
        for member in archive.infolist():
            raw_mode = member.external_attr >> 16
            if not raw_mode or member.is_dir():
                continue
            target = Path(dest) / member.filename
            if raw_mode & 0o170000 == 0o120000:
                try:
                    link = archive.read(member).decode("utf-8", "surrogateescape")
                except (OSError, zipfile.BadZipFile):
                    continue
                if target.is_symlink() or target.exists():
                    target.unlink()
                target.parent.mkdir(parents=True, exist_ok=True)
                try:
                    os.symlink(link, target)
                except OSError:
                    continue
                continue
            mode = raw_mode & 0o777
            if not mode:
                continue
            if target.is_symlink() or not target.is_file():
                continue
            try:
                target.chmod(mode)
            except OSError:
                continue


# 会产生「一棵树」的产物后缀。其余的（裸二进制、单文件压缩）都是一个文件，
# 落盘名要按 bin_name 来 —— 见 payload_landing_name()。
ARCHIVE_SUFFIXES = (".tar.zst", ".tzst", ".tar", ".tar.xz", ".tar.bz2", ".tar.gz",
                    ".tgz", ".tbz2", ".txz", ".zip", ".conda")


def payload_landing_name(payload_name, upstream_name, bin_name):
    """单文件产物落盘时该叫什么。

    **压缩包用上游名，单文件用 bin_name。** 上游名（记录里的 `file:`）对压缩包是
    "有什么意义都没有"（成员名由归档决定），对单文件却是错的：客户端按
    `<根>/Shore/<名>/<版本>/<bin_name>` 认程序（depsmanager.sh 挑程序的第一条规则），
    按上游名落地（jq 是 `jq-macos-arm64`）就会在**每次**安装时打一句

        Warning: No file named 'jq' found, using jq-macos-arm64.

    明明是我们自己的产物，看着却像包装缺陷 —— 2026-12-13 用户在 macOS 与 Linux
    两台机器上各看到一次。
    """
    if payload_name.endswith(ARCHIVE_SUFFIXES):
        return upstream_name
    return bin_name or upstream_name


def bin_name_of(infosource, name):
    """索引里这条包对外暴露的命令名。

    `bin_name` 只在 `_<名>@common` 里，版本记录里没有。读不到就退回包名 ——
    索引里 227/227 都是同名，但客户端认的是 bin_name，所以以它为准。
    """
    common = infosource / name / f"_{name}@common"
    try:
        fields = parse_fields(common.read_text(encoding="utf-8"))
    except OSError:
        return name
    return fields.get("bin_name") or name


def extract(path, dest, name_hint=None):
    # name_hint 是产物落盘时用的名字（见 payload_landing_name）。单文件产物必须给
    # 它一个名字：下载缓存的临时名是 `<名>@<版本>.<arch>-<上游名>`，直接落盘会让
    # 用户看到 `Shore/jq/1.8.2/jq@1.8.2.arm64-jq-linux-arm64` 这种东西。
    name = path.name
    # `.tgz` / `.tbz2` / `.txz` 是同一种东西的短写法，而 `tarfile` 按内容认格式、不看后缀，
    # 所以这里必须把后缀也列全：漏掉 `.tgz` 的后果是**整个压缩包被原样拷进 stage**，
    # 重打出来的产物里躺着一个压缩包（cloudflared 就是这样），而 relocate 看不见它、
    # 闸门也不报错 —— 装到用户机上才发现是个空壳。
    # `.tar`（不压缩）也在内：漏掉它的后果同样是「整个压缩包被原样拷进 stage」，
    # 而且更隐蔽 —— 上游发的是 .tar，我们的产物里就躺着一个 tar，客户端把那个 tar
    # 当二进制装上去，运行时报 `cannot execute binary file`（格式测试的十个夹具
    # 就是这么坏的：test_bin.tar 里解出来是个 tar，不是脚本）。
    if name.endswith((".tar.zst", ".tzst")):
        # 不能走下面的 tarfile.open(path)：Python < 3.14 的 tarfile 不认 zstd。
        if not _extract_zstd_tar(path, dest):
            sys.exit(f"🌊 Error: cannot unpack {path.name}: no zstd support.\n"
                     "   Need Python 3.14+ (tarfile handles zstd natively), GNU tar >= 1.31,\n"
                     "   or a `zstd`/`unzstd` command on PATH.")
        return
    if name.endswith((".tar", ".tar.xz", ".tar.bz2", ".tar.gz",
                      ".tgz", ".tbz2", ".txz")):
        with tarfile.open(path) as archive:
            archive.extractall(dest)
        return
    if name.endswith(".zip"):
        with zipfile.ZipFile(path) as archive:
            archive.extractall(dest)
        restore_zip_modes(path, dest)
        return
    if name.endswith(".conda"):
        # .conda = zip 里装着 pkg-*.tar.zst（Python 3.14+ 的 compression.zstd 能解）
        #
        # 解出来的成员**必须放在 stage 之外**：`dest.parent` 是
        # `stage/Shore/<名>/`，把 zip 内容摊在那里就等于往产物里塞了一堆
        # `pkg-*.tar.zst` / `metadata.json`。openssl 3.6.5 就是这么被闸门拦下的 ——
        # 那堆文件里还带着没替换的 conda 占位前缀。用临时目录，解完就删。
        inner = Path(tempfile.mkdtemp(prefix="conda-members-"))
        try:
            with zipfile.ZipFile(path) as archive:
                archive.extractall(inner)
            # `.conda` 里有两个成员：`pkg-*.tar.zst`（真正的产物）与 `info-*.tar.zst`
            # （包元数据）。两个都要解 —— 只解第一个会把产物解成空树，而空树「检查通过」，
            # 于是被误判为 already-prebuilt（2026-11-26 踩过）。
            members = sorted(p for p in inner.iterdir() if p.name.endswith(".tar.zst"))
            if not members:
                sys.exit(f"🌊 Error: {path.name} has no .tar.zst member")
            for member in members:
                # Python 3.14+ 自带 compression.zstd，不必指望 bsdtar 编进了 zstd
                # （macOS 自带的 libarchive 没有，`tar --zstd` 直接报错）。
                try:
                    from compression import zstd  # noqa: PLC0415
                except ImportError:
                    zstd = None
                if zstd is not None:
                    try:
                        with zstd.open(member, "rb") as stream, tarfile.open(fileobj=stream) as archive:
                            archive.extractall(dest)
                        continue
                    except Exception:  # noqa: BLE001 —— 落到下面的 bsdtar 再试
                        pass
                if not _extract_zstd_tar(member, dest):
                    sys.exit(f"🌊 Error: cannot extract {member.name} (no tar here handles zstd)")
        finally:
            shutil.rmtree(inner, ignore_errors=True)
        return
    # 单文件压缩（`ffmpeg-darwin-arm64.gz`、CI 夹具 `test_bin.bz2`）：**没有成员名**，
    # 解出来的名字只能从文件名推 —— 去掉压缩后缀就是目标名，与上游发布习惯一致。
    single = next((s for s in (".gz", ".xz", ".bz2")
                   if name.endswith(s) and not name.endswith(
                       (".tar.gz", ".tgz", ".tar.xz", ".txz", ".tar.bz2", ".tbz2"))), None)
    if single:
        dest.mkdir(parents=True, exist_ok=True)
        base = name_hint or name
        if base.endswith(single):
            base = base[: -len(single)]
        opener = {".gz": gzip.open, ".xz": lzma.open, ".bz2": bz2.open}[single]
        out_path = dest / base
        with opener(path, "rb") as src, open(out_path, "wb") as out:
            shutil.copyfileobj(src, out)
        # 单文件产物按定义就是可执行文件；缓存里的上游下载件是 0644，不补这一下
        # 归档成员也没有执行位（scala-cli 的 .gz 就这样），静态闸门与冒烟都会跳过它。
        out_path.chmod(0o755)
        return
    out_path = dest / (name_hint or name)
    shutil.copy2(path, out_path)
    # 裸二进制（oh-my-posh 的 posh-darwin-arm64 这类）同样是 0644 下载件，补上执行位。
    out_path.chmod(0o755)

def parse_has_prefix(path):
    entries = []
    if not path.is_file():
        return entries
    for line in path.read_text(errors="replace").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) == 3:
            placeholder, mode, relative = parts
        elif len(parts) == 2:          # 老格式：省略 mode，默认 text
            placeholder, relative = parts
            mode = "text"
        else:
            continue
        entries.append((placeholder, mode, relative))
    return entries


# has_prefix 点不到的那种占位符：长度不同、嵌在编译期烘进去的构建元数据里
# （openssl 4.1.1 的 libcrypto 里 `compiler:` 那行就带着 `-I<旧前缀>/_h_env_placehold…`）。
_PLACEHOLDER_RUN = re.compile(rb"[^\x00\s\"']*_h_env_placehold\w*")


def _scrub_leftover_placeholders(data, replacement):
    """把剩下的「路径 + 占位符游程」整段换成 replacement，保持长度不变（补 NUL）。"""
    out = bytearray(data)
    for match in _PLACEHOLDER_RUN.finditer(data):
        start, stop = match.span()
        piece = replacement[: stop - start]
        out[start:stop] = piece + b"\x00" * (stop - start - len(piece))
    return bytes(out)


def _replace_placeholder(data, needle, replacement):
    """把 data 里所有 needle 换成 replacement，**保持文件长度不变**。

    为什么不能简单地「前缀 + NUL 补齐」：conda 的占位符常常不是一条独立的字符串，
    而是和真正的值拼在一起的同一条 C 字符串 —— ncurses 就是这样烤进去的：

        <占位符>/share/terminfo\\0

    在前缀后面补 NUL，C 字符串就在这里截断，后缀 `/share/terminfo` 被吃掉，
    编译进去的默认 terminfo 目录变成一个没有 terminfo 的目录。症状是所有 Shore
    里的 ncurses 消费者（tmux、htop、python 的 readline）都退化成哑终端：
    `Cannot read termcap database; using dumb terminal settings.`
    而且这种字符串没有任何地方会报错，只能靠跑起来才发现。

    所以：找到占位符所在那条字符串的右界（它后面第一个 NUL），把「前缀 + 剩余后缀」
    整体左移贴紧，NUL 补在这条字符串的末尾。长度不变、后缀不丢。
    """
    out = bytearray(data)
    start = 0
    while True:
        i = data.find(needle, start)
        if i < 0:
            return bytes(out)
        end = i + len(needle)
        # 右界：占位符之后第一个 NUL 就是这条字符串的结尾。找不到就当成独立字符串。
        stop = data.find(b"\x00", end)
        if stop < 0:
            stop = end
        shifted = replacement + data[end:stop]
        span = stop - i
        out[i:stop] = shifted + b"\x00" * (span - len(shifted))
        start = end


def _resign_if_macho(path, data):
    """has_prefix 的 binary 改写会破坏 Mach-O 签名。arm64 的 dyld 遇到签名无效的库
    不会报错，而是把加载卡在 amfid 评估里 —— 表现为 `--version` 永远不返回。所以
    内容一旦改过，必须立刻重签。"""
    if not stage_audit._is_macho(data[:4]):
        return
    rc = subprocess.run(["codesign", "--force", "--sign", "-", str(path)],
                        capture_output=True).returncode
    if rc != 0:
        sys.exit(f"🌊 Error: codesign failed after rewriting {path.name}; "
                 "the signature no longer matches the bytes")


def apply_has_prefix(target, install_prefix):
    """把 info/has_prefix 列出的占位符换成安装后的绝对路径。返回 (改动数, 遗留列表)。"""
    entries = parse_has_prefix(target / "info" / "has_prefix")
    if not entries:
        return 0, []

    prefix_bytes = install_prefix.encode()
    touched = 0
    leftovers = []
    for placeholder, mode, relative in entries:
        path = target / relative
        if not path.is_file() or path.is_symlink():
            continue
        needle = placeholder.encode()
        if mode == "binary":
            data = path.read_bytes()
            if needle not in data:
                continue
            # 同长度替换：前缀左移贴紧后缀，NUL 补在字符串末尾（见 _replace_placeholder）
            if len(prefix_bytes) > len(needle):
                leftovers.append(f"{relative}（前缀比占位符长，binary 模式放不下）")
                continue
            data = _replace_placeholder(data, needle, prefix_bytes)
            path.write_bytes(data)
            touched += 1
            _resign_if_macho(path, data)
            continue

        text = path.read_text(errors="surrogateescape")
        if needle.decode() not in text:
            continue
        if mode == "script":
            # shebang 只在首行；其余行里的前缀属于同一件事，一起换也无害
            text = text.replace(needle.decode(), install_prefix)
        else:
            text = text.replace(needle.decode(), install_prefix)
        path.write_text(text, errors="surrogateescape")
        touched += 1
        # text 模式理论上不该碰到 Mach-O，但 has_prefix 是上游写的，我们不能指望它
        # 分类正确：真碰上了就是改了字节没重签，装完直接 SIGKILL。
        _resign_if_macho(path, path.read_bytes())

    # 复查：has_prefix 点过名的文件里不许再有占位符
    for placeholder, _mode, relative in entries:
        path = target / relative
        if not path.is_file() or path.is_symlink():
            continue
        data = path.read_bytes()
        if placeholder.encode() in data:
            leftovers.append(relative)
            continue
        if b"_h_env_placehold" in data:
            # 还有**另一套长度**的占位符（openssl 4.1.1 的 libcrypto 把编译命令记在
            # 二进制里，那串 `-I<旧前缀>/_h_env_placehold…` 与 has_prefix 给的不是
            # 同一条）。它是构建元数据、运行时不读 —— 整段换成安装前缀并补 NUL。
            scrubbed = _scrub_leftover_placeholders(data, prefix_bytes)
            path.write_bytes(scrubbed)
            _resign_if_macho(path, scrubbed)
    return touched, leftovers


def install_root():
    """安装根（写死的那个，构建时就能算）。"""
    base = os.environ.get("MACWAVE_PREBUILT_PREFIX_ROOT", "")
    if not base:
        base = platforminfo.default_prefix()
    return base.rstrip("/")


def install_prefix_for(kind, name, version):
    """安装后的绝对路径：<安装根>/Shore/<名>/<版本>（根写死，所以构建时就能算）。"""
    return f"{install_root()}/Shore/{name}/{version}"


# 解压 staging 之后、打包之前，产物里绝不能出现「本次解压用的临时路径」——
# 那个目录在打包结束就被删掉，产物里一旦写进它，用户机上就是一条死路
# （典型症状：跑起来才 "Library not loaded"，或者 .pc / wrapper 指向不存在的目录）。
# 判据是**我们自己这一轮的 work/stage 路径**，不是所有临时路径：conda 产物里本来就
# 烙着上游构建机的 /private/var/folders/.../croot/...，那是历史包袱，不是缺陷。
AUDIT_CHUNK = 1 << 20


def audit_archive(out_file, roots):
    """返回写进了「本轮临时路径」的成员名列表；空列表表示干净。"""
    needles = [os.fsencode(str(root)) for root in roots if root]
    if not needles:
        return []
    overlap = max(len(n) for n in needles) - 1
    found = []
    with tarfile.open(out_file) as archive:
        for member in archive:
            if not member.isfile():
                continue
            stream = archive.extractfile(member)
            if stream is None:
                continue
            tail = b""
            while True:
                chunk = stream.read(AUDIT_CHUNK)
                if not chunk:
                    break
                window = tail + chunk
                if any(needle in window for needle in needles):
                    found.append(member.name)
                    break
                tail = window[-overlap:] if overlap else b""
    return found


def repack(version_dir, out_file):
    # 以版本目录的内容为根打包：客户端解包后就是 <版本目录>/bin/...、<版本目录>/lib/...
    #
    # `_RELOCATED` 不进产物。它原本是给 MacWave 4.x 客户端看的「这棵树已经重定位过」的标记，
    # 而 0.1.0 的客户端只做「下载 + 解包」，从不读它；留着反而有害：sorted() 让下划线
    # 排在字母前面，于是单文件产物里它成了 tar 的第一个成员，而客户端在找不到与
    # bin_name 同名的文件时会「用第一个」—— 那个「第一个」就是这行 13 字节的文本。
    with tarfile.open(out_file, "w:bz2") as archive:
        for entry in sorted(version_dir.iterdir()):
            if entry.name == MARKER:
                continue
            # macOS 在非 HFS 卷上会把扩展属性存成 `._<名>` 的 AppleDouble 文件。
            # 解上游产物时它们会一起被解出来，不排除就会被重新打进产物 ——
            # fish/git/gwget 三个包的产物里各带了一两百个，装完躺在 bin/ 里。
            if entry.name.startswith("._"):
                continue
            archive.add(entry, arcname=entry.name)
    return hashlib.sha256(out_file.read_bytes()).hexdigest()


# -------------------- 主流程 --------------------

MACHO_MAGICS = {"feedface", "feedfacf", "cefaedfe", "cffaedfe", "cafebabe"}


def _is_macho(path):
    try:
        with open(path, "rb") as handle:
            return handle.read(4).hex() in MACHO_MAGICS
    except OSError:
        return False


def _is_executable_payload(path):
    """能跑起来的产物：Mach-O（macOS）或 ELF（Linux）。

    为什么两个都要认：perl 这类包在 linux 上解出来的是 ELF，树里还带着一堆
    CORE/*.h（conda 把开发头文件打在同一个包里）。只认 Mach-O 的话，
    「没有 Mach-O + 有 .h」就成了「这是源码 tarball」，linux 的 perl 会被冤枉。
    ELF 魔数：7f 45 4c 46。
    """
    if _is_macho(path):
        return True
    try:
        with open(path, "rb") as handle:
            return handle.read(4) == b"\x7fELF"
    except OSError:
        return False


def _has_macho(root):
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            path = os.path.join(dirpath, name)
            if not os.path.islink(path) and _is_executable_payload(path):
                return True
    return False


# 源码 tarball 的特征文件。出现任何一个、并且树里一个 Mach-O 都没有，就说明这条记录
# 的 `url` 指向上游**源码**发布，而不是可安装产物。
SOURCE_MARKERS = ("configure.ac", "CMakeLists.txt", "Makefile.am", "meson.build",
                  "configure", "Makefile.in")


def looks_like_source(root):
    markers = 0
    for entry in os.scandir(root):
        if entry.is_file() and entry.name in SOURCE_MARKERS:
            markers += 1
    if not markers:
        for dirpath, _dirnames, filenames in os.walk(root):
            for name in filenames:
                if name.endswith((".c", ".h", ".cc", ".cpp")):
                    return True
        return False
    return True


# 上游把整棵树套在一个顶目录里的情况很常见（node 的
# `node-v24.11.1-darwin-arm64/`、nvim 的 `nvim-macos-arm64/`）。客户端装整树包时
# 会替用户下沉这一层，但我们打包时的 staging 不会 —— 结果产物里多一层，装完
# `Shore/<名>/<版本>/<那个顶目录>/bin/...`，链接一条都建不出来。
#
# 判据与客户端 `mw_extract_all` 一致：只有一个顶层条目、它是目录、而且名字不是
# 「内容目录」（bin/lib/include 这些本身就是树的内容，下沉会把 libcxx 那种只有
# lib/ 的包摊平）。
CONTENT_DIRS = {"bin", "lib", "include", "share", "etc", "libexec", "man", "sbin",
                "Frameworks", "ssl", "info", "python", "Note"}


def flatten_wrapper(target, force=False):
    """把 `<target>/<唯一顶目录>/…` 提上一层；不适用时什么都不做。

    force=True 时连 CONTENT_DIRS 那道判断也跳过 —— 用给 `--flatten`：有些上游
    （python-build-standalone 的 `install_only`）的顶目录就叫 `python/`，按名字看
    像内容目录，实际是包装目录。默认仍然不动它们：conda 的包有可能真的在根上
    放一个 `python/`，悄悄摊平就是丢结构。

    macOS 应用包布局（OpenJDK 的 `jdk-*/Contents/Home/…`）按 `Contents/Home`
    这一层收口：那里才是运行时根，`Info.plist`、`_CodeSignature`、`Contents/MacOS`
    不属于要装进 Shore 的树。
    """
    flattened = []
    allow_content = force
    while True:
        entries = list(target.iterdir())
        if len(entries) != 1:
            break
        only = entries[0]
        if not only.is_dir() or only.is_symlink():
            break
        if only.name == "Contents" and (only / "Home").is_dir():
            home = only / "Home"
            for entry in sorted(home.iterdir()):
                shutil.move(str(entry), str(target / entry.name))
            shutil.rmtree(only)
            flattened.append("Contents/Home")
            allow_content = False
            continue
        if not allow_content and only.name in CONTENT_DIRS:
            break
        wrapper_name = only.name
        # 子项与包装目录同名（V 的归档是 `v/v`）：先搬会撞上仍在原地的包装目录，
        # 所以把它挪到同目录的临时名（原子 rename），再搬子项。
        if any(entry.name == wrapper_name for entry in only.iterdir()):
            moved = only.with_name(wrapper_name + ".flattening")
            only.rename(moved)
            only = moved
        for entry in sorted(only.iterdir()):
            shutil.move(str(entry), str(target / entry.name))
        only.rmdir()
        flattened.append(wrapper_name)
        allow_content = False
    return "/".join(flattened) if flattened else None


def stage_target(stage, kind, name, version):
    # 包与依赖同构（0.1.0 起）：<stage>/Shore/<名>/<版本>/。kind 只影响记录字段，
    # 不影响落盘位置 —— 这正是「卸载只要看一个根」的来源。
    return stage / "Shore" / name / version


def graft_payload(target, version, spec, work, source_rel="site-packages"):
    """把一个纯 Python 的包塞进目标树的 site-packages。

    pip 就这样进 python3：conda 的 pip 是 noarch —— 解开只有 `site-packages/pip/…`，
    既没有 `bin/`（入口点是 conda 在安装时现生成的），也没有 Mach-O。所以它不需要
    按架构打、不需要重定位，同一份字节能进 3.14 和 3.15 的任何一个瓶。

    `spec` 是 (url, sha256, 相对目标)。相对目标里的 `{pyver}` 换成 `3.15` 这种。
    """
    url, expect, dest_rel, source_rel = spec
    if not expect:
        sys.exit("🌊 Error: --graft needs --graft-sha256; an unverified payload is not grafted")
    dest_rel = dest_rel.format(pyver=".".join(version.split(".")[:2]))

    scratch = work / "graft"
    scratch.mkdir(parents=True, exist_ok=True)
    payload = scratch / (url.split("/")[-1] or "payload")
    if url.startswith(("http://", "https://")):
        if not download_to(url, payload):
            sys.exit(f"🌊 Error: cannot download the graft payload {url}")
    else:
        shutil.copy2(url, payload)
    actual = hashlib.sha256(payload.read_bytes()).hexdigest()
    if actual != expect:
        sys.exit(f"🌊 Error: graft payload sha256 {actual} != {expect}")

    unpacked = scratch / "tree"
    unpacked.mkdir(parents=True, exist_ok=True)
    extract(payload, unpacked, None)
    # 默认从 site-packages 拷（pip 就是这样）；rustc 要的是 lib/rustlib，
    # 整个归档根都算，所以允许 --graft-from 指定，空串表示归档根。
    source = unpacked / source_rel if source_rel else unpacked
    if not source.is_dir():
        sys.exit(f"🌊 Error: the graft payload has no {source_rel or '.'}/ ({url})")

    dest = target / dest_rel
    dest.mkdir(parents=True, exist_ok=True)
    copied = 0
    for entry in sorted(source.iterdir()):
        into = dest / entry.name
        if entry.is_dir():
            shutil.copytree(entry, into, dirs_exist_ok=True)
        else:
            shutil.copy2(entry, into)
        copied += 1
    print(f"🌊 graft: {source.relative_to(scratch)} → {dest_rel} ({copied} entries)")

    # 入口点。`bin/pip3` 里不写绝对路径 —— 它和 python3 在同一个 bin/ 里，
    # 用 dirname "$0" 就地找，于是沙箱、真机、从 Shore/…/bin 直接调用都对。
    #
    # 装完还要补链：`pip install black` 把脚本写进这棵树的 bin/，而 PATH 上只有
    # `<根>/bin` 一个目录 —— 不补的话命令装上了却找不到（`wave relink` 干这件事，
    # 只补缺的，不会撤销用户的 `wave unlink`）。
    python = target / "bin" / "python3"
    if python.exists() and (dest / "pip").is_dir():
        # 命令名跟 python 走：3.15 → pip3.15（不是 pip3.3.15）
        short = version.split(".")[1]
        shim = (
            '#!/bin/sh\n'
            'dir=$(cd "$(dirname "$0")" && pwd)\n'
            'case "$dir" in\n'
            '    */Shore/*/*/bin) root=${dir%%/Shore/*/*/bin} ;;\n'
            '    *)               root=$(cd "$dir/.." && pwd) ;;\n'
            'esac\n'
            '"$dir/python3" -m pip "$@"\n'
            'status=$?\n'
            'if [ "$status" -eq 0 ]; then\n'
            '    case "${1:-}" in\n'
            '        install|uninstall)\n'
            '            [ -x "$root/lib/wave" ] && "$root/lib/wave" relink python3 >/dev/null 2>&1 ;;\n'
            '    esac\n'
            'fi\n'
            'exit "$status"\n'
        )
        for name in ("pip", "pip3", f"pip3.{short}"):
            path = target / "bin" / name
            path.write_text(shim)
            path.chmod(0o755)
        print(f"🌊 graft: bin/{{pip,pip3,pip3.{short}}} → python3 -m pip (+ relink on install)")


# 打包工具自己生成的 wrapper 认这个标记，重复处理时不会嵌套两层。
WRAPPER_MARKER = "# summerwave wrapper"


def move_to_bin(target, names):
    """把版本目录根上的可执行文件搬进 bin/。

    为什么需要：tree 形态的约定是 `bin/<名>`（客户端据此建链接、判「是不是整树」），
    而有些上游把可执行文件放在归档根上、库放 `lib/` 旁边（zig 就是 `zig` + `lib/`）。
    不搬的话客户端会把整树当单文件产物，`lib/` 直接丢掉，装完 zig 找不到自己的标准库。
    搬到 bin/ 之后 `zig` 按可执行文件位置找 `../lib`，正好落在版本目录根上。
    """
    moved = []
    bin_dir = target / "bin"
    for name in names:
        source = target / name
        if not source.is_file():
            print(f"🌊 warn   --move-to-bin {name}: not at the version root")
            continue
        bin_dir.mkdir(exist_ok=True)
        destination = bin_dir / name
        if destination.exists():
            destination.unlink()
        shutil.move(str(source), str(destination))
        moved.append(name)
    if moved:
        print(f"🌊 moved {', '.join(moved)} → bin/")
    return moved


def symlink_to_bin(target, names):
    """在 bin/ 下建指向版本根同名条目的相对符号链接。

    用于 PSHOME 就是可执行文件所在目录的发行包（PowerShell：`pwsh`、`pwsh.dll`
    与 `Modules/` 必须留在同一目录）。搬进 bin/ 会把所有 .dll 也变成 bin/ 下的
    非可执行文件（静态闸门会拒）；只在 bin/ 下挂 `pwsh -> ../pwsh`，安装器能找
    到 `bin/<bin_name>` 而 `$PSHOME` 仍是版本根。
    """
    bin_dir = target / "bin"
    made = []
    for name in names:
        source = target / name
        if not source.exists():
            print(f"🌊 warn   --bin-symlink {name}: not at the version root")
            continue
        bin_dir.mkdir(exist_ok=True)
        link = bin_dir / name
        if link.is_symlink() or link.exists():
            link.unlink()
        os.symlink(f"../{name}", link)
        made.append(name)
    if made:
        print(f"🌊 symlinked {', '.join(made)} → bin/")
    return made


def bundle_dep(stage, target, name, dest_dir="libexec"):
    """把 stage 里某个依赖的整棵树搬进目标树的 `<dest_dir>/<名>/`。

    为什么需要：索引里一个包名只有一种 kind，而 perl 早就是 `kind: pkg`（5.44.0 在
    bottle/）。依赖按 kind 决定从 bottle/ 还是 deps/ 取 —— 引用一个 pkg 当依赖，
    客户端会去 deps/ 找一个永远不会在那里的文件。所以「解释器型依赖」只能随包自带。

    搬进 target 之后它仍在 stage 里，relocate 的遍历照样覆盖到；而 bin/ 与 lib/ 的
    相对关系不变，`@loader_path` 形式的引用继续成立。
    """
    source = stage / "Shore" / name
    versions = sorted((p for p in source.glob("*") if p.is_dir()), key=lambda p: p.name) \
        if source.is_dir() else []
    if not versions:
        print(f"🌊 warn   --bundle-dep {name}: nothing to bundle")
        return None
    version = versions[-1]
    destination = target / dest_dir / name
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        shutil.rmtree(destination)
    shutil.move(str(version), str(destination))
    try:
        version.parent.rmdir()
    except OSError:
        pass
    # 只留解释器本身：perl 的 bin/ 下还有 cpan / pod2usage / instmodsh 等工具脚本，
    # 它们的 shebang 写的是构建机 prefix（`#!.../_h_env_placehold_.../bin/perl`），
    # 随包带进来既没用又会卡在「conda 占位符没替换」那道闸门上。
    binary = destination / "bin" / name
    if binary.is_file():
        for sibling in (destination / "bin").iterdir():
            if sibling != binary and sibling.is_file():
                sibling.unlink()
    print(f"🌊 bundled {name}@{version.name} → {destination.relative_to(target)}")
    return destination


def wrap_scripts(target, names, interpreter="perl"):
    """把 bin/<名> 换成 shell wrapper，真脚本改名成 .<名>.real。

    为什么需要：conda 的 exiftool 是「perl 脚本 + 自己的库」，脚本里按 `$0/lib`
    找库，而库在 `lib/perl5/site_perl/` —— 在 conda 那边能跑是因为 conda 的 perl
    把 prefix 的 site_perl 编进了 @INC；我们的树是一包一棵，那条路不存在。
    直接改脚本的 @INC 逻辑太脆（上游一改就失效），wrapper 只依赖目录布局。

    wrapper 里的相对路径按 0.1.0 的布局算：`Shore/<名>/<版本>/bin/x` →
    `Shore/perl/<版本>/bin/perl`。
    """
    made = []
    for name in names:
        script = target / "bin" / name
        if not script.is_file():
            print(f"🌊 warn   --wrap-script {name}: bin/{name} not in the tree")
            continue
        if WRAPPER_MARKER in script.read_text(encoding="utf-8", errors="replace")[:400]:
            continue
        real = script.with_name(f".{name}.real")
        if not real.is_file():
            script.rename(real)
        script.write_text(
            "#!/bin/sh\n"
            f"{WRAPPER_MARKER}: point {interpreter} at this tree's own library and at\n"
            "# the interpreter from the dependency tree (Shore/<名>/<版本>/bench).\n"
            # 必须解析符号链接：用户敲的是 <根>/bin/exiftool（链接），
            # 直接对 $0 取 dirname 会得到 <根>/bin，`../libexec` 就指到根下。
            'target=$0\n'
            'while [ -L "$target" ]; do\n'
            '    link=$(readlink "$target")\n'
            '    case $link in\n'
            '        /*) target=$link ;;\n'
            '        *)  target=$(dirname -- "$target")/$link ;;\n'
            '    esac\n'
            'done\n'
            'dir=$(CDPATH= cd -- "$(dirname -- "$target")" && pwd)\n'
            'root=$(CDPATH= cd -- "$dir/../../.." && pwd)\n'
            'interpreter=""\n'
            # 先看树里自带的（--bundle-dep 搬进来的），再看依赖树里的
            f'for candidate in "$dir"/../libexec/*/bin/{interpreter} \\\n'
            f'                 "$root"/{interpreter}/*/bin/{interpreter}; do\n'
            '    [ -x "$candidate" ] && interpreter=$candidate\n'
            'done\n'
            f'if [ -z "$interpreter" ]; then\n'
            '    echo "🌊 Error: this package needs the {0} dependency, which is not installed." >&2\n'
            '    exit 127\n'
            'fi\n'
            f'exec "$interpreter" -I"$dir/../lib/perl5/site_perl" -I"$dir/../lib" \\\n'
            f'     "$dir/.{name}.real" "$@"\n'.replace("{0}", interpreter),
            encoding="utf-8")
        script.chmod(0o755)
        made.append(name)
    if made:
        print(f"🌊 wrapped {len(made)} script(s) for {interpreter}: {', '.join(made)}")
    return made


# 构建机路径留下的目录名。只当它们**下面确实有 conda 的构建痕迹**时才删，
# 单看名字会误伤（`home/` 可能真的是某个包的内容）。
BUILD_PATH_HEADS = ("Users", "home", "workspace", "private", "var", "tmp", "opt")
BUILD_PATH_MARKERS = ("conda-bld", "_placehold", "miniforge", "miniconda", "anaconda3")


def prune_build_path_trees(target):
    """删掉 target 下由构建机绝对路径展开出来的死树，返回删掉的顶层条目数。"""
    removed = 0
    for head in target.iterdir():
        if not head.is_dir() or head.name not in BUILD_PATH_HEADS:
            continue
        names = [part.name for part in head.rglob("*") if part.is_dir()]
        if not any(marker in name for name in names for marker in BUILD_PATH_MARKERS):
            continue
        shutil.rmtree(head, ignore_errors=True)
        removed += 1
    return removed


def prepare(infosource, kind, name, version, arch, out_dir, keep, prune=(), ca_bundle=False,
            wrap_scripts_for=(), bundle_deps=(), move_to_bin_names=(), skip_deps=(),
            source="auto", cache=None, smoke=True, audit=True, os_name=None, graft=None,
            strict_system_libs=True, flatten=False, bin_symlink_names=()):
    work = Path(tempfile.mkdtemp(prefix=f"prepare-{name}-"))
    try:
        stage = work / "stage"
        # 1. 先把依赖闭包摆好：重定位要按「运行时布局」算相对路径，
        #    缺了兄弟依赖就既算不出路径、也判断不了 @rpath 能不能解析。
        todo = [(kind, name, version)]
        seen = set()
        while todo:
            current_kind, current_name, current_version = todo.pop()
            key = (current_kind, current_name, current_version)
            if key in seen:
                continue
            seen.add(key)
            fields = read_record(infosource, current_kind, arch, current_name,
                                 current_version, os_name=os_name)
            target = stage_target(stage, current_kind, current_name, current_version)
            target.mkdir(parents=True, exist_ok=True)
            payload, upstream_name = fetch(current_kind, current_name, current_version, arch,
                                           fields, work, source=source, cache=cache,
                                           os_name=os_name)
            extract(payload, target,
                    payload_landing_name(payload.name, upstream_name,
                                         bin_name_of(infosource, current_name)))
            stretched = flatten_wrapper(target, force=flatten)
            if stretched:
                print(f"🌊 unpacked the wrapper directory {stretched}/ into the "
                      f"version root")
            # 记录里的 `url` 有时指向上游**源码**发布（那说明这条从来没发过 macOS 产物，
            # oniguruma 就是这样）。这种包重打没有意义：源码树搬过去也跑不起来。
            # 不拦的话产物里会躺着一棵源码树，而 relocate 只认 Mach-O，看不见它，
            # 结果一路「检查通过」到最后。
            if not _has_macho(target) and looks_like_source(target):
                sys.exit(
                    f"🌊 Error: {current_name}@{current_version} ({current_kind}, {arch}) "
                    f"resolves to an upstream **source** tarball ({payload.name}), not an "
                    "installable payload.\n"
                    "   这条记录从来没有发过 macOS 产物 —— 要走源码编：在 SummerwaveOrg/Ports "
                    "下加一个整树端口（照 zlib/build.sh），再把产物当 prebuilt 回填。")
            for ref in dep_list(fields):
                dep_name, _, dep_version = ref.partition("@")
                if dep_name in skip_deps:
                    # devel-only 依赖（zlib 只有 libz.a + headers + 一条悬空链接）：
                    # 摆进来既没有运行时库可解析，又会让「悬空链接」那道闸门拒包。
                    # 真正提供 libz.1.dylib 的是 libzlib，它本来就在闭包里。
                    print(f"🌊 skip   {dep_name}@{dep_version}（--skip-dep：devel-only）")
                    continue
                todo.append(("deps", dep_name, dep_version))

        # 2. 重定位整棵 stage，并确认真的位置无关了
        target = stage_target(stage, kind, name, version)

        # 可选：从包里剪掉某些文件（典型用途是 python 的可选扩展模块 ——
        # `_tkinter` 要整棵 Tcl/Tk，`_zstd` 要 libzstd，都有十几 MB 而且大多数
        # 用户永远用不到）。**必须在重定位之前删**：留着它，relocate 会因为
        # `@rpath/libtk8.6.dylib` 在树里找不到而拒绝打包。
        # 剪掉「构建机绝对路径」形态的死树。
        #
        # 有些 conda 包（cmake 4.5.1 就是这样）把 share/doc 之类的符号链接**展开成
        # 真实文件**打进了归档，路径是构建机的绝对路径去掉前导 `/`：
        #     Users/runner/miniforge3/conda-bld/bld/rattler-build_.../host_env_placehold_.../
        # 解开之后就是一棵和包内容无关的 `Users/…` 死树 —— 白占体积，而且把
        # 「产物里不许出现构建机路径」这条规矩从内容层面挪到了路径层面。
        if move_to_bin_names:
            move_to_bin(target, move_to_bin_names)
        if bin_symlink_names:
            symlink_to_bin(target, bin_symlink_names)

        for dependency in bundle_deps:
            bundle_dep(stage, target, dependency)

        if wrap_scripts_for:
            wrap_scripts(target, wrap_scripts_for)

        removed = prune_build_path_trees(target)
        if removed:
            print(f"🌊 pruned {removed} top-level build-machine path tree(s)")

        if prune:
            removed = 0
            for pattern in prune:
                for path in sorted(target.rglob(pattern), reverse=True):
                    if path.is_dir() and not path.is_symlink():
                        shutil.rmtree(path, ignore_errors=True)
                        removed += 1
                    elif path.is_file() or path.is_symlink():
                        # is_file() 对悬空符号链接是 False —— 不单独判断就删不掉
                        # 上游自带的坏链接（V 的 tcc/lib/*.la 就指着不存在的 ../*.la）。
                        path.unlink()
                        removed += 1
            print(f"🌊 pruned {removed} file(s) matching {', '.join(prune)}")
            if not removed:
                sys.exit(f"🌊 Error: --prune matched nothing ({', '.join(prune)}); "
                         f"the pattern is probably wrong for this package")

        # 可选：把一个纯 Python 的包（pip）塞进目标树的 site-packages。
        # 必须排在剪枝之后、重定位之前 —— 重定位只看 Mach-O，但静态体检会走整棵树，
        # 顺序反了就得跑两遍。
        if graft:
            graft_payload(target, version, graft, work)

        # conda 的每个包都假设「整棵 prefix 是自己的」：openssl 把 `--openssldir`
        # 编成 `$PREFIX/ssl`，而 CA 证书是 ca-certificates 包写进**同一个** prefix 的。
        # 我们每个包一棵树（Shore/<名>/<版本>/），于是 openssl 的 ssl/ 里没有 cert.pem，
        # 任何 TLS 校验都会 `unable to get local issuer certificate`。
        # 这一步把依赖里的证书包搬进目标树，让「一棵树自洽」这条规矩成立。
        if ca_bundle:
            # 两个位置都收：多数 build 是 `ssl/cacert.pem`，而 osx 上有一部分
            # ca-certificates 的 build 把它放进 `Library/ssl/`（conda 的 osx 布局）。
            # 只认一种的表现是 cmake 打不出来 —— 它走 openssl，必须有证书。
            bundles = sorted((stage / "Shore").glob("ca-certificates/*/ssl/cacert.pem"))
            bundles += sorted((stage / "Shore").glob("ca-certificates/*/Library/ssl/cacert.pem"))
            if not bundles:
                sys.exit("🌊 Error: --ca-bundle found no staged ca-certificates/…/ssl/cacert.pem")
            content = bundles[-1].read_bytes()
            ssl_dir = target / "ssl"
            ssl_dir.mkdir(parents=True, exist_ok=True)
            # 变量名不能叫 name —— 外层那个 name 是**包名**，被覆盖之后产物会
            # 叫「cacert.pem@3.6.5.…tar.bz2」，而且要到上传时才发现。
            for bundle_name in ("cert.pem", "cacert.pem"):
                (ssl_dir / bundle_name).write_bytes(content)
            print(f"🌊 ca-bundle: {bundles[-1].relative_to(stage)} → {ssl_dir.relative_to(stage)}/cert.pem")

        print(f"🌊 relocating {len(seen)} artifact(s) in the staging tree")
        rc = subprocess.run([sys.executable, str(RELOCATE), str(stage)])
        if rc.returncode != 0:
            sys.exit("🌊 Error: relocation failed; nothing was written")
        rc = subprocess.run([sys.executable, str(RELOCATE), str(stage), "--check"])
        if rc.returncode != 0:
            sys.exit("🌊 Error: staging tree is still not position-independent")

        # 2.5 conda 的占位前缀 → 安装后的绝对路径（.pc / wrapper / 编译进去的资源目录）
        #
        # **依赖也要处理**：产物里是一整棵树（stage/Shore/<名>/<版本>/），依赖装在自己的
        # 目录下，各有各的 info/has_prefix。只处理最外层的话，依赖里的
        # `_h_env_placehold…` 会留到用户机上（.pc 指向构建机、wrapper 跑到不存在的路径）。
        touched, leftovers = apply_has_prefix(target, install_prefix_for(kind, name, version))
        root = install_root()
        for dep_dir in sorted((stage / "Shore").glob("*/*")):
            if not dep_dir.is_dir() or dep_dir.resolve() == target.resolve():
                continue
            dep_name, dep_version = dep_dir.parent.name, dep_dir.name
            dep_touched, dep_left = apply_has_prefix(
                dep_dir, f"{root}/Shore/{dep_name}/{dep_version}")
            touched += dep_touched
            leftovers += [f"Shore/{dep_name}/{dep_version}/{item}" for item in dep_left]

        # 随包自带的解释器（--bundle-dep 搬进 libexec/ 的那棵）同样要处理：
        # perl 的 Config.pm 里写着构建 prefix，不替换的话 perl 自己就起不来。
        for bundled in sorted(target.glob("libexec/*")):
            if not bundled.is_dir():
                continue
            bundled_touched, bundled_left = apply_has_prefix(
                bundled, f"{root}/Shore/{name}/{version}/libexec/{bundled.name}")
            touched += bundled_touched
            leftovers += [f"libexec/{bundled.name}/{item}" for item in bundled_left]
        if touched:
            print(f"🌊 rewrote prefixes in {touched} file(s) listed by info/has_prefix")
        if leftovers:
            sys.exit("🌊 Error: has_prefix placeholders survive in "
                     + ", ".join(leftovers[:5]) + " — the payload would point at the build machine")

        # 2.6 静态体检：悬空链接、执行位、Mach-O 引用构建机路径这类「装完才炸」
        #     的东西，必须在打包之前拦住。上游产物不是我们编的，这些都可能带着。
        if audit:
            stage_report = stage_audit.audit_stage(stage, strict_system_libs=strict_system_libs)
            for item in stage_report.errors:
                detail = f" — {item['detail']}" if item["detail"] else ""
                print(f"🌊 ERROR  {item['kind']}: {item['path']}{detail}", file=sys.stderr)
            if stage_report.errors:
                sys.exit("🌊 Error: the staging tree is not installable (see errors above)")
            for item in stage_report.warnings:
                detail = f" — {item['detail']}" if item["detail"] else ""
                print(f"🌊 warn   {item['kind']}: {item['path']}{detail}")

        # 2.7 冒烟：真跑一次。上游产物把 /tmp 或构建机路径烘进了 load command、
        #     或者依赖闭包不全，静态检查都看不出来 —— dyld 要到执行那一刻才说话。
        #
        # 跨平台重打时跳过：在 macOS 上执行 Linux 的 ELF 必然 exec format error，
        # 那不是产物坏了。真验证要在目标平台上跑（见 docs/ADD-PACKAGE-CHECKLIST）。
        # 跨平台**和跨架构**都要跳过：
        #   * 跨平台：在 macOS 上执行 Linux 的 ELF 必然 exec format error；
        #   * 跨架构：在 arm64 上跑 amd64 要靠 Rosetta，慢到几十倍，而且
        #     失败信息分不清是「产物坏了」还是「Rosetta 没装 / 转译出错」。
        #     perl 的 amd64 瓶因此在一个 CPU 上转了 14 分钟还没完。
        # 真验证要在目标平台上跑（见 docs/ADD-PACKAGE-CHECKLIST）。
        host_os = platforminfo.host_os_name()
        host_arch = platforminfo.bottle_tag().split("-", 1)[1]
        cross = (os_name or host_os) != host_os or (host_arch and arch != host_arch)
        if smoke and cross:
            print(f"🌊 smoke: skipped — the payload is for {os_name or host_os}-{arch}, "
                  f"this host is {host_os}-{host_arch or '?'}")
        elif smoke:
            results = stage_audit.smoke(stage)
            broken = [r for r in results if r["status"] in ("dyld-error", "exec-failed", "timeout")]
            for item in broken:
                print(f"🌊 smoke {item['status']}: {item['path']} — {item['detail']}",
                      file=sys.stderr)
            if broken:
                sys.exit("🌊 Error: the payload cannot start on this machine; "
                         "it would be just as broken on the user's")
            started = sum(1 for r in results if r["status"] == "ok")
            if results:
                print(f"🌊 smoke: {started}/{len(results)} executable(s) started cleanly")

        # 2.8 冒烟跑过的解释器会把 `__pycache__` 写进树里，而 .pyc 记录的是**源文件的
        #     绝对路径** —— 也就是这一轮的临时目录。它不会被「构建机路径」那条规则
        #     扫到（那条只看 Mach-O 与文本），但打进产物就是一条死路，而且会让
        #     「归档里有没有临时路径」这条闸门当场拒包（python3 就这么被拒过一次）。
        #     剪枝那一步在冒烟之前，所以这里要再清一次。
        for cache_dir in sorted(target.rglob("__pycache__"), reverse=True):
            if cache_dir.is_dir():
                shutil.rmtree(cache_dir, ignore_errors=True)

        # 3. 打标记 + 只重打目标产物（依赖由它们自己那一轮处理）
        (target / MARKER).write_text("@loader_path\n", encoding="utf-8")
        out_dir.mkdir(parents=True, exist_ok=True)
        out_file = out_dir / repacked_name(name, version, arch, os_name=os_name)
        digest = repack(target, out_file)

        if audit:
            packed = stage_audit.audit_archive(out_file)
            for item in packed.errors:
                detail = f" — {item['detail']}" if item["detail"] else ""
                print(f"🌊 ERROR  {item['kind']}: {item['path']}{detail}", file=sys.stderr)
            if packed.errors:
                out_file.unlink(missing_ok=True)
                sys.exit("🌊 Error: the repacked archive is not installable "
                         "(see errors above); nothing was kept")

        leaks = audit_archive(out_file, (stage, work))
        if leaks:
            out_file.unlink(missing_ok=True)
            sys.exit("🌊 Error: the archive baked in this run's temporary path "
                     f"({work}); it would be dead on the user's machine.\n"
                     "   offending members: " + ", ".join(leaks[:5]))

        print()
        print("🌊 Done. Write these into the record (and upload the archive):")
        print(f"   file:  \"{out_file.name}\"")
        print(f"   sha256: \"{digest}\"")
        print('   relocated: "loader_path"')
        if (target / "bin").is_dir():
            print('   install: "tree"        # 归档里有 bin/，按整树解包')
        else:
            # 单文件上游（例如 Golang/Rust 的裸二进制）：归档根就是那个文件，
            # 写 install: "tree" 反而会让安装器去找 bin/<名> 然后失败。
            print('   install: （不要写）     # 归档根是单个文件，按 binary 模式装')
        print(f"   archive: {out_file}")
        if keep:
            print(f"   staging: {stage}")
        return {"kind": kind, "name": name, "version": version, "arch": arch,
                "file": out_file.name, "sha256": digest, "archive": str(out_file),
                "staged": len(seen)}
    finally:
        if not keep:
            shutil.rmtree(work, ignore_errors=True)


def batch(infosource, out_dir, source, cache, only, limit, kinds, tsv, skip_existing,
          smoke=True, audit=True, os_name=None, strict_system_libs=True):
    """把索引里所有记录重打一遍。断点续跑：产物已在 out_dir 就跳过。"""
    from sync_payloads import records

    todo = []
    for kind, record_os, arch, name, version, record in records(infosource):
        # sync_payloads 用 bottle/deps 命名（产物侧），索引与记录用 pkg/deps
        kind = "pkg" if kind == "bottle" else "deps"
        if kinds and kind not in kinds:
            continue
        if only and name not in only:
            continue
        # --os 只挑那个平台的记录：记录自身的 os 才是准的，不能按宿主推断
        if os_name and record_os != os_name:
            continue
        todo.append((kind, arch, name, version, record, record_os))
    if limit:
        todo = todo[:limit]

    print(f"🌊 {len(todo)} payload(s) to rebuild (source: {source})", flush=True)
    done = skipped = 0
    failures = []
    if tsv and not Path(tsv).exists():
        Path(tsv).write_text("kind\tname\tversion\tarch\tfile\tsha256\n", encoding="utf-8")

    for index, (kind, arch, name, version, record, record_os) in enumerate(todo, 1):
        # 用记录自己的 os 拼产物名：宿主是 macOS 时重打 linux 记录，名字里必须是 linux
        expected = out_dir / repacked_name(name, version, arch, os_name=record_os)
        if skip_existing and expected.is_file():
            skipped += 1
            continue
        print(f"\n=== [{index}/{len(todo)}] {name}@{version} ({kind}, {arch}) ===", flush=True)
        try:
            result = prepare(infosource, kind, name, version, arch, out_dir,
                             keep=False, source=source, cache=cache,
                             smoke=smoke, audit=audit, os_name=record_os,
                             strict_system_libs=strict_system_libs)
        except SystemExit as error:            # prepare() 用 sys.exit 报错
            failures.append((f"{name}@{version}.{record_os}-{arch}", str(error)))
            print(f"🌊 FAILED: {error}", flush=True)
            continue
        done += 1
        if tsv:
            with open(tsv, "a", encoding="utf-8") as stream:
                stream.write("\t".join([result["kind"], result["name"], result["version"],
                                        result["arch"], result["file"], result["sha256"]]) + "\n")

    print()
    print(f"🌊 rebuilt {done}, skipped {skipped}, failed {len(failures)}", flush=True)
    for label, reason in failures[:20]:
        print(f"   ✗ {label}: {reason.splitlines()[0] if reason else 'unknown'}")
    if len(failures) > 20:
        print(f"   … and {len(failures) - 20} more")
    return 0 if not failures else 1


def main():
    parser = argparse.ArgumentParser(
        description="Repack upstream payloads into prebuilt artifacts (build-time relocation)")
    parser.add_argument("--kind", choices=("pkg", "deps"))
    parser.add_argument("--name")
    parser.add_argument("--version")
    parser.add_argument("--arch", default="arm64", choices=("arm64", "amd64"))
    parser.add_argument("--os", default=None, choices=("macos", "linux"),
                        help="target platform; defaults to the host "
                             "(only matters when naming the artifact and picking the record)")
    parser.add_argument("--all", action="store_true",
                        help="rebuild every record in the index (use --only/--limit/--kinds to narrow)")
    parser.add_argument("--only", default="", help="comma-separated package names (with --all)")
    parser.add_argument("--limit", type=int, default=0, help="stop after N payloads (with --all)")
    parser.add_argument("--kinds", default="", help="comma-separated: pkg,deps (with --all)")
    parser.add_argument("--source", default="auto", choices=("auto", "upstream", "storage"),
                        help="auto = our storage first, then the record's url (default); "
                             "storage = only Bottle/Deps; upstream = only the record's url")
    parser.add_argument("--cache", default="", help="keep downloaded payloads here (batch mode)")
    parser.add_argument("--tsv", default="", help="append kind/name/version/arch/file/sha256 rows here")
    parser.add_argument("--resume", action="store_true",
                        help="skip payloads whose rebuilt archive already exists (with --all)")
    parser.add_argument("--infosource", default=str(DEFAULT_INFOSOURCE))
    parser.add_argument("--out", default=str(Path.cwd() / "prebuilt"))
    parser.add_argument("--keep", action="store_true", help="keep the staging tree for inspection")
    parser.add_argument("--no-smoke", action="store_true",
                        help="skip running every executable once (faster batch runs)")
    parser.add_argument("--no-audit", action="store_true",
                        help="skip the static staging/archive audit (not recommended)")
    parser.add_argument("--allow-apple-third-party", action="store_true",
                        help="allow Apple's bundled third-party libraries "
                             "(libz/libiconv/libcurl/...) in the payload; new packages "
                             "should leave this off and use SeaLane deps")
    parser.add_argument("--ca-bundle", action="store_true",
                        help="copy the staged ca-certificates bundle into <包>/ssl/cert.pem "
                             "(conda assumes one shared prefix; our trees are per-package)")
    parser.add_argument("--graft", default="",
                        help="splice a pure-Python payload into the target's site-packages, "
                             "e.g. '--graft https://…/pip-26.2.2-….conda "
                             "--graft-sha256 <hex> --graft-dest lib/python{pyver}/site-packages' "
                             "(this is how pip gets into python3)")
    parser.add_argument("--graft-sha256", default="")
    parser.add_argument("--graft-from", default="site-packages",
                        help="which subtree of the graft payload to copy "
                             "(empty string = the archive root)")
    parser.add_argument("--graft-dest", default="lib/python{pyver}/site-packages")
    parser.add_argument("--skip-dep", default="",
                        help="comma separated dependency names to leave out of the staging "
                             "tree. Use it for devel-only conda packages (zlib: libz.a plus a "
                             "dangling libz.dylib); the runtime library comes from libzlib")
    parser.add_argument("--move-to-bin", default="",
                        help="comma separated executables sitting at the version root that "
                             "belong in bin/ (tree packages must ship bin/<name>; zig keeps "
                             "its lib/ next to the binary at the archive root)")
    parser.add_argument("--bin-symlink", default="",
                        help="comma separated names at the version root to expose via a "
                             "relative symlink bin/<name> -> ../<name>. Use for payloads whose "
                             "PSHOME is the executable's own directory (PowerShell: pwsh, "
                             "pwsh.dll and Modules/ must stay together at the version root)")
    parser.add_argument("--bundle-dep", default="",
                        help="comma separated dependency names whose whole tree is moved "
                             "into <target>/libexec/<name>/ before relocation. Use it for "
                             "interpreter-style dependencies (perl): a name can be only one "
                             "kind in the index, so a pkg cannot be referenced as a deps")
    parser.add_argument("--wrap-script", default="",
                        help="comma separated names in bin/ to replace with a shell wrapper: "
                             "the real script is kept as .<name>.real and the wrapper points "
                             "the interpreter at this tree's own lib/ plus the interpreter "
                             "from the dependency tree (this is how exiftool gets its "
                             "Image::ExifTool and its perl)")
    parser.add_argument("--flatten", action="store_true",
                        help="unpack the archive's single top directory into the version "
                             "root even when it is named like a content directory "
                             "(python-build-standalone's install_only ships python/). "
                             "Without this flag such a directory is left alone")
    parser.add_argument("--prune", default="",
                        help="comma separated globs deleted from the package tree before "
                             "relocation (e.g. 'lib-dynload/_tkinter*,lib-dynload/_zstd*'); "
                             "libraries those modules pulled in are then unused")
    args = parser.parse_args()

    if not RELOCATE.is_file():
        sys.exit(f"🌊 Error: {RELOCATE} not found")

    cache = Path(args.cache) if args.cache else None
    if cache:
        cache.mkdir(parents=True, exist_ok=True)

    if args.all:
        only = {n.strip() for n in args.only.split(",") if n.strip()}
        kinds = {k.strip() for k in args.kinds.split(",") if k.strip()}
        return batch(Path(args.infosource), Path(args.out), args.source, cache,
                     only, args.limit, kinds, args.tsv, args.resume,
                     smoke=not args.no_smoke, audit=not args.no_audit, os_name=args.os,
                     strict_system_libs=not args.allow_apple_third_party)

    if not (args.kind and args.name and args.version):
        parser.error("either --all, or --kind + --name + --version")
    prune = tuple(x.strip() for x in args.prune.split(",") if x.strip())
    wrap_scripts_for = tuple(x.strip() for x in args.wrap_script.split(",") if x.strip())
    bundle_deps = tuple(x.strip() for x in args.bundle_dep.split(",") if x.strip())
    move_names = tuple(x.strip() for x in args.move_to_bin.split(",") if x.strip())
    bin_symlink_names = tuple(x.strip() for x in args.bin_symlink.split(",") if x.strip())
    skip_deps = tuple(x.strip() for x in args.skip_dep.split(",") if x.strip())
    graft = ((args.graft, args.graft_sha256, args.graft_dest, args.graft_from)
             if args.graft else None)
    prepare(Path(args.infosource), args.kind, args.name, args.version,
            args.arch, Path(args.out), args.keep, prune=prune, ca_bundle=args.ca_bundle,
            wrap_scripts_for=wrap_scripts_for, bundle_deps=bundle_deps,
            move_to_bin_names=move_names, skip_deps=skip_deps,
            source=args.source, graft=graft,
            cache=cache, smoke=not args.no_smoke, audit=not args.no_audit, os_name=args.os,
            strict_system_libs=not args.allow_apple_third_party,
            flatten=args.flatten, bin_symlink_names=bin_symlink_names)
    return 0


if __name__ == "__main__":
    sys.exit(main())
