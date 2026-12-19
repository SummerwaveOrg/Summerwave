# 数据层与镜像布局

这份文档描述 MacWave 4.0 的**存储层契约**：客户端从哪里取什么、每类数据的文件树
长什么样、发布时哪些事必须保持不变。任何产品要复用这套基础设施（例如 LinuxWave），
只需要照做第 6 节与第 7 节，不需要读客户端代码。

## 一、设计约束

四条硬约束决定了下面所有形状，改动任何一个之前先看这里。

| 约束 | 后果 |
| --- | --- |
| 镜像站必须能用 `rsync` + `nginx` **原样提供** | 地址一律是「域名 + 纯文件路径」，不使用任何需要服务端理解的协议（不用 OCI registry） |
| git 单文件硬限 100 MiB | 二进制不走仓库 blob，走 Releases 或独立存储 |
| 国内直连 `github.com` 经常 20 秒内建不起 TCP | 每个地址都必须能被环境变量整体换掉 |
| 校验值要与上游一致 | 字节**原样搬运，不重打包**，所以能直接用官方 SHA256 |

## 二、六个地址

所有对外地址只有一个来源：[`config/envvar.py`](../config/envvar.py) 的 `DOMAINS`（校验与拼 URL 在 `net/domains.py`）。
shell 侧（`install.sh`、`selfupdate.sh`）有一份逐字对应的副本，因为安装器是
`curl | bash` 直接执行的，没有本地文件可以 `source`。

| 环境变量 | 内容 | 默认值 |
| --- | --- | --- |
| `SUMMERWAVE_API_DOMAIN` | 索引与「列出版本」的清单 | `raw.githubusercontent.com/SummerwaveOrg/SeaLane/HEAD` |
| `SUMMERWAVE_BOTTLE_DOMAIN` | 预编译二进制包 | `github.com/MacWaveOrg/Bottle/releases/download` |
| `SUMMERWAVE_DEPS_DOMAIN` | 依赖二进制 | `github.com/MacWaveOrg/Deps/releases/download` |
| `SUMMERWAVE_CORE_DOMAIN` | MacWave 自身代码（按分支） | `raw.githubusercontent.com/SummerwaveOrg/Summerwave` |
| `SUMMERWAVE_PYTHON_DOMAIN` | 自带 CPython | `raw.githubusercontent.com/MacWaveOrg/Python/HEAD` |
| `SUMMERWAVE_RUNTIME_DOMAIN` | 内置运行时（自带 curl） | `github.com/SummerwaveOrg/Runtime/releases/download` |
| `SUMMERWAVE_SELFUPDATE_DOMAIN` | 自更新数据 | `raw.githubusercontent.com/MacWaveOrg/Selfupdate/HEAD` |

另有 `MACWAVE_PIP_INDEX`，不属于这些数据源：它覆盖 `pip` 安装
`requests` / `packaging` / `rich` 时使用的索引，默认 `https://pypi.org/simple`。
国内直连 pypi.org 常超时，换成本地镜像即可；它只影响那一次 `pip install`，不参与
「MacWave 从哪取文件」的判断。

校验规则（`domains._validate`）：

- 只要 `https://` 与 `file://`；
- `http://` 仅在回环地址（`127.0.0.1` / `localhost` / `::1`）上接受，供本地测试；
- 末尾斜杠循环去掉，所以设置值带不带 `/` 都可以；
- 空值表示「没有配置」，`require_domain()` 会报错并指名该设哪个变量。

**七个别名全部可单独覆盖**。只换镜像而保留其余默认值也是合法用法。

## 三、五类数据的文件树

### 3.1 二进制包（Bottle / Deps）

```
<SUMMERWAVE_BOTTLE_DOMAIN>/            ← GitHub Releases 时这里是 .../releases/download
    <包名>/
        <包名>@<版本>.<架构><扩展名>
```

实例：

```
默认  https://github.com/MacWaveOrg/Bottle/releases/download/jq/jq%401.7.1.arm64.tar.gz
镜像  https://mirror.example.cn/MacWave/bottle/jq/jq%401.7.1.arm64.tar.gz
                                                  ↑ 域名之后完全相同
```

规则：

