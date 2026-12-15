# Summerwave 0.3.10

> 2026-12-15 · 镜像不再每轮白下一遍（#15）；ollama 在镜像上只留最新一版；单文件产物按命令名落盘。
> 上一版：[0.3.9](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.9%402026-12-12T0426Z)

这一版改的几乎全是**打包与镜像工具链**：`wave` 客户端的行为与 0.3.9 相同，
装在机器上的字节也没变 —— 换的是"给镜像喂数据"和"给用户打瓶子"的那一侧。

## What's Changed

* Retention and payload sync no longer fight each other — #15 — https://github.com/SummerwaveOrg/Summerwave/issues/15
* ollama keeps only its newest version on the mirror (1.9 GB per payload) — (no issue)
* Single-file payloads land under the package's command name, not the upstream name — (no issue)
* `prepare_bottle.py --flatten` for payloads whose top directory is a content name — (no issue)
* `fill_missing_artifacts.py` records its own tsv row and passes the audit override through — (no issue)
* `relocate_rpath.py`: a bare `@loader_path` rpath means the file's own directory — (no issue)
* Docs: redact the mirror credential that had been pasted into a log excerpt — (no issue)

**Full Changelog**: https://github.com/SummerwaveOrg/Summerwave/compare/v0.3.9%402026-12-12T0426Z...v0.3.10%402026-12-15T1450Z

---

# 中文说明

## 一、保留策略与下载互相打架（#15）

镜像每轮同步的第 5 步把索引里的产物全下一遍，第 5.5 步再按 `KEEP_VERSIONS` 剪回
每个 `(包, os, 架构)` 最新的 N 个 —— 于是每轮都在**重新下载上一轮刚删掉的东西**。
2026-12-10 实测一轮白下约 10 GB，40 GB 的盘经常被这一来一回打满。

现在 `sync_payloads.py` 的 `retention_filter()` 复用 `prune_payloads.plan()` 的那套选择
（含每包覆盖表 `KEEP_OVERRIDES`），两步再也不会各说各话。**索引记录不动**：`wave install
pkg@旧版` 照样看得到版本，只是镜像上不再替它留文件 —— 该问"要不要回退上游"的还是照问。

## 二、ollama 只留最新一版

ollama 的单个产物 1.7–1.9 GB（自带两份 cuBLAS），`KEEP_VERSIONS=3` 光一个包就要
11 GB 的盘。`KEEP_OVERRIDES = {"ollama": 1}` 是唯一的一张表：`prune_payloads.py` 用它剪，
`write_mirror_policy.py` 也 import 它写 `mirror.json`，两边不会漂；命令行另有
`--keep-package NAME=N` 临时增减。

## 三、打包工具链的四处修正

- **单文件产物按 `bin_name` 落盘**。`wave install jq` 一直在打印
  `🌊 Warning: No file named 'jq' found, using jq-macos-arm64.` —— 根因在打包侧：
  `extract()` 把上游裸二进制按记录的 `file:` 名落盘，归档里唯一的成员就永远对不上
  `bin_name`。现在按 `_<名>@common` 的 `bin_name` 落盘（读不到就用包名兜底）。
  归档次不受影响（成员名本来就来自归档本身），**只有单文件产物**受影响。
- **`prepare_bottle.py --flatten`**：python-build-standalone 的 `install_only` 把整棵树
  放在唯一的 `python/` 下，而 `flatten_wrapper()` 故意不肯下沉它（conda 包确实可能
  在根部就叫 `python/`）。加一个按次开启的开关，而不是塞进 `--all` 的默认行为。
- **`fill_missing_artifacts.py` 自己写 tsv**：`--tsv` 只接在 `--all` 批量路径上，
  单条构建时"built 39, uploaded 39"却什么都没写进 tsv，索引里还是旧 file 与旧 sha256。
  `build_one` 现在自己算 sha 并追加那一行。另把 `--allow-apple-third-party` 透传下去
  （有几个上游 macOS 构建链系统 libiconv，静态体检会拒）。
- **`relocate_rpath.py` 认裸 `@loader_path`**：ollama 的 CPU 后端 `.so` 写的
  `LC_RPATH=@loader_path` 没有尾斜杠，旁边还挂着构建机路径；旧判据只认 `@loader_path/`，
  于是"删掉外来 RPATH 就没人能解析" → 拒绝出包，整棵 ollama macOS 树打不出来。

## 四、顺带

- `docs/CI-AND-PITFALLS.md` 里一段日志摘录带着真实的 `user:password@mirror…`（仓库是公开的）。
  已脱敏并加了一行提醒：贴日志走 `domains.redact_url`（它本来就会把 userinfo 打成 `******`）。
- 删掉遗留的 `NOTICE` 与一个没用的 `test/` 目录。
- `scripts/relocate_test.sh` 补了 4c 用例（裸 `@loader_path` 的 RPATH 场景）。
