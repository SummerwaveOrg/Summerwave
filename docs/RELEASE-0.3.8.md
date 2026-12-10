# Summerwave 0.3.8

> 2026-12-10 · 修 0.3.7 升级路径上的两个问题。
> 上一版：[0.3.7](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.7%402026-12-10T0651Z)

0.3.7 发布后从 0.3.6 升级时踩到的问题，编号接着上一版走（#12、#13）。

## What's Changed

* Upgrade aborts when an existing directory belongs to another user — #12 — https://github.com/SummerwaveOrg/Summerwave/issues/12
* Receipts record `root` as the installer when run under sudo — #13 — https://github.com/SummerwaveOrg/Summerwave/issues/13

**Full Changelog**: https://github.com/SummerwaveOrg/Summerwave/compare/v0.3.7%402026-12-10T0651Z...v0.3.8%402026-12-10T0720Z

---

# 中文说明

## 一、升级被一个「不属于自己的目录」中断（#12）

从 0.3.6 升级到 0.3.7 时，安装在中途退出：

```text
chmod: Unable to change file mode on /opt/macwave/libexec: Operation not permitted
🌊 Installation did not finish (exit 1).
```

这不是「权限不够」（那会是 `Permission denied`），而是 **EPERM：当前用户不是这个
目录的属主**。`/opt/macwave` 是 `root:admin`、2775，管理员组可以直接往里写，所以
安装器判定不需要提权；但 `libexec/` 是更早一次用 sudo 建的、属主是 root，而
`chmod` 要求属主（或 root）——组写权限帮不上，在 `set -eE` 下直接把整次升级打断。

那条 `chmod` 的目的是「可遍历」，不是数字 755。所以改成：模式改不动时退一步检查
读位与遍历位，已经能用就保留原模式继续；只有真的不可遍历才失败，并明确提示用
`sudo` 重跑。

## 二、sudo 安装被记成 `root` 装的（#13）

`installing_user()` 取的是 euid 对应的用户名，于是所有经 sudo 安装的包收据里都是
`installed_by_user: root`。WaveUI 上 122 个包一律显示「用户 root 安装」——这个字段
本来是为了在一台多管理员的机器上说清「谁装的」，记成 root 等于没记。

改为 euid 为 0 时优先用 `SUDO_USER`（sudo 特意保留的原始用户），只有在真正的
root shell 或 CI 里才记 `root`。

注意：历史收据不会自动改写，这条修复只对**之后**的安装生效。

## 三、升级

```bash
wave selfupdate
```

## 四、.pkg

同时提供 `Summerwave-0.3.8@2026-12-10T0720Z.pkg`。
