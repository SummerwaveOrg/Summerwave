# 系统库与第三方依赖策略

这份文档回答一个问题：**产物里的 `/usr/lib/...` 依赖，哪些能留，哪些必须换成
SeaLane 的包？**

结论只有一句：**macOS 自己的 ABI 留着；Apple 自带的第三方库换成 SeaLane 的
`kind: deps` 包；不能复制 Apple 的二进制。**

---

## 一、为什么不能“把系统库复制一份”

现代 macOS 的系统库大多在 **dyld shared cache** 里，`/usr/lib` 下的很多文件只是
入口或桩。复制一份到 `/opt/macwave`：

- 不保证拿到完整实现；
- 二进制里的 `LC_LOAD_DYLIB` 仍然写着 `/usr/lib/...`，不改成 `@loader_path`
  根本不会用你复制的那份；
- 改成 `@loader_path` 后，Apple 的授权也不允许再分发；
- SIP 还会忽略 `DYLD_LIBRARY_PATH` 之类的覆盖。

所以 Apple 的库不复制，靠 **最低部署版本 + 链接门禁 + 升级测试**。

## 二、哪些可以留

这些是 macOS 自己的 ABI，允许直接链：

- `/usr/lib/libSystem.B.dylib`
- `/usr/lib/libc++.1.dylib`、`/usr/lib/libc++abi.dylib`
- `/usr/lib/libobjc.A.dylib`
- `/usr/lib/libresolv.9.dylib`
- `/usr/lib/libcompression.dylib`
- `/usr/lib/libIOReport.dylib`
- `/System/Library/Frameworks/...`
- `/Library/Apple/...`
- `/usr/lib/swift/...`

`libc++` 保留系统的：自己带一套 LLVM libc++ 容易和系统框架的 ODR/ABI 打架，
不值得。

## 三、哪些必须换成 SeaLane 包

Apple 自带的第三方库，版本随 macOS 漂，甚至会被删（OpenSSL 就是前车之鉴）。
它们应该由 SeaLane 的 `kind: deps` 包提供。

**版本不是选“最新版”，而是选“同一个 soname、且这个包已经依赖的版本”。**
具体规则：

1. 包自己的 `deps` 里已经写了哪个版本，就用哪个版本。不要为了这次重写顺便升级。
2. 没有 `deps` 时，用下面表里的 SeaLane canonical 版本；版本要按架构查。
3. 只能换 **同一个 ABI major / soname**。`libncurses.5.4` 不能改成
   `libncurses.6`，`libedit.3` 不能改成 `libedit.0`，`libssl.48` 不能改成
   `libssl.3`；这些不是“换路径”，是换 ABI，必须重编消费者。
4. 同一棵依赖闭包里不要出现两个同 soname 的副本（例如 `zlib@1.2.13` 和
   `libzlib@1.3.2` 同时被拉起）。

| Apple 的库 | SeaLane 包 | 当前版本 | 能否直接 `install_name_tool` |
| --- | --- | --- | --- |
| `libz.1.dylib` | `zlib` / `libzlib` | `1.2.13` / `1.3.2` | 可以（1.x） |
| `libiconv.2.dylib`、`libcharset.1.dylib` | `libiconv` | `1.16` 或 `1.18` | 可以（2.x） |
| `libcurl.4.dylib` | `libcurl` | `8.23.0` | 可以（4.x） |
| `libxml2.2.dylib` | `libxml2` | arm64 `2.9.14`；amd64 `2.13.8` | 可以（2.x） |
| `libbz2.1.0.dylib` | `bzip2` | `1.0.8` | 可以（实际文件 `libbz2.1.0.8.dylib`） |
| `libzstd.1.dylib` | `zstd` | `1.6.0` | 可以（1.x） |
| `liblzma.5.dylib` | `xz` | arm64 `5.2.10`；amd64 `5.6.4` | 可以（5.x） |
| `libssh2.1.dylib` | `libssh2` | `1.11.1` | 可以（1.x） |
| `libnghttp2.14.dylib` | `libnghttp2` | `1.71.0` | 可以（14.x） |
| `libpsl.5.dylib` | `libpsl` | `0.23.1` | 可以（5.x） |
| `libidn2.0.dylib` | `libidn2` | arm64 `2.3.8`；amd64 `2.3.4` | 可以（0.x） |
| `libexpat.1.dylib` | `libexpat` | `2.11.0` | 可以（1.x） |
| `libncurses.5.4.dylib`、`libpanel`、`libmenu` | `ncurses` | `6.6` | **不可以**：包提供的是 `libncurses.6`，ABI 不同，必须重编 |
| `libedit.3.dylib` | `libedit` | `3.1.20260512` | **不可以**：包提供的是 `libedit.0`，ABI 不同，必须重编 |
| `libssl.*`、`libcrypto.*` | `openssl` | `3.6.5`（已有 `3.0.15`） | **不可以**：系统是 LibreSSL 的 soname，OpenSSL 3 不兼容，必须重编 |
| `libicucore.A.dylib` | `icu` | `75.1` | **不可以**：Apple 的 `libicucore.A` 是私有 ABI，必须重编或保留系统 |
| `libffi.dylib` | `libffi` | `3.7.0` | 需要实测；包提供的是 `libffi.8`，不要默认能换 |