- **架构必须写进文件名**。arm64 与 amd64 是同名同版本的两条索引记录，去掉架构就撞名。
- **扩展名取自上游文件名**。字节不重打包，压缩格式因此不统一（`.tar.gz` / `.zip` /
  `.tar.xz` / 裸可执行文件…），而客户端靠扩展名选解压器。所以索引里必须有 `file` 字段
  记上游文件名，见 3.2。
- 文件名里的 `@` 与 `+` 按 URL 规范编码成 `%40` / `%2B`。nginx 会自动解码回原字符去
  找文件，镜像站无需任何特殊处理。
- 生成规则在 `domains.payload_filename()`，地址在 `domains.payload_url()`。两处都只有
  一份实现，包与依赖共用。

### 3.2 索引（infosource）

```
<SUMMERWAVE_API_DOMAIN>/           默认 https://raw.githubusercontent.com/SummerwaveOrg/SeaLane/HEAD
    pkg/                        注意：ref 段（HEAD）在域名里，不在这里
        pkginfo/<包名>/_<包名>@<版本>.<os>-<arch>   一条记录一个文件
        pkginfo/versions                           一行一个包名（镜像生成）
        pkginfo/<包名>/versions                     一行一条 jq@1.8.2.macos-arm64
                                                   （记录名去掉前导下划线，镜像生成）
```

记录是 `field: "value"` 的平铺文本。MacWave 4.0 起新增 `file` 字段（上游那份文件的名字）：

```
package: "jq"
version: "1.7.1"
url: "https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-macos-arm64"
file: "jq-macos-arm64"
sha256: "..."
```

- `file` 决定落盘名里的扩展名，**必填**（`resolve_payload()` 缺它会报数据缺陷）。
- `url` **不读**。它只是给人和审计看的上游线索。MacWave 3.x 的 `--install-from-source`
  （读 `url` 直接回上游装）自 MacWave 4.4 起从 CLI 下线，0.1.0 把下层的 `from_source` 分支
  也删了 —— 一条绕开自有存储的路只要还在代码里，早晚会被重新接上。
- MacWave 3.x 不认 `file`，会忽略，所以这次改动对 MacWave 3.x 是安全的。

MacWave 4.2 起多了一个**可选**字段 `min_os`（实验性，MacWave 4.3 转正）：

```
min_os: "12.1"
```

| 项 | 说明 |
| --- | --- |
| 语义 | 这个包要求的 macOS 下限 |
| 来源 | 产物里所有 Mach-O 的**最大值**，两种 LC 命令都认：`LC_BUILD_VERSION` 的 `minos` 与老工具链的 `LC_VERSION_MIN_MACOSX` 的 `version`（`tmux@3.6` 本体 12.0，带的 `libevent` dylib 是 12.1，所以整包是 12.1） |
| 覆盖 | 全库真实软件包 100%：arm64 96/112、amd64 89/106。缺的只有 `test_*`（负向与格式样本，Bottle 无真实产物）与 `fileicon`（bash 脚本，不是 Mach-O） |
| 必填？ | **否**。缺失时客户端静默放行 —— 字段还没普及，误报的代价比漏报大 |
| 位置 | 只在版本记录里，不在 `@common`：同一包的不同版本可以要求不同系统版本 |
| 用途 | 警告 + 询问，**不是硬拦截**。它是构建时的声明，不等于真实 API 需求（`jq@1.8.2` 声明 14.0 却在 12.7.6 上实测能跑）；`-F` 可强制安装 |
| 回填 | `backfill_min_os.py`（本机安装树）与 `backfill_min_os_from_bottle.py`（下载全部产物），都幂等、都支持 `--dry-run` |

行为矩阵与转正清单见 [`AGENTS.md`](../AGENTS.md) 的「包级元数据」与
[`RELEASE-CHECKLIST.md`](./RELEASE-CHECKLIST.md) 第 1 步。

MacWave 0.3 起 `@common` 可以有**可选**字段 `aliases`。它是别名（输入解析用），
不是第二个包名：

```
aliases: "openjdk"
```

- 与 `deps` 同形：第一项跟在 `aliases:` 后面，多个时每行一条引号串。
- **只影响用户输入**：`wave install openjdk` 先解析成规范包名 `java`，再按规范名取
  版本记录、下载产物；安装目录仍是 `Shore/java/<版本>/`，链接仍是 `bin/java`。
  别名**不会**生成 `bin/openjdk`，`wave list` 显示
  `java@21.0.13.1 (alias: openjdk)`，不是把安装名改成别名。
