# Summerwave 0.4.0

> 2026-12-19 · 包别名（`wave install openjdk` → `java`）；`wave -V` 探活不再被 `defaults`/`git` 卡住；`wave info` 对不存在的包给出明确报错；CLI 参数分发移入 `cli/args.py`；构建目录迁到 `Ports` 仓库。
> 上一版：[0.3.12](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.12%402026-12-17T0532Z)

## What's Changed

* Add package aliases: `_<name>@common` gains an optional `aliases:` list, `ALIASES.toml` and `catalog.json` carry the mapping, and every command that takes a package name resolves aliases before fetching — (no issue)
* Add aliases for 42 SeaLane packages (`java` → `openjdk` / `jdk`, `rg` → `ripgrep`, `aria2c` → `aria2`, GNU `g*` tools → their upstream names, and more) — (no issue)
* `wave list` shows aliases next to the canonical name (`java@21.0.13.1 (alias: openjdk)`), `--json` includes `aliases`, and `--raw` keeps the real installed names — (no issue)
* `wave search` matches aliases; `wave info` resolves aliases and reports the `aliases` field — (no issue)
* `wave info <missing>` now says the package is not in the index (with a suggested name / `wave search` hint) instead of only printing `Installed versions: None` — (no issue)
* Fix `wave -V` (and version probes) hanging in some cases: language detection is now lazy, `-V` / `--prefix` short-circuit before environment checks, and argument dispatch lives in `cli/args.py` — (no issue)
* Move build recipes to the `SummerwaveOrg/Ports` repository — (no issue)
* Support the JDK `Contents/Home` layout when preparing bottles — (no issue)
* `wave selfupdate` skips the first-install PATH hints — (no issue)
* Upload and backfill only artifacts that actually reached Bottle — (no issue)
* Remove committed release artifacts from the repository — (no issue)
* Split agent guidance into `AgentsSkills/`; add CI coverage for aliases; document `java`, `pipx`, `tsc`, `gmakeinfo` — (no issue)

**Full Changelog**: https://github.com/SummerwaveOrg/Summerwave/compare/v0.3.12%402026-12-17T0532Z...v0.4.0%402026-12-19T0810Z

---

# 中文说明

## 一、包别名

SeaLane 的 `_<包名>@common` 可以声明 `aliases:`（与 `deps:` 同形，支持多个），例如：

```
aliases: "openjdk"
         "jdk"
```

- 生成端把别名写进索引根的 `ALIASES.toml`（TOML `[aliases]` 表）和 `catalog.json` 的 `meta.aliases`；客户端优先读快照，没有快照时读 `ALIASES.toml` 并缓存到 `var/cache/index/aliases`。
- `install` / `upgrade` / `reinstall` / `uninstall` / `info` / `latest` / `search` / `link` / `unlink` / `linkquery` 都认别名。
- 别名只参与**输入解析**：`wave install openjdk` 解析为规范包名 `java`，安装目录仍是 `Shore/java/<版本>/`、链接仍是 `bin/java`，不会生成 `bin/openjdk`；`wave list` 显示 `java@21.0.13.1 (alias: openjdk)`（多个时 `(aliases: …)`，按字母序）。`--raw` 保持真实安装名，`--json` 增加 `aliases` 字段。
- 真实包名永远优先于别名（精确包名 → 忽略大小写包名 → 精确别名 → 忽略大小写别名）；生成端也会跳过与真实包名撞车的别名。坏掉的 `ALIASES.toml` 只当没有别名，不会让命令失败。
- 已为 42 个软件包补齐共 51 个别名，包括 `openjdk`/`jdk` → `java`、`ripgrep` → `rg`、`aria2` → `aria2c`、`7z`/`7zip` → `7zz`、`git-delta` → `delta`、`helix` → `hx`、`neovim` → `nvim`、`nushell` → `nu`、`miller` → `mlr`、`skim` → `sk`、`superfile` → `spf`、`tealdeer` → `tldr`、`opentofu` → `tofu`、`typescript` → `tsc`、`youtube-dl` → `yt-dlp`，以及 GNU 工具的 `bash`/`make`/`patch`/`sed`/`stat`/`tar`/`wget` → 对应的 `g*` 包等。

## 二、`wave -V` 不再卡住

- `wave version --json`、`wave version` 与普通命令不再在分发前强制探测语言（`detect_lang()` 会调用 macOS `defaults`，cfprefsd 卡住时会一直等）；只有真要打印帮助/文案时才探测。
- `-V` / `--version` / `--prefix` 在 `check_environment()` 之前短路返回；后者在状态文件缺失且位于 git 仓库时会跑 `git rev-parse`，有些机器上可能卡住（例如未装 Xcode 命令行工具）。
- 顶层参数解析与命令分发从 `lib/wave.py` 拆到 `cli/args.py`，`wave.py` 只保留入口职责。

## 三、`wave info` 对不存在的包说清楚

以前 `wave info foo` 只打印 `Name: foo` 与 `Installed versions: None`，看起来像「包存在但没装」。现在默认输出会直接报错并退出 1：说明名字不在索引里、给出拼写最接近的包（`did you mean ...? try: wave info <name>`）以及 `wave search` 提示；索引不可读时则明确归为网络问题。`--json` / `--yaml` / `--toml` / `--raw` 的既有结构不变。

## 四、其它更新

- 构建配方从本仓库迁到 `SummerwaveOrg/Ports`，发布相关的旧产物（`release-4.6.0/`）已移出仓库。
- `scripts/prepare_bottle.py` 与 `fill_missing_artifacts.py` 支持 JDK 的 `Contents/Home` 布局。
- `wave selfupdate` 跳过首次安装的 PATH 提示。
- `fill_missing_artifacts.py` 只上传真正到达 Bottle 的产物，并只把已上传的行回写索引；`--no-upload` 不再写索引。
- 同步载荷的 CI 安装 `packaging`；代理协作说明拆到 `AgentsSkills/`；新增 `scripts/alias_test.sh` 并接入 GitHub Actions 与 CircleCI。
- README / SeaLane 列表补充 `java`、`pipx`、`tsc`、`gmakeinfo`。

## 五、升级

```bash
wave selfupdate
```
