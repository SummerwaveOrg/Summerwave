# Summerwave 0.2.0

> 2026-12-03 · 0.1.x 之后的第一个「有对外的机器接口」的版本。
> 上一版：[0.1.4](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.1.4%402026-12-03T0956Z)

这一版没有改安装布局，也没有删任何东西。它做的是另一件事：**把 CLI 变成能被程序
可靠调用的东西**，因为 WaveUI（桌面端）要发包给不懂命令行的用户。契约写在
[`docs/CLI-CONTRACT.md`](./CLI-CONTRACT.md)。

## 一、给图形界面的接口

| 命令 | 用途 |
| --- | --- |
| `wave version --json` | `version` / `protocol` / `capabilities`。界面据此判断对面这份 CLI 会不会某条命令，而不是等命令失败再猜 |
| `wave catalog --json` | 整份索引的投影（包名、描述、本机能装的版本），浏览页一次拿全 |
| `wave outdated --json` | 只列真的有新版的已装包；无事可做时输出 `[]`，不是沉默 |
| `wave latest --json` | 每个包一行，带 `status`（`update-available` / `up-to-date` / `local-is-newer` / …） |
| `wave mirror get --json` / `set` / `unset` | 镜像地址与凭据可被程序读写 |
| `error.code` | `--json-progress` 的 error 事件带稳定分类码（`E_NETWORK` / `E_TLS` / `E_NOT_FOUND` / `E_DECLINED` / …） |
| `-y / --yes` | 三处询问（min_os、`--skip-ssl`、`-X` 删旧版本）统一按同意处理 |

## 二、本地索引

`wave info` 回答一个包以前要取三份文件，浏览页铺开就是几百次请求。现在索引在服务器
上另有一份**单文件投影** `catalog.json`（约 400 KB / 183 个包），客户端存在
`<安装根>/var/cache/index/` 里，六小时一次条件请求（304 只更新 mtime），校验和对不上
就拒绝替换。`info` / `search` / `latest` / `install` 的版本解析都优先读它，读不到就
退回逐文件取件 —— 快照是加速手段，不是功能前提。

## 三、配置不再只活在 shell 里

镜像地址与凭据以前只能 `export`。**从 Finder 双击启动的图形界面看不到任何 shell
环境变量**，于是它在用户机器上永远退回官方默认地址。现在：

```bash
wave mirror set api https://mirror.example.cn/Summerwave/sealane/HEAD
```

写进 `~/Library/Application Support/Summerwave/env.sh`（Linux：
`~/.config/summerwave/env.sh`，权限 0600），每条命令都会读。真正的环境变量仍然优先。

## 四、修掉的 bug

- **`wave latest` 报假更新**：它没按平台标签过滤，macOS 上会看到
  `26.06 → 26.06.linux-amd64 可更新`。`install` 的版本清单有同一个根因 ——
  别的平台上更高的版本会被当成可装版本，装到下载那步才 404。
- **静默模式下 `-X` 会直接删掉所有旧版本**：删除不可撤销，现在问不到人就保留
  （要删就加 `--yes`）。
- **`--skip-ssl` 在问不到人时默默当成同意**：现在明确失败，并告诉用户加 `-y`。

## 五、升级

```bash
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh \
  -o install.sh && /bin/bash install.sh
```

装好的 0.1.x 也可以直接 `wave selfupdate`。