- 解析顺序：精确包名 → 忽略大小写的包名 → 精确别名 → 忽略大小写的别名。真实包名永远
  优先于别名，别名不能覆盖包名。
- 客户端从两处读到别名，按顺序降级：`catalog.json` 的 `meta.aliases`（离线、快）→
  索引根的 `ALIASES.toml`（全大写；`[aliases]` 表里 `别名 = "包名"`）。后者由
  `build_versions_index.py` 从所有 `@common` 生成，缺失时等同于「没有别名」。
  取到后缓存到 `<安装根>/var/cache/index/aliases`，所以之后离线运行 `wave list` /
  `wave uninstall <别名>` 也能识别。
- 使用别名的命令：`install` / `upgrade` / `reinstall` / `uninstall` / `info` /
  `latest` / `search` / `link` / `unlink` / `linkquery`。其中 `uninstall` /
  `reinstall` / `link*` 只读本地 `catalog.json` 快照（不联网）；其余命令在没有快照时
  会取一次 `ALIASES.toml` 文件。

「列出版本 / 列出软件包」目前走 GitHub contents API，它属于 `api.github.com`，与索引不是
一台机器，镜像站无法等价提供。因此设置了 `SUMMERWAVE_API_DOMAIN` 时要求镜像自己提供清单：

```
<SUMMERWAVE_API_DOMAIN>/pkg/pkginfo/versions             一行一个包名
<SUMMERWAVE_API_DOMAIN>/pkg/pkginfo/<包名>/versions       一行一条记录名
```

#### 本地索引：`catalog.json`（1.0 起）

上面那两个清单只给名字；`wave info` 回答一个包要取三份文件（`versions`、版本记录、
`@common`），图形界面的浏览页铺开就是几百次请求。所以索引另外投影成**一个**文件：

```
<SUMMERWAVE_API_DOMAIN>/catalog.json        整棵索引的投影（183 个包约 400 KB）
<SUMMERWAVE_API_DOMAIN>/catalog.sha256      `<64 位十六进制>  catalog.json`
```

```json
{"schema":1,"generated_at":"2026-12-03T00:00:00Z","index_commit":"…",
 "packages":{"jq":{"meta":{"des":"…","hom":"…","lic":"…","aut":"…","bin_name":"jq","kind":"pkg","aliases":["json"]},
   "versions":{"1.8.2.macos-arm64":{"kind":"pkg","sha256":"…","file":"…","url":"…","min_os":"11.0"},
               "1.8.2.macos-amd64":{…}},
   "latest":"1.8.2"}}}
```

| 项 | 说明 |
| --- | --- |
| 生成 | `scripts/build_catalog.py`，镜像同步的第 6 步自动生成（见 `scripts/mirror-sync/mirror-sync.sh`） |
| 收哪些版本 | 只收**镜像里真的有产物**的版本（`--mirror`），列了却下不到等于把 404 推迟到下载那一步 |
| 可复现 | 键排序 + 紧凑分隔，同一份索引两次生成逐字节相同 —— 否则 ETag 失效、客户端每次都要重下。`--check` 在 CI 里盯漂移 |
| 客户端位置 | `<安装根>/var/cache/index/catalog.json`（`config/indexcache.py`） |
| 新鲜度 | 六小时。过期后一次条件请求：`304` 只更新 mtime，`200` 校验 sha256 后**原子替换** |
| 失败时 | 有旧快照就用旧的（`wave catalog` 会说明「这是缓存」），彻底没有就退回逐文件取件 —— 快照是加速手段，不是功能前提 |
| 校验和 | 只防传输损坏（半个文件、代理插了错误页），不做信任判断；对不上就拒绝替换，旧快照留着 |
| 不认得 | `schema` 比客户端认得的更新时当「没有快照」处理：用旧代码解释新字段比没有快照更危险 |
| 消费方 | `wave catalog`（浏览）、`wave info`、`wave search`、`wave latest` / `outdated`、`wave install` 的版本解析 |

`catalog.json` 是**派生文件**，不进 `SeaLane` 的 git：它由索引树 + 镜像现算，谁需要谁生成。

### 3.3 自更新数据（Selfupdate）

