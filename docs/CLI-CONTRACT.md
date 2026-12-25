# CLI 契约（给图形界面）

> 0.2.0 起生效。这份文档描述的是**程序与程序之间**的约定：字段名、取值、退出码。
> 人类可读的输出不在这里，它随时可以改。
>
> 唯一的判据是代码：`cli/commands.py`（命令与旗标）、`lib/errorcode.py`（失败分类）、
> `cli/help.py` 的 `version_document()` / `lib/catalog.py` 的 `as_document()`。
> 改这三处必须同步改这里，`test/cli/commands_test.bash` 与 `test/meta/docs_test.bash` 会拦一部分。

## 一、先探活：`wave version --json`

```json
{
  "version": "0.4.2@2026-12-24T0828Z",
  "protocol": 1,
  "capabilities": ["catalog", "catalog-json", "doctor", "index", "json-progress",
                   "latest", "latest-json", "outdated", "outdated-json", "status",
                   "status-json", "…"],
  "platform": "macos-arm64",
  "prefix": "/opt/macwave"
}
```

| 字段 | 含义 |
| --- | --- |
| `version` | 安装树里的版本（`<版本>@<时刻>` 或纯版本号） |
| `protocol` | 契约号。**加字段不改号，改含义才加号。** 界面应当拒绝比自己认得的更高的号 |
| `capabilities` | 这份 CLI 能做什么，**从命令表与旗标表推出来**：每条 listed 命令的名字、每个命令的 `<命令>-json`、以及 `json-progress` |
| `platform` | `<os>-<arch>`，词表封闭：`macos`/`linux` × `arm64`/`amd64` |
| `prefix` | 安装根，排查问题时最常被问到的那个路径 |

`wave -V --json` 输出完全相同（GUI 常用 `-V` 探活）。没有 `protocol` 的就是老版本。
单独的 `wave -V` / `wave --version` 由 shell 启动器直接读取 `<prefix>/var/config.sh` 回答，
不启动 Python；输出与 `cli/help.py` 的 `print_version` 逐字一致。

## 二、浏览：`wave catalog --json`

```json
{
  "schema": 1,
  "generated_at": "2026-12-03T13:00:00Z",
  "packages": [
    {"name": "jq", "description": "Command-line JSON processor",
     "kind": "pkg", "latest": "1.8.2", "versions": ["1.8.2", "1.7.1"]}
  ]
}
```

- `versions` **只列本机能装的版本**（别的平台的记录不在里面），从新到旧。
- `kind` 是 `pkg`（软件包，有可执行文件）或 `deps`（依赖，被别的包带进来）。
- 数据来自本地快照，第一次调用会下载（约 400 KB），之后六小时内不再请求服务器。
- 失败时：退出码非 0，`--json-progress` 模式下带 `E_NETWORK` 之类的事件。

## 三、有没有更新：`wave outdated --json`

```json
[{"name": "jq", "installed": "1.7.1", "latest": "1.8.2", "status": "update-available"}]
```

- 只列 `update-available`；**没有可更新的时候是 `[]`**（不是空输出、不是沉默）。
- `wave outdated --all --json` 保留其余状态行。
- `status` 取值固定（`lib/latest.py` 的 `STATUS_CODES`，只加不改）：

| 值 | 含义 |
| --- | --- |
| `update-available` | 索引里有更新的版本 |
| `up-to-date` | 一样新 |
| `local-is-newer` | 本机装的反倒更新（本地装的开发版） |
| `not-installed` | 没装 |
| `not-in-index` | 名字不在索引里 |
| `no-version-list` | 索引里有名字、镜像没有它的版本清单 |
| `index-unreadable` | 索引读不出来（网络/证书） |

## 四、失败：`error.code`

`--json-progress` 的每一行都是一个 JSON 对象，失败时最后一条是：

```json
{"event": "error", "code": "E_NOT_FOUND",
 "message": "no package named 'jqjq' in the index",
 "hint": ["did you mean `jq`? try: wave info jq", "…"]}
```

| 码 | 下一步通常是什么 |
| --- | --- |
| `E_NETWORK` | 换网络 / 检查代理 / 稍后重试 |
| `E_TLS` | 证书问题：找管理员换证书，或确认镜像地址 |
| `E_HTTP` | 对端 5xx：稍后重试，或找镜像管理员 |
| `E_NOT_FOUND` | 名字拼错，或者镜像缺这份数据 —— 让用户核对名字 |
| `E_DATA` | 索引记录有缺陷：报告给管理员，用户这边无解 |
| `E_PERMISSION` | 要提权（`sudo wave install …`），或者安装树不可写 |
| `E_DISK` | 清理磁盘 |
| `E_LOCKED` | 另一个 wave 正在跑，等它结束 |
| `E_DECLINED` | 用户在询问里答了否，或者没有终端可问（加 `-y`） |
| `E_USAGE` | 命令行本身写错（未知旗标、命令用错） |
| `E_FAILED` | 归不进上面任何一类 |

**不要匹配 `message`**：那是给人看的，会跟着翻译与措辞变。

## 五、提问与同意：`-y / --yes`

安装路上最多问三件事：包声明的 macOS 比本机新、你写了 `--skip-ssl`、`-X` 会删旧版本。

| 情形 | 行为 |
| --- | --- |
| 带 `-y / --yes` | 三处都按同意处理，不提问 |
| 能问人（有 tty、没 `-s`、没 `--json-progress`） | 逐个问，`y/Y` 才继续 |
| 问不到人又没 `--yes` | 三处都按**拒绝**处理：不装、不跳校验、旧版本留着 |

所以界面上要「静默地按用户点的那一下执行」，就得带 `--yes`。

## 六、镜像设置：`wave mirror`

```bash
wave mirror get --json          # {"mirrors": [{"name": "api", "env": "SUMMERWAVE_API_DOMAIN",
                                #                "source": "file", "value": "https://…"}, …]}
wave mirror set api https://…   # 写进用户级设置文件
wave mirror unset api           # 删掉
```

- `set` 之前会校验地址；不合法的直接拒绝，不会存下去。
- `source` 是 `env`（环境变量）/ `file`（设置文件）/ `default`（内置）/ `unset`。
- 值里的密码在 `get` 与表格输出里一律打码；只有 `--show-password` 才给出真值。
- 设置文件：macOS `~/Library/Application Support/Summerwave/env.sh`，
  Linux `~/.config/summerwave/env.sh`，权限 0600。**从 Finder 启动的 GUI 靠它**拿地址。

## 七、本地索引维护

```bash
wave index status --json   # {"path": "…", "exists": true, "age_seconds": 120,
                           #  "fresh": true, "packages": 183, "generated_at": "…"}
wave index refresh         # 强制重新下载（失败时非 0，旧快照保留）
wave index clear           # 删掉，下一条命令自己取新的
wave update                # 同上「重新下载」，但用包管理器的惯用词
                           # 只刷索引：不装、不升级任何包（wave upgrade），
                           # 也不动 wave 自身（wave selfupdate）
```
