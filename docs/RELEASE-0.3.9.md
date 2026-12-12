# Summerwave 0.3.9

> 2026-12-12 · 断点续传终于可靠；`.tar.zst` 能解了；新增 `wave update` 与 `wave selfupdate --check`。
> 上一版：[0.3.8](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.8%402026-12-10T0720Z)

## What's Changed

* Answering "retry" at the prompt restarts the download from zero — #16 — https://github.com/SummerwaveOrg/Summerwave/issues/16
* Resume trims the tail and verifies the sha256 during the download — #16 — https://github.com/SummerwaveOrg/Summerwave/issues/16
* Ollama Linux payloads cannot be mirrored: no `.tar.zst` support — #14 — https://github.com/SummerwaveOrg/Summerwave/issues/14
* Escaping hard links were not refused, and links were checked only after they reached disk — (hardening, no issue)
* `wave update` refreshes the index (and says it is not `upgrade`/`selfupdate`)
* `wave selfupdate --check` reports whether a newer wave exists, and changes nothing

**Full Changelog**: https://github.com/SummerwaveOrg/Summerwave/compare/v0.3.8%402026-12-10T0720Z...v0.3.9%402026-12-12T0426Z

---

# 中文说明

## 一、慢链路上下不完的包（#16）

镜像慢的时候 `wave reinstall python3` 会超时；在终端回答 `y` 重试，进度反而**倒退**
（4% → 1%）。原因是两条重试路径分岔了：非交互的自动重试会重算 `Range` 接着下，
而终端里回答 `y` 的那条只是 `continue`，请求仍然是 `wb` 模式、没有 `Range`。
在一次下不完的链路上，这等于永远下不完。

0.3.9 里三条路共用同一个「接着下」的入口。而「续传」本身也有一个坑：上一轮被掐断时
最后落盘的字节可能只写了半个块，它在本地看不出任何异常，只有**整包下完算完 sha256**
才会暴露——那时包已经白下，用户还得再来一遍。所以续传前先**剪掉末尾 256 KiB**
（约等于 8 倍于最坏情况的损坏窗口：传输块 8 KiB + 未刷缓冲 8 KiB + 文件系统页 16 KiB），
再从剪完的位置要 `Range`；`floor` 保证只剪「这一轮新写的」，重试十次不会累积丢掉十份。

另加两道闸：`206` 的 `Content-Range` 起点与我们请求的不符、`416` 的总长与磁盘上的
文件不符，都作废重下；索引里的 `sha256` 现在也在**下载阶段**校验一次，续传拼出来的
文件一旦不符就打印一行提示、整包重下一次（仅一次），而不是等到解压阶段才炸。

## 二、`.tar.zst` 解不开（#14）

Ollama 的 Linux 产物只发 `.tar.zst`。打包机是 Python 3.10，`tarfile` 不认 zstd，
而 `prepare_bottle.py` 的 `extract()` 把 `.tar.zst` 直接交给了它——四个产物每轮同步都
404，镜像的 `rc=1` 与 `ALERT` 一直挂着，就是这个原因。

现在按「对系统依赖越少越好」的顺序试：`tarfile`（Python 3.14 原生支持 zstd）→
`compression.zstd` → `tar --zstd` → `zstd`/`unzstd` 管道。客户端侧的解压入口也从
`pkg/pkgunzip.sh` 改名为 **`pkg/unarchive.sh`**：它是唯一一处「把扩展名映射到工具」
的地方，不该以某一种格式命名，判断也终于只写了一遍。

## 三、链接检查补了一个洞

产物里的符号链接一直有检查（越界即拒绝），但**硬链接完全没有**。实测：一个只含
`hard -> /etc/hosts` 的 tar 经 `tarfile` 解出来是**真的硬链接**（与 `/etc/hosts`
同一个 inode），而 `--check-links` 返回 0。后果与越界符号链接一样：后续的重定位写入
或卸载会作用到树外的原件。

硬链接没有「目标路径」可查，事后只能靠计数判断（`st_nlink` 大于树内持有该 inode 的
路径数 ⇒ 还有一条名字在树外），所以真正的拦截放在**解压那一刻**：`.conda` 与
`.tar.zst` 两条 Python 路径都挂上 `tar_guard()`，越界链接（含硬链接）在落盘前就中止，
什么都还没写出去。这也顺手关掉了「写穿」的窗口（归档里先放 `x -> /etc`、再用成员
`x/passwd` 写）。

## 四、新增两条命令

```bash
wave update                  # 刷新索引（不装、不升级任何包，也不动 wave 自己）
wave selfupdate --check      # 只回答「wave 有没有新版」，什么都不改
wave selfupdate --check --json   # {"current": …, "latest": …, "update_available": …}
```

`wave update` 存在的原因是大家都习惯 apt / brew 的 `update`；它每执行一次都会说一句
「没有安装或升级任何东西」，因为这个动作不能悄悄变成「改系统」。

`--check` 以前**不在白名单里却被静默忽略**，于是 `wave selfupdate --check` 会真的开始
更新——一个用来「先看看」的旗标反过来改系统。现在它只取一次版本数据就停下。

## 五、顺带

- `scripts/mirror-local.sh`：镜像不可达时，把几个包的索引与产物摊成本地静态树再起服务，
  `wave install` 就能装成功（`wave` 没有 `--from-file`）。
- 修了两个从 0.3.7 起就一直红的测试（版本号 fixture 的排序语义、旗标前缀报错文案）。