```
<SUMMERWAVE_SELFUPDATE_DOMAIN>/
    macwavedata/
        latest.toml                 哪个版本是最新的（唯一入口）
        <版本>/
            update_commands.sh      那个版本具体怎么装，随版本冻结
```

`latest.toml` 是平铺 TOML：

```toml
version = "2026.11.26-15:52:43"
release_date = "2026-11-26"
branch = "1.0"
```

0.1.0 起**版本号就是发布时刻**（`YYYY.MM.DD-HH:MM:SS`），只需要比大小，不再有人工
递增的语义版本；滚动更新因此不需要「够不够用」的讨论，`build_number` 也随之取消。
比较规则与 `selfupdate = "blocked"` 见 [`VERSIONING.md`](./VERSIONING.md)。
两份探针（`macwavedata/` 与 `prerelease/`）必须写各自的同一个值。

为什么分两个文件：`latest.toml` 每次发版都变，`update_commands.sh` 按版本冻结。混在一起
就没法让装了旧版本的用户继续用他们那份说明——而旧版本仍在运行。

`update_commands.sh` 取代了 MacWave 3.x 的 `files_info`（缩进树清单）与 `updatedata/`（迁移开关），
同时承担两件事：**下载哪些文件**、**目录结构变更时怎么迁移**。它由
`scripts/build_update_commands.py` 生成，通过环境变量与客户端交互：

| 变量 | 含义 |
| --- | --- |
| `MACWAVE_INSTALL_DIR` | 安装根目录 |
| `MACWAVE_CHANNEL` | `stable` / `preview`，写进 `var/config.sh` 供下次自更新沿用 |
| `MACWAVE_CORE_URL` | 代码地址前缀（不含分支） |
| `MACWAVE_BRANCH` | 代码分支 |
| `MACWAVE_CURRENT_VERSION` | 已装版本；**为空表示首次安装**，走全量清单 |
| `MACWAVE_FILE_TIMEOUT` | 单文件超时秒数 |
| `MACWAVE_NEED_SUDO` | `1` 表示安装目录需要 sudo |
| `MACWAVE_SILENT` | `1` 表示少打印 |

`MACWAVE_CURRENT_VERSION` 是区分「首次安装」与「增量升级」的唯一开关，这就是为什么一个
脚本能同时服务 `install.sh` 与 `wave selfupdate`。

### 3.4 自带解释器（Python）

```
<SUMMERWAVE_PYTHON_DOMAIN>/
    pythondata/
        latest.toml                     现在用哪个版本（唯一入口）
        <版本>/
            python_url.toml             各架构的上游地址与校验值
            <上游同名文件>               我们自己托管的那份字节
```

```toml
# pythondata/3.14.9/python_url.toml
[arm64]
arm64_url = "https://github.com/astral-sh/python-build-standalone/releases/download/.../cpython-3.14.9+...-aarch64-apple-darwin-install_only.tar.gz"
arm64_sha256 = "226d..."

[amd64]
amd64_url = "https://.../cpython-3.14.9+...-x86_64-apple-darwin-install_only.tar.gz"
amd64_sha256 = "600c..."
```

两条下载路径共用一份 `sha256`，因为字节原样搬运、文件名取上游 URL 末段：

| 场景 | 取哪里 |
| --- | --- |
| 默认 | 本仓库 `pythondata/<版本>/<文件名>` |

客户端取值顺序：**先读 `latest.toml` → 本机已有该版本且能跑就直接用（不发网络请求）→
否则读 `python_url.toml` 下载校验。** 第一步必须先问：否则「本机已有 3.14.9」会让升级到
「要求 3.15」的版本时永远发现不了自己落后。

### 3.5 自身代码（core）

```
<SUMMERWAVE_CORE_DOMAIN>/<分支>/<仓库内路径>
```

MacWave 3.x 与 MacWave 4.0 相同的 22 个文件：`lib/` 7 个、`pkg/` 8 个、`surfboard/` 7 个。
`update_commands.sh` 里的 `want <路径> <是否 +x>` 逐条列出。

## 四、客户端取值顺序

