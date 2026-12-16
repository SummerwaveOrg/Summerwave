# Summerwave 0.3.11

> 2026-12-16 · `wave doctor` 多了两条只提醒的检查：`unwaved`（不是 wave 放进去的东西）与 `missed`（收据记着却已经不在 `bin/` 里的命令）。
> 上一版：[0.3.10](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.10%402026-12-15T1450Z)

## What's Changed

* `wave doctor` reports `unwaved`: a `bin/`/`sbin/` entry or `Shore/` package that wave did not install — (no issue)
* `wave doctor` reports `missed`: commands a receipt records that no longer resolve from `bin/`/`sbin/` — (no issue)

**Full Changelog**: https://github.com/SummerwaveOrg/Summerwave/compare/v0.3.10%402026-12-15T1450Z...v0.3.11%402026-12-16T1210Z

---

# 中文说明

## 一、`unwaved`：不是 wave 放进去的东西

仿 `brew doctor` 的 `unbrewed`。wave 往树里放东西只有两种样子：`bin/`、`sbin/` 里
一条指向树内的软链接，以及 `Shore/<名>/<版本>/` 里的一份 Note 收据。对不上的就是
外来物——用户手搬进来的可执行文件、指向树外的链接、手工解压的包目录。

只提醒（note）：用户自己放的东西未必是错的，只是 wave 不认识它。每条发现都附上
「如果不是你放的，删掉它」。悬空链接归原来的 `links` 那条，不重复报。

## 二、`missed`：收据里记着的命令不见了

`installed` 看的是版本目录的结构（同名可执行文件在不在）；这条看的是**收据**：
Note 的 `commands` 写了几条命令，每条都该有一条从 `bin/` 或 `sbin/` 解析得到文件的
链接。用户把可执行文件挪走——挪的是 `bin/` 里的链接还是 `Shore/` 里的实体——都会
在这里对不上号，并给出 `wave reinstall <名>@<版本>`。

只认记了 `commands` 的收据（0.1.0 起）；没链接过的（`--no-link`）和依赖树
（`requested: false`）不算缺。

## 三、顺带

- 两条都是 **note**，不计入 `wave doctor` 的退出码（退出码仍是「发现的问题数」）。
- `wave doctor --list-checks` 现在有十项；英文 / 中文的 `desc`、man 页与 info 一并更新。
- `scripts/doctor_test.sh` 加了第 10、11 两节：健康树不误报、坏树必须报出、退出码不变。