目前索引里还有两个“版本不齐”的债，做跨架构替换时要注意：

- `libxml2`：arm64 只有 `2.9.14`，amd64 有 `2.13.8`；
- `xz`、`libidn2`、`ncurses` 也有 arm64/amd64 版本不一致的情况。

新包按当前架构已有的版本锁；要统一版本，先补那个架构的产物，再改表。

## 四、现在怎么执行

### 自编端口

`SummerwaveOrg/Ports` 的 `scripts/build-env.sh` 默认：

```bash
MW_STRICT_SYSTEM_LIBS=1
```

`mw_verify_artifact` 会把 `--strict-system-libs` 传给
`selfbuilt_check.sh`。也就是说，**从当前提交起，新构建的端口如果还链
`/usr/lib/libz.1.dylib`，上传闸门会直接拒绝**。

临时放行历史构建：

```bash
MW_STRICT_SYSTEM_LIBS=0 bash ../Ports/<包>/build.sh arm64
```

### 上游重打

`scripts/prepare_bottle.py` 默认严格；`stage_audit.audit_stage()` 会把
Apple 自带的第三方库记成 ERROR。历史包需要放行时显式加：

```bash
python3 scripts/prepare_bottle.py ... --allow-apple-third-party
```

### 审计已安装的树

```bash
python3 scripts/stage_audit.py --stage /opt/macwave --system-libs-only
```

只检查 Mach-O 的 `/usr/lib` 依赖，不跑其他体检项。输出形如：

```
🌊 ERROR  Apple 自带第三方库: 185 个 Mach-O — /usr/lib/libz.1.dylib → zlib
```

## 五、旧包怎么办：不批量重编，分三步

1. **冻结**：旧版本继续可用，不因为新门禁突然下架。
2. **审计**：用上面的命令生成清单，按依赖分组。
3. **迁移**：
   - ABI 兼容的（`libz`、`libiconv`、`libcurl`、`libxml2`、`ncurses`、`bz2`）：
     用 `install_name_tool -change` 改到 `@loader_path/...`，重新签名、重打包；
   - ABI 不兼容或找不到替代的（`libicucore`、`libedit` 等）：随下一个版本
     重编，或先加 SeaLane 包；
   - 预编译产物改完后必须跑 `stage_audit --strict-system-libs` 和冒烟；
   - 不改旧 release 的字节，迁移后发新版本，避免用户已下载的 sha256 对不上。

优先级：`libcurl`、`libxml2`、`libexpat`、`libiconv`、`libffi`、`ncurses`
先做；`libz` 最稳，可以最后。

## 六、这不是“绝对免疫”

即使所有第三方库都自带，macOS 大版本升级仍可能影响：

- 内核 syscall / sandbox / entitlement；
- 框架废弃、私有 API 变化；
- Rosetta、代码签名、公证策略；
- CPU 指令集。

所以门禁之外，仍要在 macOS 15 / 26 / beta 上跑安装与冒烟测试。
