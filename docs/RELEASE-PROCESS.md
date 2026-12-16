# 发布流程（0.2.0 起，含 .pkg）

> MacWave 4.x 的历史流程见 [`RELEASE-CHECKLIST.md`](./RELEASE-CHECKLIST.md)；那份文档里的
> Selfupdate 指针、`update_commands.sh` 和 `SHA256SUMS` 不再适用于 0.2.0 之后的
> 时间戳版本。本文只写现在实际要做的步骤。

## 0. 前置检查

- 工作树干净，`1.0` 上的测试通过；
- RSA 私钥与公钥可用：`~/MD/密钥/private/macwave-rsa.key` 与
  `Keys/macwave-rsa.pub.pem`（`selfupdate` 用 `openssl dgst` 验，不是 GPG）；
- Xcode 命令行工具可用（`pkgbuild`、`productbuild`、`lipo`）；
- WaveUI 的 universal app 已经构建（见第 3 步）。

## 1. 定版本号与 tag

版本号是 `X.Y.Z@YYYY-MM-DDTHHMMZ`（UTC）。tag 在前面加 `v`：

```bash
VERSION="0.3.0@2026-12-05T0715Z"
TAG="v$VERSION"
```

同步更新：

- `README.md` / `README.zh-Hans.md` 的「最新版本」；
- `docs/CLI-CONTRACT.md` 里的示例 `version`；
- 新增 `docs/RELEASE-$VERSION.md`（发布说明）。

## 2. 对齐 main 并打 tag

`main` 与 `1.0` 的**文件树**必须一致。`main` 上保留着历史合并提交，所以通常
不是快进，而是再合并一次（不要 squash、不要 force）：

```bash
git switch 1.0
git pull --ff-only
git switch main
git pull --ff-only
git merge --no-ff 1.0 -m "Merge 1.0 into main (0.3.0)"
git push origin main
```

合并前先看一眼差异，确认只有 `1.0` 的新提交：

```bash
git log --oneline --graph main...1.0
git diff --stat main 1.0
```

然后打带注释的 tag 并推送：

```bash
git tag -a "$TAG" -m "Summerwave 0.3.0"
git push origin "$TAG"
```

## 3. 构建 `.pkg`（可选，但每个正式版都应有）

`.pkg` 的构建脚本是 [`scripts/build_pkg.sh`](../scripts/build_pkg.sh)，它把
Summerwave CLI、离线 Python、Python 轮子和 WaveUI 打进一个安装包。

### 3.1 先构建 universal 的 WaveUI app

```bash
cd ../WaveUI
scripts/make-app-bundle.sh --release --arch universal \
    --version 0.2.0 --out .build/pkg-app
```

确认是双架构：

```bash
lipo -archs .build/pkg-app/Summerwave.app/Contents/MacOS/Summerwave
# 期望包含 arm64 与 x86_64
```

### 3.2 构建 pkg

回到 Summerwave 仓库：

```bash
cd ../Summerwave
/bin/bash scripts/build_pkg.sh \
    --version "$VERSION" \
    --ref "$TAG" \
    --app ../WaveUI/.build/pkg-app/Summerwave.app \
    --out "dist/Summerwave-$VERSION.pkg"
```

脚本会：

1. 按 `install.sh` 里的 `MANIFEST_EOF` 只铺安装器真正会装的文件；
2. 从 `config/portable_python.toml` 读取两份 macOS Python，校验 sha256；
3. 从 `lib/install.sh` 读取 curl 版本与 sha256，把两份 macOS curl 放进包内
   `runtime/curl-<版本>/`，安装时用 `file://` 指向它；
4. 打包 `requests` / `packaging` / `urllib3` / `rich` 的离线 wheelhouse；
5. 用 `pkgbuild` + `productbuild` 生成未签名的 `.pkg`；
6. 输出文件名与 sha256。

注意：

- `--ref` 必须是已经推送的 tag，脚本用 `git archive` 取树；
- app 必须是 universal，否则脚本直接拒绝；
- `PKG_CACHE` 默认在 `~/Library/Caches/Summerwave/pkg`，重复打同一版会复用；
- 不要手工改 `dist/` 里的 pkg；改了就要重新算 sha256。

## 4. 生成并签名 install.sh

```bash
python3 scripts/build_installer.py \
    --version "$VERSION" \
    --ref "$TAG" \
    --out dist/install.sh

openssl dgst -sha256 -sign "$HOME/MD/密钥/private/macwave-rsa.key" \
    -out dist/install.sh.sig dist/install.sh
openssl dgst -sha256 -verify Keys/macwave-rsa.pub.pem \
    -signature dist/install.sh.sig dist/install.sh
```

`selfupdate` 验的是 **RSA 分离签名**（`openssl dgst -verify`），不是 GPG。
签名文件是 256 字节的二进制，不是 `-----BEGIN PGP SIGNATURE-----`。

`build_installer.py` 会把这一版的清单内嵌进 `install.sh`，清单取自 `--ref` 指向的
git 树。签名必须在生成之后做；之后不要再改 `install.sh`。

## 5. 准备卸载器

发布页也提供 `uninstall.sh`。它和安装器一样是可直接执行的脚本，直接复制当前版本：

```bash
cp lib/uninstall.sh dist/uninstall.sh
chmod 755 dist/uninstall.sh
```

## 6. 创建 GitHub Release

```bash
gh release create "$TAG" \
    dist/install.sh \
    dist/install.sh.sig \
    dist/uninstall.sh \
    "dist/Summerwave-$VERSION.pkg" \
    --repo SummerwaveOrg/Summerwave \
    --title "Summerwave 0.3.0" \
    --notes-file "docs/RELEASE-$VERSION.md"
```

0.2.0 起的 tag 带 `@时间戳`，不会触发 MacWave 4.x 的 `release-assets-check.yml`
（它只匹配 `vX.Y.Z`），所以不需要再补 MacWave 4.x 那种扁平源码资产与 `SHA256SUMS`。

## 7. 官网版本号

`Pages` 仓库的版本闸门会对照最新 release tag；不更新官网，工作流会红：

```bash
cd ../Pages
# 改 i18n.js 的 8 个 version.block 与 index.html 的两行兜底
python3 scripts/check_version.py --tag "$TAG"
git add i18n.js index.html
git commit -m "site: 最新版本 0.3.0（2026-12-05）"
git push origin main
```

## 8. 镜像

镜像的 `mirror-sync.sh` 会同步 Release 里的：

```text
install.sh
install.sh.sig
uninstall.sh
*.pkg
```

以及 `bottle/`、`deps/`。内置 curl 属于 `Runtime` 仓库，不在这个同步里；更新 curl
时按 [`MIRROR-SETUP.md`](./MIRROR-SETUP.md) 手动 rsync 到：

```text
<镜像根>/Summerwave/runtime/curl-<版本>/
```

发布后抽查：

```bash
curl -sI "$SUMMERWAVE_RUNTIME_DOMAIN/curl-8.23.0/curl@8.23.0.macos-arm64" | head -1
curl -sI "https://mirror.repohub.top/Summerwave/runtime/curl-8.23.0/manifest.json" | head -1
```

## 9. 一句话版本

```text
改 README / 写 RELEASE 说明 → 快进 main → 打 tag 并推送
→ 构建 universal app → build_pkg.sh → build_installer.py + RSA 签名
→ 复制 uninstall.sh → gh release create → 官网版本 → 镜像抽查
```
