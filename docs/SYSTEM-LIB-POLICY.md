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
它们应该由 SeaLane 的 `kind: deps` 包提供：

| Apple 的库 | SeaLane 包 |
| --- | --- |
| `libz.1.dylib` | `zlib` |
| `libiconv.2.dylib`、`libcharset.1.dylib` | `libiconv` |
| `libcurl.4.dylib` | `libcurl` |
| `libxml2.2.dylib` | `libxml2` |
| `libexpat.1.dylib` | `expat`（待加） |
| `libncurses.5.4.dylib`、`libpanel`、`libmenu` | `ncurses` |
| `libbz2.1.0.dylib` | `bzip2` |
| `libffi.dylib` | `libffi` |
| `libssl.*`、`libcrypto.*` | `openssl` |
| `libsqlite3.dylib` | `sqlite`（待加） |
| `libpcre.*` | `pcre`（待加） |
| `libicucore.A.dylib` | `icu` |
| `liblzma.*` | `xz` |
| `libzstd.*` | `zstd` |
| `libssh2.*` | `libssh2` |
| `libnghttp2.*` | `libnghttp2` |
| `libpsl.*` | `libpsl` |
| `libidn2.*` | `libidn2` |
| `libbrotli*` | `brotli` |
| `libarchive.*` | `libarchive` |
| `libedit.*` | `libedit` |
| `libxslt.*` | `libxslt` |

没列到的 `/usr/lib/...` 不是“自动放行”：严格模式下会被判成
`unregistered /usr/lib dependency`，需要补表或补包。

## 四、现在怎么执行

### 自编端口

`build/ports/scripts/build-env.sh` 默认：

```bash
MW_STRICT_SYSTEM_LIBS=1
```

`mw_verify_artifact` 会把 `--strict-system-libs` 传给
`selfbuilt_check.sh`。也就是说，**从当前提交起，新构建的端口如果还链
`/usr/lib/libz.1.dylib`，上传闸门会直接拒绝**。

临时放行历史构建：

```bash
MW_STRICT_SYSTEM_LIBS=0 bash build/ports/<包>/build.sh arm64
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
