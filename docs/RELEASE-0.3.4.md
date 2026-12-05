# Summerwave 0.3.4

> 2026-12-05 · 0.3.3 的权限补丁。升级安装不再把 sudo 包的 `0700` 放宽成 `775`。
> 上一版：[0.3.3](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.3%402026-12-05T1404Z)

## 一、升级不再破坏 sudo 包权限

0.3.3 的安装器在收尾时会把整个安装根交给 `root:<admin>` 并执行：

```bash
chmod -R u+rwX,g+rwX,o+rX,o-w /opt/macwave
```

这一步的本意是让管理员组能继续装包，但它也会把 sudo 包（目前只有 Linux
版 `palera1n`）的目标从 `0700 root:wheel` 改回 `775`。结果是升级一次之后，普通用户又能
直接执行这些命令。

0.3.4 在每次交还整棵树之后重新扫描 `Shore/*/*/.needs_sudo`：

- 整树包：把包内的 `bin/` 收回 `0700 root:wheel`；
- 单文件包：把顶层的可执行文件收回 `0700 root:wheel`；
- 普通包不动；
- `sbin/` 目录保持 `0755 root:wheel`。

已安装 0.3.3 的机器执行一次：

```bash
wave selfupdate
```

安装器会顺带修复现有 sudo 包的权限。确认：

```bash
ls -ld /opt/macwave/Shore/palera1n/*/bin 2>/dev/null
# Linux 版应为 drwx------ root wheel
```

## 二、索引数据

- `palera1n` 只在 Linux 版本记录上带 `sudo: "true"`；macOS 官方用法是
  `palera1n -l`，不需要 sudo，因此 macOS 记录不带这个字段。
- `checkra1n` 在 macOS 上实测普通用户可直接运行，4 条 macOS 记录都不带 `sudo`。
- 两条 Linux 记录（`gsed`、`dos2unix`）误带的 macOS `min_os` 已删除。
  `min_os` 是 macOS 版本记录的可选字段；Linux 记录不需要它。

## 三、.pkg

同时提供 `Summerwave-0.3.4@2026-12-05T1411Z.pkg`。
