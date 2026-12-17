# Summerwave 0.3.12

> 2026-12-17 · 安装根统一叫 `prefix`（`wave basedir` → `wave prefix`，另加 `wave --prefix`）；新增 `wave help`；恢复 `{命令}@{版本}` 带版本号链接；清掉旧项目残留。
> 上一版：[0.3.11](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.11%402026-12-16T1210Z)

## What's Changed

* Rename `wave basedir` / `base_dir` to `wave prefix` / `prefix`, and add `wave --prefix` (Homebrew-style bare path) — (no issue)
* Add `wave help` as an alias for `wave -h` (supports `--zh` / `--en`) — (no issue)
* Restore `{command}@{version}` links for every installed command and version; `wave relink --all` backfills existing trees — (no issue)
* Label old MacWave (>= 1.0) version references and replace legacy `~/.local/macwave` paths — (no issue)
* Unify install-root wording to `prefix` across comments, docs, scripts and tests — (no issue)

**Full Changelog**: https://github.com/SummerwaveOrg/Summerwave/compare/v0.3.11%402026-12-16T1210Z...v0.3.12%402026-12-17T0532Z

---

# 中文说明

## 一、安装根统一叫 `prefix`

- `wave basedir` 改名 `wave prefix`，模块 `lib/basedir.py` → `lib/prefix.py`，测试与 man 页同步改名。
- 新增 `wave --prefix`：对齐 `brew --prefix`，直接输出裸的绝对安装路径；`wave prefix [--raw]` 子命令保留。
- `wave version --json` 与 `wave status --json` 的字段 `base_dir` → `prefix`（WaveUI、Pages 已同步）。
- 内部命名一并对齐：`load_base_dir()` → `load_prefix()`、`DEFAULT_BASE_DIR` → `DEFAULT_PREFIX`、`lib/install.sh` 的 `BASE_DIR` → `PREFIX`；注释、文档、测试里的安装根占位符 `<base>` → `<prefix>`。

## 二、新增 `wave help`

`wave help` 与 `wave -h` 输出完全一致，支持 `--zh` / `--en`；已加入命令表、帮助、man/info 手册与 README。

## 三、恢复 `{命令}@{版本}` 带版本号链接

- 安装时同时创建 `bin/{命令}@{版本}`（sudo 包在 `sbin/`）与不带版本号的 `bin/{命令}`；整树包 `bin/` 下所有可执行文件也各有一条带版本号链接。
- `--no-link` 只跳过不带版本号的链接，带版本号链接照建。
- `wave link` / `wave relink` 会补齐缺失的带版本号链接；`wave unlink` 不动它们；卸载时一并清理。
- 已有安装树运行 `wave relink --all` 即可补齐（例如 `python3@3.15.2` 就能直接调用）。

## 四、清理旧项目残留

- 注释与现行文档中属于旧项目 **MacWave（≥ 1.0）** 的版本号统一加上 `MacWave` 前缀，避免与 Summerwave `0.x` 混淆。
- 遗留的 `~/.local/macwave` 路径改为新的固定安装根（macOS `/opt/macwave`、Linux `/home/linuxwave/.linuxwave`）。
- 镜像 / API 地址占位符改用 `<url>`，不再与安装根混用。

## 五、升级

```bash
wave selfupdate
```

已有安装树如需补齐带版本号链接，升级后执行一次：

```bash
wave relink --all
```