1. 读 `macwavedata/latest.toml` 拿到目标版本与分支；
2. 取 `macwavedata/<版本>/update_commands.sh`（先 `bash -n` 校验，再执行）；
3. 脚本按 `MACWAVE_CURRENT_VERSION` 空 / 不空选全量或增量清单，从 `<core>/<分支>/…` 下载；
4. 每个文件先写 `<目标>.macwave-part` 再 `mv`，重试期间目标位置不会出现半个文件；
5. 全部就位后才写 `var/config.sh`。任一步失败即 `exit` 非零，客户端据此判定「什么都没更新」。

0.1.0 起，自带解释器**只有一条路**：从 `SummerwaveOrg/Python` 的 Release 取（见
`config/portable_python.toml`）。以前那个 `--install-python-from-source` 开关已经删掉
——它早已是空选项（解析了但没人读），留着只会让人以为可以绕开自有存储。（历史上它是**唯一**会绕开自有存储、直接回上游的路（只有
解释器这一件东西有这条口子）。软件包的 `--install-from-source` 已经彻底删除。

## 五、三条发布铁律

1. **只增不删**。历史版本必须一直可下载——装了旧版本的用户仍然在取。
2. **同名不覆盖**。同一个文件名代表同一份字节；要换内容就换名字（新版本号）。
3. **字节原样**。不解压、不重新压缩、不改权限位。这样校验值与上游一致，出事时能对账。

## 六、镜像站如何原样复制

镜像只需要一条 `rsync`，把「域名之后的路径」原样铺开。以 `/srv/mirror` 为站点根、
对外域名 `https://mirror.example.cn` 为例：

| 环境变量 | 站点内目录 | 上游来源 |
| --- | --- | --- |
| `SUMMERWAVE_BOTTLE_DOMAIN=https://mirror.example.cn/MacWave/bottle` | `MacWave/bottle/<包名>/<文件>` | `Bottle` 仓库的全部 Release 资产 |
| `SUMMERWAVE_DEPS_DOMAIN=https://mirror.example.cn/MacWave/deps` | `MacWave/deps/<包名>/<文件>` | `Deps` 仓库的全部 Release 资产 |
| `SUMMERWAVE_API_DOMAIN=https://mirror.example.cn/MacWave/infosource` | `MacWave/infosource/pkg/...` | `SeaLane` 仓库内容 |
| `SUMMERWAVE_SELFUPDATE_DOMAIN=https://mirror.example.cn/MacWave/selfupdate` | `MacWave/selfupdate/macwavedata/...` | `Selfupdate` 仓库内容 |
| `SUMMERWAVE_PYTHON_DOMAIN=https://mirror.example.cn/MacWave/python` | `MacWave/python/pythondata/...` | `Python` 仓库内容 |
| `SUMMERWAVE_RUNTIME_DOMAIN=https://mirror.example.cn/MacWave/runtime` | `MacWave/runtime/curl-<版本>/...` | `Runtime` 仓库的 Release 资产 |
| `SUMMERWAVE_CORE_DOMAIN=https://mirror.example.cn/MacWave/core` | `MacWave/core/<分支>/lib/...` | `MacWave` 仓库各分支 |

`MacWave/` 这一层是为了让同一个镜像域名能被多个产品共用（LinuxWave 将来用
`/LinuxWave`），所以它不是固定前缀，而是环境变量值的一部分。

搭建步骤（服务器、DNS、nginx 缓存头、SSL、验证命令）见 [MIRROR-SETUP.md](MIRROR-SETUP.md)。

## 七、复用这套基础设施（含 LinuxWave）

要接一个新语言包管理器，只需要做四件事，客户端代码一行都不用看：

1. **建三个数据仓库**，照抄 3.1 / 3.3 / 3.4 的形状，把 `MacWave` 换成自己的产品名：

   ```
   <Org>/Bottle      二进制，Release 资产命名 <包名>@<版本>.<架构><扩展名>
   <Org>/Selfupdate  <产品>data/latest.toml + <产品>data/<版本>/update_commands.sh
   <Org>/Python      解释器（若自身不自带运行时则不需要）
   ```

2. **定义自己的地址变量**。不要复用 `MACWAVE_*`，否则两个产品在同一台机器上会互相干扰。
   LinuxWave 用 `LINUXWAVE_*`。

3. **生成 `update_commands.sh` 而不是手写**。契约只有第 3.3 节那几个环境变量；脚本必须
   **幂等**，失败必须 `exit` 非零。

