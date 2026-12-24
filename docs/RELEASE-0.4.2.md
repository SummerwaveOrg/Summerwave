# Summerwave 0.4.2

> 2026-12-24 · 新增 `wave changelog` 打印发布说明；升级整树包后清理旧版附属命令的残留链接；`wave doctor` 的悬空链接修复建议指向所属包名。
> 上一版：[0.4.1](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.4.1%402026-12-24T0619Z)

## What's Changed

* Add `wave changelog [<version>] [--zh|--en]` to print the release notes from the
  GitHub release; `wave selfupdate --check` and `--dry-run` now point to it — (no issue)
* Fix stale commands left by tree-package upgrades (for example python3
  3.15.2 -> 3.15.3): `create_link` now removes unversioned links of the same
  package that the chosen version no longer provides, and versioned links
  whose version directory is gone — (no issue)
* `wave doctor` no longer suggests `wave link <command>` for dangling links
  that belong to a tree package's extra commands. It reads the owner package
  from the link target and suggests `wave link <package>` when installed,
  otherwise `wave unlink <package>` — (no issue)
* Tests: `link_test.sh` covers stale-link pruning after a tree upgrade;
  `doctor_test.sh` covers the owner-package fix hints — (no issue)

**Full Changelog**: https://github.com/SummerwaveOrg/Summerwave/compare/v0.4.1%402026-12-24T0619Z...v0.4.2%402026-12-24T0828Z

---

# 中文说明

## 一、`wave changelog`：升级前先看改了什么

- `wave changelog` 打印最新 release 的正文；`wave changelog 0.4.2` 按版本段匹配 tag。
- 发布说明里英文、中文两段用 `---` 分隔时，按界面语言只打印对应的一段，也可用
  `--zh` / `--en` 强制。
- `wave selfupdate --check` 与 `--dry-run` 会提示用 `wave changelog` 查看更新内容。

## 二、整树包升级后清理旧版附属命令的链接

升级整树包（例如 `python3` 3.15.2 → 3.15.3）时，旧版 `bin/` 里由 pip 装进去的命令
（`pyinstaller`、`pygmentize`、`macho_dump` 等）在新版中不再存在，而它们的不带版本号
链接还留在 `<prefix>/bin/` 并指向已删除的旧版本目录，之后 `wave doctor` 会报一串死链。

现在 `create_link` 在重新链接后会摘掉同包「当前版本不再提供」的不带版本号链接，以及
版本目录已经不存在的带版本号链接；安装、升级、`wave link <包名>` 都会自动清理。

## 三、`wave doctor` 的修复建议指向所属包名

以前任何悬空链接都建议 `wave link <链接名>`，但整树包的附属命令名并不是包名。
现在从链接目标路径里认出所属包：

- 包还在 → `wave link <包名>`（同时会清掉旧版残留链接）
- 包已卸载 → `wave unlink <包名>`

## 四、升级

```bash
wave selfupdate
```