4. **在镜像上单独一层目录**（`/LinuxWave`），与 `/MacWave` 平级。

不能直接复用的部分：

| 项 | 原因 |
| --- | --- |
| 文件名规则里的「架构」取值 | macOS 是 `arm64` / `amd64`，Linux 还要区分 glibc / musl，需要自己的取值表 |
| 包格式解压器 | macOS 侧按扩展名分发（`pkg/unarchive.sh`），Linux 侧要按 `deb` / `rpm` / `AppImage` 另写 |
| `MACWAVE_*` 变量名 | 见上，必须换前缀 |
| `python_url.toml` 的具体字段 | 若不自带运行时就不需要这一块 |

## 八、镜像自检清单

复制完成后，把地址变量指向镜像，逐条验证：

```bash
# 1. 版本指针（应等于官方最新版本）
curl -fsSL "$SUMMERWAVE_SELFUPDATE_DOMAIN/macwavedata/latest.toml"

# 2. 该版本的更新脚本存在且是合法 shell
curl -fsSL "$SUMMERWAVE_SELFUPDATE_DOMAIN/macwavedata/<版本>/update_commands.sh" | /bin/bash -n

# 3. 索引里的 sha256 与实际文件逐字相同
curl -fsSL "$SUMMERWAVE_BOTTLE_DOMAIN/<包名>/<包名>%40<版本>.<架构><扩展名>" | shasum -a 256

# 4. 解释器指针
curl -fsSL "$SUMMERWAVE_PYTHON_DOMAIN/pythondata/latest.toml"

# 5. 本地索引快照与校验文件（新客户端靠它一次取全；两份都在才正常）
curl -fsSL "$SUMMERWAVE_API_DOMAIN/catalog.sha256"
curl -fsSL "$SUMMERWAVE_API_DOMAIN/catalog.json" | shasum -a 256   # 两个值必须相同

# 6. 首次安装（不碰现有安装）
SUMMERWAVE_BOTTLE_DOMAIN=... SUMMERWAVE_API_DOMAIN=... \
SUMMERWAVE_SELFUPDATE_DOMAIN=... SUMMERWAVE_PYTHON_DOMAIN=... \
SUMMERWAVE_RUNTIME_DOMAIN=... SUMMERWAVE_CORE_DOMAIN=... \
  /bin/bash lib/install.sh
```

第 3 条是唯一能证明「字节原样」的检查，务必做一次。

---

## 0.1.0：Bottle 与索引的平台标签（2026-11-26 定）

**一个远端，标签写在名字里** —— 不按平台/架构拆仓库。

```
Bottle/jq/jq@1.8.2.macos-arm64.tar.gz
Bottle/jq/jq@1.8.2.linux-amd64.tar.gz
infosource/versions                           ← 版本清单一份（只列软件包），不分平台
infosource/jq/versions                        ← 一行一条 jq@1.8.2.macos-arm64
infosource/jq/_jq@common                      ← 跨平台字段（kind、bin_name、简介、主页）
infosource/jq/_jq@1.8.2.macos-arm64           ← 该平台的那份 sha256 / file / 依赖 / install 形态
```

- **索引是单一扁平命名空间**：根下 `<名>/_<名>@common` 与 `<名>/_<名>@<版本>.<os>-<arch>`，
  没有 `pkg/pkginfo/` 与 `deps/depsinfo/` 两层目录。
- **类型看 `@common` 的 `kind` 字段**：`pkg`（软件包，必有 `bin_name`）或 `deps`
  （依赖，必有 `dep_name`）。目录名不带类型，镜像靠 `kind` 决定产物放进 `bottle/` 还是 `deps/`。

- **词表封闭**：os ∈ {`macos`, `linux`}，arch ∈ {`arm64`, `amd64`}（`x86_64` 在入口归一化成
  `amd64`）。与 `config/platforminfo.py` 的 `IS_MAC`/`IS_LINUX`、`get_arch()` 一一对应。
- **解析从右往左**：先扩展名，再按 `-` 剥 arch，再按 `.` 剥 os，剩下的整体按 `@` 切成名/版本。
  剥出来的必须落在词表里，否则当作「不是 bottle」并报错 —— 老的无 tag 产物
  （`jq@1.8.2.tar.gz`）不会被误读成 os=`1.8.2`。
- **逻辑身份不含 tag**：`wave install jq@1.8.2`、收据、`Shore/jq/1.8.2/` 全都只用 `<名>@<版本>`。
  tag 只出现在产物文件名与那条索引记录里。
- **取不到就是取不到**：按当前 `(os, arch)` 拼记录名，没有这条记录就明说
  「这个包没有你这个平台的产物」，不要拉回来再 `exec format error`。
- **不兼容旧的**：0.1.0 起只认新形状。老的 `pkginfo_<arch>/…` 路径与 `.<arch>.tar.gz`
  产物一律当作「没有这个平台的产物」——不会按「os 缺省 = macos」去猜。
  镜像重新生成一次索引即可（`scripts/build_versions_index.py`）。
- **产物里不许出现打包机的临时路径**（硬规则，见下）。

### 产物不得引用临时路径（硬规则）

打包时会把产物解到 `mktemp -d` 给的目录里再重打（`scripts/prepare_bottle.py`）。
**那个目录在打包结束就被删掉**，所以产物里一旦写进它，用户机上就是一条死路：

| 写进产物的东西 | 用户看到的症状 |
| --- | --- |
| Mach-O 引用 / `LC_RPATH` | `dyld: Library not loaded`，而且只在运行到那条命令时炸 |
| `#!/abs/path` 的 wrapper 脚本 | `bad interpreter: No such file or directory` |
| `.pc` / `.cmake` / `has_prefix` 里的前缀 | 编译期找不到库，报错指向一个从来不存在的目录 |

**闸门**：`prepare_bottle.py` 打完包会重读一遍归档，逐成员搜本轮 `work` / `stage`
的路径；命中就删掉产物并拒绝继续（`audit_archive()`）。所以这条规则不靠人记得。

**不算违规的**：只出现在 `info/` 里的上游构建机路径（`info/paths.json`、
`info/recipe/*`、`info/has_prefix` 的清单侧），以及静态库与调试信息里的
`-fdebug-prefix-map=<老路径>=<新名字>` —— 这两类**运行时不参与路径解析**。
判据是「运行时会去打开它吗」，不是「字节能不能动」：**重编本来就该改字节，
`sha256` 算出来回填即可，正确性优先于字节原样。**

同样地，`@loader_path/…` 里的相对路径是相对**运行时布局**算的，与 staging 目录无关
（staging 根 ≙ 安装根），所以它天然活得过打包。

### conda 的占位前缀：安装时替换，我们改成**构建时烘死**

conda 产物里的绝对路径不是「漏了」，而是故意留了一个 255 字节的占位前缀，等安装时替换。
清单就在 `info/has_prefix`：

```
<占位符> <text|binary|script> <相对路径>
```

以前由 conda 自己替换；我们不跑 conda，于是 `lib/pkgconfig/*.pc` 的 `prefix`、
`bin/icu-config` 里的 `default_prefix`、编译进二进制里的资源目录全都指向**上游构建机**
（`/Users/ktietz/Code/oss/ci_pkgs/…`）—— 用户机上一条都不存在，编译与运行都会挂。

0.1.0 的安装根写死，所以 `prepare_bottle.py` 直接把**最终路径**烘进去：

| 模式 | 做法 |
| --- | --- |
| `text` | 整文件替换占位符 |
| `script` | 同上（首行 shebang 与正文里的前缀是同一件事） |
| `binary` | 同长度替换：前缀 + `NUL` 补齐到 255 字节，C 字符串在 NUL 处结束 |

目标值是 `<安装根>/Shore/<名>/<版本>`，由 `install_prefix_for()` 算，可用
`MACWAVE_PREBUILT_PREFIX_ROOT` 覆盖。改完会复查：`has_prefix` 点过名的文件里若还留着
占位符，**拒绝出包**。

这也解释了为什么「安装根写死」不只是简化：它让「构建时就能知道最终绝对路径」成立，
`.pc` / wrapper / 编译期常量才有得救。

为什么不按平台拆仓库：`versions` 会变成两份、迟早漂；镜像方要按平台各配一套 URL；
平台判断会从 `config/platforminfo.py` 一处散进各个地址。代价只是仓库里两种平台的产物混放
（体积，不涉及正确性），以及「只镜像一个平台」要多做一步过滤。
