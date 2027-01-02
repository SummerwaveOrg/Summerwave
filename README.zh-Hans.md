<div align="center">
    <img src="images/Summerwave-icon-1024.png" alt="Logo" width="160" />
    <h1>Summerwave</h1>
</div>

## 🌊 Summerwave

面向 macOS 与 Linux 软件开发者的包管理器。

[English](./README.md) · **简体中文**

## 🌊 官方网站

[summerwave.org](https://summerwave.org)

## 🌊 支持的 macOS 版本

**Apple Silicon 要 macOS Sequoia 15，Intel 要 macOS Ventura 13。**

Intel 为什么是 13 而不是更低：索引里 348 条 amd64 记录中有 54 条声明
`min_os >= 13`，而它们几乎就是最常用的那批命令行工具（`fzf`、`gh`、`yq`、
`age`、`shfmt`、`vhs`、`kubecolor`、`kustomize` …）。地板定在 12 的话，机器能装
Summerwave，但最想装的那批包装不上——那种割裂比直接说「不支持」更难解释。
定在 13 之后 324/348 条可用。

自带 CPython 3.14.9 在 x86_64 上声明 `minos 10.15`、arm64 上是 `11.0`，在
macOS 12.7.6（Intel）上端到端实测通过——也就是说 12 技术上跑得动，只是索引里
可用的包太少。

单个软件包可能有自己的下限（比如 `jq@1.8.2` 声明 14.0），`wave info <包名>`
可以看到，安装时也会先问一句。

### 升级 macOS 不会弄坏你已经装好的东西

**实测，不是推测。** 2026-12-03 作者本人做了一次升级：macOS Sequoia 15.5
（24F74）→ macOS 27.2.1（26B131），完整安装器，**跨两个大版本**
（15 Sequoia → 26 Tahoe → 27 Golden Gate），期间**没有重装任何软件包**。升级前后各记了一次 `/opt/macwave/bin` 里 **105 条**不带版本号的命令：

| 检查项 | 结果 |
| --- | --- |
| 解析后的真实文件的 SHA-256 | **105 / 105 完全一致**，一个字节都没变 |
| 同一批 105 个的 `codesign --verify` | **状态不变**，每个签名仍然通过 |
| `python3`、`pip3`、`git`、`compression.zstd` | 全部能跑，`zstd` 解析到树里那份 |

原因是两个设计上的选择：每个依赖都在软件包自己的树里（用 `@loader_path` 链接，
不碰 Homebrew 前缀），并且二进制在构建时签名、之后再也不改写。完整方法、
**仍然可能坏的两种情况**、以及可以在你自己机器上跑的复现脚本：
**[docs/UPGRADING-MACOS.md](docs/UPGRADING-MACOS.md)**。

## 🌊 最新版本

0.4.3，发布于 2026-12-26

## 🌊 关于Summerwave

Summerwave 是一个**面向 macOS 的包管理器**，用于分发 macOS 软件开发者日常依赖的命令行工具。

## 🌊 为什么选择 Summerwave

1. **占用小。** 安装器按文件拉取，而不是 clone 整个仓库；也不保留需要同步的软件包缓存。
2. **一条命令装一个软件包。** 常用工具按名字安装，不必再逐个寻找发布页。
3. **版本化存储。** 每个二进制文件都存放在 `package@version` 之下，多个版本可以共存，且都不会遮蔽系统工具。
4. **可选的免版本号链接。** `wave link <软件包>` 会创建一个不带版本号的 `软件包` 快捷方式，指向已安装的最高版本；安装或卸载版本时，它会自动改指。
5. **天然隔离。** Summerwave 安装的一切都留在自己的目录中，绝不覆盖或链接 macOS 系统库，因此即使跨越大版本升级 macOS，环境依然完整可用。
6. **元数据不会过期。** 软件包数据在请求时从 `SummerwaveOrg/SeaLane` 仓库读取。
7. **十种归档格式，均由 CI 覆盖。** 无扩展名二进制文件、`.zip`、`.tar.gz`、`.tar.bz2`、`.tar.xz`、`.tar`、`.gz`、`.xz`、`.bz2` 与 `.conda`。
8. **先校验，后解压。** 缺少 SHA256 或校验不符的软件包会被拒绝，绝不「给出警告后照常安装」。
9. **支持断点续传。** 传输中断后可用 `-C` 继续。
10. **实现透明。** 只用 Python 与 Shell，并自带解释器 —— 无需另装运行时，行为也没有藏在运行时里。
11. **依赖自动处理。** 需要库的软件包会在记录中声明；Summerwave 按引用计数安装、追踪并移除这些库。

## 🌊 安装 Summerwave

在终端中运行：

```bash
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh -o install.sh && /bin/bash install.sh
```

安装选项直接跟在脚本后面（不再需要 `--` 分隔符）：

```bash
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh -o install.sh && /bin/bash install.sh --zh
```

> **为什么先下载再执行，而不是 `bash -c "$(curl …)"`：** 后者把整份脚本当成**一个
> 命令行参数**传进去，而 Linux 对单个参数有 128 KiB 上限（`MAX_ARG_STRLEN`，
> 实测 131071 字节封顶）。安装器已经接近这个量级，再长一点就会以
> `Argument list too long` 失败 —— 而且**只在 Linux 上失败**，macOS 不受影响。
> 先下载还有个好处：`curl` 失败时 `&&` 会立刻停住，不会执行半份脚本。

安装位置按平台写死 —— macOS 是 `/opt/macwave`，Linux 是 `/home/linuxwave/.linuxwave` —— 没有别的选项。它会先告诉你、只问一次 —— 答 `n` 就干净退出，磁盘上什么都没改。

`--zh` 与 `--en` 强制指定输出语言；不给的话安装器按 `LC_ALL` / `LANG` 与 macOS 的系统首选语言自己判断，中文机器上默认就是中文。`--ci` 什么都不问，装的位置与平时一样（因此需要免密 sudo 或以 root 运行）。
`--dry-run` 完整走一遍安装流程、打印每一步会做什么，但不下载、不索取密码、
不写入任何内容。
其余选项见 `install.sh --help`。

**想先验再装？** 安装器带分离签名。先把公钥存成 `pub.pem` —— **直接复制下面这段**，
不要从网上下载公钥：能换掉脚本的人同样能换掉公钥，那等于自证。

```bash
cat > pub.pem <<'EOF'
-----BEGIN PUBLIC KEY-----
MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAjU1mGJPPTAhFrjXYtE65
xfDZtAaK8OM+uWJSTnXkLJuFWXMZsFtqVU78Hab/qYWGFbb4csY/9nDe3gChVWNe
z6gz+pevUmMBI53IaUlj/ifqHbMzINyTcVrass2D60+dzyFxwd0n58IFWsKEBq2m
tTO9o2aQWmJPHjK4mOmItXDpbjM8qcDnf6tOHBoPBJni07zE/v1b3eRuJt3m++J0
F1zKJN4PWdgyuwSQWxXHP3/zeT0oTFC25zR/4jdCI10MY9fYZk7R1u6bf65nW0dd
W/Bixk2Gn5rI1ddGn+FpLgilggVPRyF+PoLtsEDqGT2pWieEU+TrpHNWzPbYNTfj
CThk8UNi6xGfnYsok3MkS1QRG4F1JZ0hkoI2ChgefKam9xYIRcdnJ3i65/2ZUpAx
nIybx6s0ysMUITaqQOUCNBo009W9ivRuwD8Iae9t0Hwpv7Ou87fkBWvysYYRwF9l
yrQUrEHrNKHvFDhzyAHAFrSBjLATEQrNLZhwnkSjV447AgMBAAE=
-----END PUBLIC KEY-----
EOF
```

公钥指纹（SHA-256）：`8a32ff7475a1908365b8da7d50b5290a462fa639037850020e08a6fb576ebfc0`

然后一条命令走完「下载 → 验签 → 执行」：

```bash
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh -o install.sh \
  && curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh.sig -o install.sh.sig \
  && openssl dgst -sha256 -verify pub.pem -signature install.sh.sig install.sh \
  && /bin/bash install.sh
```

> **验签挡住的是什么。** 它防的是「install.sh 本身被换掉」——镜像站被入侵、
> Release 资产被替换。至于它会下载的每个组件（本体文件、依赖、自带解释器），
> `install.sh` 里都内嵌了 sha256 清单，逐条核对通过才写入 —— 所以只换产物、
> 不换 `install.sh` 的攻击根本装不进去。
>
> 换句话说：**不验签时，你的信任边界是「HTTPS + GitHub 域名」**；验签把它收紧成
> 「这把密钥」。第一次安装是唯一需要手动做这件事的时刻 —— 装完之后，
> `wave selfupdate` 每次都会自动验签，不需要你再管。

安装器结束时会打印一行命令（`wave shellenv`）—— 执行它，或者新开一个终端，`wave` 就能用了。
无论你用哪种 shell，那行命令都会按你的 shell 给出对应写法。

**安装后建议阅读手册。点击阅读（这个词以后做成链接）**。

**环境要求：Apple Silicon 要 macOS 15、Intel 要 macOS 13，以及 Xcode Command Line Tools。**

**你不需要自己安装 Python。** Summerwave 自带一份 CPython，放在
`<安装目录>/python/` 下，并在旁边建私有运行环境；因此 PATH 上的 `python3`
（Homebrew、pyenv、系统自带的）都不会影响它。
若自带的那份下载失败，安装器会回退到系统的 `python3` 并明确提示。

> **本仓库存放的是源码，不是安装结果。** 在 clone 里运行 `wave`、或把 clone 中的目录
> 加入 `PATH`，都会按设计失败 —— 见[不要从仓库里直接运行](#不要从仓库里直接运行)。

### 无人值守安装

面向脚本与批量场景，安装器提供若干参数，全程不会停下来等待输入。
参数直接跟在脚本路径后面：

```bash
# 脚本已在本地
/bin/bash install.sh --ci

# 先下载再执行（推荐；直接 curl | bash 会让交互提问读不到终端）
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh -o install.sh
/bin/bash install.sh --ci
```

`--ci`（也可写 `--CI`）不确认也不提问，直接装到平台固定位置，所以需要免密 sudo
或以 root 运行。完整参数列表可运行 `install.sh --help` 查看。

> **注意参数的写法。** `bash -c "$(curl …)"` 那种形式里，`-c` 之后的第一个参数会变成
> 脚本名（`$0`），所以参数必须写在 `--` 之后（`-- --ci`）。先下载再执行就没有这个坑：
> 参数跟着脚本名走，`--ci` 就是 `$1`。

`uninstall.sh` 同样支持脚本化调用：`--force` 跳过确认，而确认本身需要一个终端
（因此在 CI 里请使用 `--force`）：

```bash
/bin/bash -c "$(curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/uninstall.sh)" -- --force
```

## 🌊 安装目录
每个平台只有一处，且都不可更改：

```
macOS: /opt/macwave
Linux: /home/linuxwave/.linuxwave
```

装在哪里是产品决定，不是偏好；每个平台只有一个位置，正是日志、报错与文档里的
路径不会互相矛盾的原因。

安装树对自己知道的一切都在树里（下面的路径以 macOS 为例；Linux 上根目录是
`/home/linuxwave/.linuxwave`）：
```bash
/opt/macwave/var/config.sh              已安装的版本与渠道（唯一的状态）
/opt/macwave/Shore/<名>/<版本>/          解开的本体，外加一份 Note 收据
/opt/macwave/bin/                       只放软链接：<名>@<版本> 与不带版本号的那条
```
软件包与依赖是同一种形状，所以 `Shore/` 是一致的：里面没有第二份副本，`bin/` 里
没有一个真实文件 —— 这也是为什么删掉 `bin/` 里的某一条永远不会弄坏已装的包。
## 🌊 使用镜像站
Summerwave 用到的每个地址都能替换，所以换镜像是一组环境变量而不是命令。要查当前生效的是哪个地址，用 `wave mirror` —— 它会列出每一项的来源（环境变量还是内置默认值）与地址，密码默认脱敏。

**这件事对国内用户最要紧**：`github.com` 常常不是慢，而是连不上。从一条国内线路实测：三次里两次在 20 秒内连 TCP 都没建立，而同一时刻国内镜像站 37~78 毫秒就返回了。

### 换成镜像站
```bash
export SUMMERWAVE_BOTTLE_DOMAIN=https://mirror.example.cn/Summerwave/bottle
export SUMMERWAVE_DEPS_DOMAIN=https://mirror.example.cn/Summerwave/deps
```
其余地址继续用官方源，所以镜像站只需要镜像它承载的那部分内容。

地址也可以存在你自己的设置文件里，命令行每条命令都会读它：

```bash
wave mirror set api https://mirror.example.cn/Summerwave/sealane/HEAD
wave mirror set bottle https://mirror.example.cn/Summerwave/bottle
wave mirror                          # 来源一栏会写 file
```

文件在 `~/Library/Application Support/Summerwave/env.sh`（macOS）或
`~/.config/summerwave/env.sh`（Linux），权限 0600（里面可能有凭据）。**从 Finder 双击
启动的图形界面读不到 shell 环境变量**，这正是这份文件存在的理由。真正的环境变量仍然
优先——`SUMMERWAVE_API_DOMAIN=… wave install jq` 那一行照旧按它自己的值走。

路径里的 `Summerwave/` 是为了让一个镜像域名能共用：同一台机器可以给多个产品的镜像各留一个顶级目录，谁都不独占域名根。

### 全量镜像

上面两行只覆盖大文件的下载。当 `github.com` 与 `raw.githubusercontent.com` 是**连不上**而不是慢的时候，让 Summerwave 能跑起来的那几个文件仍然在 GitHub 上：软件包索引、自更新数据、自带解释器、Summerwave 自身代码。把它们全部指向镜像：

```bash
export SUMMERWAVE_BOTTLE_DOMAIN=https://mirror.example.cn/Summerwave/bottle
export SUMMERWAVE_DEPS_DOMAIN=https://mirror.example.cn/Summerwave/deps
export SUMMERWAVE_API_DOMAIN=https://mirror.example.cn/Summerwave/sealane/HEAD
export SUMMERWAVE_PYTHON_DOMAIN=https://mirror.example.cn/Summerwave/python
export SUMMERWAVE_RUNTIME_DOMAIN=https://mirror.example.cn/Summerwave/runtime
export SUMMERWAVE_CORE_DOMAIN=https://mirror.example.cn/Summerwave/core
export MACWAVE_PIP_INDEX=https://pypi.tuna.tsinghua.edu.cn/simple
```

`MACWAVE_PIP_INDEX` 是唯一不一样的那个：它只影响 `pip` 安装的三个 Python 依赖（`requests`、`toml`、`colorama`），所以可以指向任意 PyPI 镜像。其余六个都是同一个镜像域名下的路径，因此一个账号就能覆盖全部。
**`SUMMERWAVE_API_DOMAIN` 末尾的 `/HEAD` 不能省。** 镜像按 `<组织>/<仓库>/<ref>/…`
布局，`SeaLane` 是一个 git 仓库，所以 ref 那一段必须真实存在一层目录：

```
…/Summerwave/sealane/HEAD/versions       ← 正确
…/Summerwave/sealane/versions            ← 错误，404
```

少了它的症状是**所有**软件包都装不上（`wave install` 停在「读不到版本清单」，
`wave search`、`wave latest` 也一样），而不是某一个包出问题。其余几类
（`bottle`、`deps`）不是仓库，没有 ref 段。


### 一次写入，长期生效

`export` 只在当前终端有效，关掉就没了。把这个块追加进你的 shell 启动文件，此后每个终端自动继承
（下面是 zsh；bash 用 `~/.bashrc`，fish 用 `~/.config/fish/config.fish` 的 `set -gx` 写法）：

```bash
cat >> ~/.zshrc <<'MWMIRROR'

# Summerwave mirror — 删掉这一块就恢复官方地址
export SUMMERWAVE_BOTTLE_DOMAIN=https://mirror.example.cn/Summerwave/bottle
export SUMMERWAVE_DEPS_DOMAIN=https://mirror.example.cn/Summerwave/deps
export SUMMERWAVE_API_DOMAIN=https://mirror.example.cn/Summerwave/sealane/HEAD
export SUMMERWAVE_PYTHON_DOMAIN=https://mirror.example.cn/Summerwave/python
export SUMMERWAVE_RUNTIME_DOMAIN=https://mirror.example.cn/Summerwave/runtime
export SUMMERWAVE_CORE_DOMAIN=https://mirror.example.cn/Summerwave/core
export MACWAVE_PIP_INDEX=https://pypi.tuna.tsinghua.edu.cn/simple
MWMIRROR
source ~/.zshrc
```

跑一次就够。新开的终端自己会读到，末尾那句 `source` 只是让**当前**这个终端立刻生效。用不上的行可以删掉 —— 少写几行也能用，没设的变量会回落到官方地址。

四点需要注意：

- **口令要做百分号编码。** 密码里直接写 `@`、`:`、`/`、`"`、`$` 会破坏 URL 或 shell。改成 `%40`、`%24` 这类写法 —— `curl` 与 `requests` 都会在发出 Basic Auth 之前先解码。项目镜像页给出的就是编码后的形式。
- **`<<'MWMIRROR'` 的引号不能省。** 省了的话 shell 会在写入时就展开 `$`，哪怕密码里没有 `%` 也会被悄悄写坏。加上引号，文件里保留的就是你打的原样 —— 但 `.zshrc` 被读取时 `$` 仍会展开，所以还是要做百分号编码。
- **跑两次会追加两份。** 两份都会被求值、以最后一个为准，所以不至于出错，但正确做法是改已有的那一块，而不是再加一份。
- **这个文件是明文。** 用项目镜像时密码就明文躺在 `~/.zshrc` 里；如果这台机器还有别的账号，记得 `chmod 600 ~/.zshrc`。

无论最后写成什么样，`wave mirror` 都会列出每一项实际生效的地址，并标明它来自环境变量还是内置默认值。

### 受信任用户专用镜像

除了自己搭，还有一个**由项目维护的国内镜像**，地址列在 [summerwave.org](https://summerwave.org) 的「镜像站」一栏。账号只发给受信任的用户。
需要的话写信给 [hi@macwave.org](mailto:hi@macwave.org?subject=申请%20Summerwave%20镜像账号) 索取账号和密码。

账号是一组用户名 + 密码，直接写进 URL：

```bash
export SUMMERWAVE_BOTTLE_DOMAIN="https://<用户名>:<密码>@<镜像地址>/Summerwave/bottle"
export SUMMERWAVE_DEPS_DOMAIN="https://<用户名>:<密码>@<镜像地址>/Summerwave/deps"
```

要全量的话，同一组凭据分别写进六个路径即可 —— 镜像站六个都提供。

- `curl` 与 `requests` 都支持 URL 里带凭据，所以客户端不需要额外配置。
- 这两行会写进 `~/.zshrc`，**那是明文文件**：别把它提交进任何仓库，也别忘了密码对人可见。
- 报错时 Summerwave 会把地址里的口令换成 `***` 再打印，所以贴日志求助不会顺便泄露密码。
- 镜像承载全部七个路径，所以把账号写进上面的全量配置后，「`github.com` 整体连不上」也能解决，不只是「大文件下不动」。

### 全部变量
| 变量 | 取什么 | 默认 |
| --- | --- | --- |
| `SUMMERWAVE_BOTTLE_DOMAIN` | 预编译软件包 | GitHub Releases |
| `SUMMERWAVE_DEPS_DOMAIN` | 依赖库 | GitHub Releases |
| `SUMMERWAVE_API_DOMAIN` | 软件包索引（**末尾要带 ref 段**，如 `/HEAD`） | raw.githubusercontent 上的 `SeaLane` |
| `SUMMERWAVE_PYTHON_DOMAIN` | 自带解释器 | raw.githubusercontent 上的 `Python` |
| `SUMMERWAVE_RUNTIME_DOMAIN` | 内置运行时（自带 curl） | GitHub Releases 上的 `Runtime` |
| `SUMMERWAVE_CORE_DOMAIN` | Summerwave 自身文件 | raw.githubusercontent 上的 `Summerwave` |
| `MACWAVE_PIP_INDEX` | `pip` 的索引（只影响三个 Python 依赖） | `https://pypi.org/simple` |

变量的值是**包名之前那一段**：客户端会往 bottle / deps 的地址后接 `/<包名>/<包名>@<版本>.<架构><扩展名>`，往其他地址后接 `/pkg/…`、`/macwavedata/…`、`/pythondata/…`。末尾斜杠会被自动去掉，写不写都行。

每类数据的确切文件树与命名规则见 [docs/DATA-LAYER.md](docs/DATA-LAYER.md)。

### 先验证再用
```bash
curl -o /dev/null -w '%{speed_download} B/s\n' \
  "$SUMMERWAVE_BOTTLE_DOMAIN/jq/jq%401.8.2.arm64"
```
能快速下载、并且 `wave install jq` 成功，说明镜像可用。每个产物都会用索引里记录的 SHA-256 校验，所以镜像即使下发了被篡改的字节也会明确失败，而不是悄悄装进系统。

### 公司内网
这和「镜像慢」是两个问题：内网是**连不上**，不是距离远。加 `--proxy`，它会作用于这条命令的**所有**请求，而不只是下载包体那一步：
```bash
wave install jq --proxy http://proxy.corp:3128
```
在环境里设 `HTTPS_PROXY` 效果相同，而且能覆盖你忘记加旗标的命令。

### 自己架镜像站
镜像站就是一棵静态文件树，`nginx`、对象存储或任何文件服务器都行 —— 不需要特殊软件，也不需要数据库。搭建步骤（含建议加的两行 `Cache-Control`）见 [docs/MIRROR-SETUP.md](docs/MIRROR-SETUP.md)。

## 🌊 卸载 Summerwave

要从系统中彻底移除 Summerwave，请在终端中运行以下命令：

```bash
/bin/bash -c "$(curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/uninstall.sh)"
```

## 🌊 运行软件包
要运行某个软件包，请使用带版本号的名称：
```
{package_name}@{version}
```
或者先用 `wave link {package_name}` 创建一次免版本号的快捷方式，之后直接运行：
```
{package_name}
```
不含版本号的链接始终指向已安装的最高版本，并在你安装或卸载版本时自动改指。

## 🌊 软链接管理

建立不含版本号的软链接后，Summerwave 会自动维护它指向的版本：

1. 最高版本被卸载后，不含版本号的软链接会改指向剩余版本中的最高版本，被卸载版本自己的软链接一并撤销。
2. 安装会把不含版本号的软链接指向本次安装的版本；本次安装加上 `--no-link` 可跳过这一步。
3. 某软件包不再有任何版本时，不含版本号的软链接会被撤销。
4. 无论何种情况，含版本号的名称始终可以调用，即使存在不含版本号的软链接。

手动 `wave unlink {package_name}` 过的软件包会被记住，之后的卸载不会重新为它建立链接。

已有安装树可以用 `wave relink --all` 补齐缺失的链接（包括本版补上的 `{命令}@{版本}` 带版本号链接）。

## 🌊 命令参考

```
Usage:
  wave <command> [package] [flags]

Commands:
  install     Install one or more packages (Latest Version)
  upgrade     Install a package at the latest version
  reinstall   Reinstall the version(s) already installed
  uninstall   Uninstall a package
  list        List installed packages (two columns; --raw for scripts)
  status      Detail everything installed, local only (--json for GUIs)
  search      Search for a package in the index
  info        Display detailed information about a package
  selfupdate  Update Summerwave itself
  changelog   显示某个 Summerwave 版本的发布说明
  link        Link installed packages without a version number
  unlink      Remove those unversioned links
  which       Show which version an unversioned link points to
  relink      Link commands that appeared inside an installed tree (e.g. after pip install)
  mirror      Show which address each kind of data is fetched from
  catalog     List every package in the index (one cached snapshot)
  index       Inspect or refresh that cached snapshot
  update      Refresh the cached snapshot (nothing is installed; see selfupdate)
  latest      Show which packages have a newer version available
  outdated    List installed packages that have a newer version (JSON for GUIs)
  prefix     Print Summerwave's install root (fixed at /opt/macwave)
  doctor      Check the install tree for problems (read-only)
  shellenv    Print the shell code that puts Summerwave on your PATH
  manual      Show the full manual (same text as man and info)
  help        显示短帮助（等同 `wave -h`）

Flags:
  -h, --help              Show help for any command
      --help-all          显示完整帮助，含高级网络旗标
  -V, --version           打印版本信息
                          （`--json` 另加协议号与 capabilities：这份 CLI 能做什么，
                          图形界面据此判断对面是老版本还是新版本）
      --prefix            打印裸的安装前缀（对齐 `brew --prefix`）
  -v, --verbose           Enable verbose output (show detailed logs)

Global Flags (can be used with any command):
  -s, --silent            什么都不打印，靠退出码判断成败
  -S, --show-error        配合 -s：失败时仍然打印错误原因（不带 🌊，方便脚本解析）
  -C, --continue          Resume interrupted downloads (like curl -C -)
  -x, --proxy string      Specify an HTTP/HTTPS proxy (e.g., http://127.0.0.1:8080)
      --skip-ssl          Skip SSL certificate verification (insecure)
      --limit-rate string Limit download speed (e.g., 200K, 1M, 5M)
      --max-time string   每次请求的总时限，用于 install 与 selfupdate
                          （如 40s、1min、1min20s、2h；不带单位按秒）
      --connect-timeout string
                          建连/握手超过这个时间就放弃（同 curl --connect-timeout），
                          一步数据都还没传就能停下来
      --content-time string
                          连上之后，服务器这么久没送来数据就放弃；
                          治的是「连得上但永远不回内容」
      --ver string        Install a specific version of the package

Special Flags:
wave install <pkgname>@<version>   Download certain version(s) of a package
wave install a, b, c@<version>     Install several at once (commas separate them;
                                   each may carry its own @version)
wave uninstall a, b@v1@v2          Uninstall several at once; a package may list
                                   several @versions, or @all for every version
wave uninstall a -a                Remove every installed version of one package
wave upgrade <pkgname>             把软件包更新到最新版本
wave upgrade --all, -a             把所有已装的软件包更新到最新版本
    --remove-old-version           移除比刚装上的版本更旧的版本
    --remove-old-versions          同 --remove-old-version
    --rov                          同 --remove-old-version
    -X                             同 --remove-old-version
    --raw                          给日志和脚本用的输出（install / upgrade / prefix）：
                                   不带 🌊、不带颜色、进度条用井号刻度
    --no-link                      Leave the unversioned link alone (install / uninstall;
                                   the old name --unlink works too)
    --all, -a                      Apply to every installed package (upgrade / link / unlink / which)
    -y, --yes                      所有询问都提前答「是」（install / upgrade / reinstall）：
                                   低于声明的 macOS 照装、--skip-ssl 直接跳过提示、
                                   -X 直接删掉旧版本

Self Update:
wave selfupdate                    Update Summerwave itself
wave selfupdate --max-time=2min    Same, but give each request two minutes
wave selfupdate --dry-run          Print what would be updated and change nothing
wave selfupdate --check            Only report whether a newer version exists; nothing changes
wave changelog                     显示最新版本的发布说明
wave changelog 0.4.2               显示该版本的发布说明

Unversioned Links:
wave link <name>                   Link a package to its highest installed version
wave which <name>                  Show what <name> is linked to (e.g. 🌊 ffmpeg@9.0)
wave relink [<name> ...]           Link commands added to a tree later (pip install writes
                                   console scripts into Shore/python3/<version>/bin/)
wave unlink <name>                 Remove that link

Mirror Configuration:
wave mirror                        Show the address each source is fetched from
wave mirror get --json             Same information, for scripts and GUIs
wave mirror set api https://…      Save an address in your own settings file
wave mirror unset api              Remove it again
    --json / --yaml / --toml       Print the same information in that format
    --raw                          Print ready-to-paste export lines
    --only-set                     With --raw: export only the sources you overrode
    --show-password                Print passwords instead of six asterisks
    --hide-user                    Mask the user name too

Search the Index:
wave search <keyword>              Find packages in the index by name
wave search --all                  List every package in the index
    --json                         Print {query, all, packages} — for GUIs and scripts

Installed Packages:
wave list                          Two columns, one 🌊 per line; an index alias is
                                   shown in parentheses, e.g. java@1.0 (alias: openjdk)
wave list --raw                    One name per line, no 🌊 — for scripts
wave list --json                   One object: each package and all its installed versions
wave which                         Where every versionless link points (name => version)
wave which --raw                   The same as name@version lines — for scripts
                                   (diff it against `wave list --raw` to find
                                   packages that are installed but not linked)

Info Output:
wave info <name>                   Show one package in a human-readable form
    --json / --yaml / --toml       Print the same fields in that format
                                   (name, author, description, homepage, license,
                                   installed, available, latest, plus min_os /
                                   bin_name / url / file / sha256 / deps when
                                   the index has them)
    --raw                          Print the index record exactly as stored

浏览索引：
wave catalog                       索引里的每个包（名字、本机能装的版本、一句话描述）
    --json                         每个包一个对象：name / description / kind /
                                   latest / versions（只列本机能装的那些）
    --refresh                      就算本地快照还新鲜，也重新下载一份
wave index                         本地快照在哪、多大岁数、收了多少个包
wave index refresh                 重新下载一份
wave index clear                   删掉它，下一条命令会自己取新的
wave update                        刷新索引（等价于 `wave index refresh`，不动已装的包）
    --json                         机器可读：status / packages / generated_at

Updates:
wave latest <name>                 Compare what you have with the newest in the index
wave latest --all                  Same, for every installed package
    --json                         Machine-readable output (one object per package)
    --max-time string              Timeout for each request
wave outdated                      Only the installed packages that have an update
    --json                         Array of {name, installed, latest, status}
    --all                          Keep the up-to-date rows too

```

**别名。** 索引里可以给软件包声明别名（例如 `java` 的别名 `openjdk`），凡是接受
包名的地方都能写它（`wave install openjdk`、`wave info openjdk`、`wave uninstall
openjdk`、`wave search openjdk`）。别名在取任何文件之前就解析成规范包名，所以安装
目录仍是 `Shore/java/<版本>`、命令链接仍是 `bin/java`；`wave list` 显示
`java@21.0.13.1 (alias: openjdk)`，而 `which openjdk` 什么也不输出 —— 别名不是命令
链接。

**没有终端时的询问。** 安装过程中最多会问四件事：包声明的 macOS 比本机新、你写了
`--skip-ssl`、`-X` 会删掉旧版本、镜像里没有这个包（是否改试官方源）。`-y / --yes`
一次回答这四件。没有它时，问不到人的运行（`-s`、`--json-progress`、压根没有 tty）
把每个问题都当作**否**，走安全的那条路：什么都不装、证书校验保持开启、旧版本留着、
不离开镜像去连官方源。这是相对 0.1 的有意改动 —— 那时问不到人就把旧版本全删了，
而删除不可撤销，多留一个版本只是多占磁盘。

卸载某个版本会把链接改指向次高版本，没有版本剩余时则删除该链接。`uninstall --no-link`
保持链接原样，但**拒绝执行**会让链接指向“你正在卸载的那个版本”的操作。
**错误码。** 通过 `--json-progress` 报出来的每个失败，其 `error` 事件都带一个稳定的
`code`，图形界面按它分支，不必去匹配会跟着翻译变的英文句子：

```
E_NETWORK     连不上（网络、DNS、超时、代理）
E_TLS         证书被拒（过期、自签、主机名不符）
E_HTTP        对端回了错误状态码
E_NOT_FOUND   索引或镜像里没有这个名字
E_DATA        索引记录本身有缺陷（缺字段、校验和不对）
E_PERMISSION  没有写安装树的权限
E_DISK        空间不足或写盘失败
E_LOCKED      另一个 wave 正持有锁
E_DECLINED    在询问里答否，或没有终端可问
E_USAGE       命令行本身写错
E_FAILED      失败，且不属于以上任何一类
```

码只加不改；含义变了就换新码。`wave version --json` 会列出这份 CLI 支持的
capabilities，界面据此判断对面是老版本还是新版本。

## 🌊 常见问题

常见问题写在 [`docs/FAQ.md`](./docs/FAQ.md)，第一条就是「`wave -V` 像卡住、再按一次回车就好」—— 不是 `wave` 的问题：第一个回车根本没送到 shell。

## 🌊 演示图片

<p align="center">
  <img src="images/demo1.gif" alt="wave install ffmpeg running in a terminal" width="80%" style="max-width: 720px;">
</p>

## 🌊 面向开发者
见 [docs.macwave.org](https://docs.macwave.org/)

## 🌊 支持的软件包
（按字母顺序排列）

同一份清单还出现在 `SeaLane/README.md` 与 [summerwave.org](https://summerwave.org)。加一个软件包要四处一起改，见 [`docs/ADD-PACKAGE-CHECKLIST.md`](./docs/ADD-PACKAGE-CHECKLIST.md)。

```

7zz              by Igor Pavlov
act              by nektos
actionlint       by rhysd
age              by FiloSottile
aria2c           by Tatsuhiro Tsujikawa
ast-grep         by ast-grep
atuin            by atuinsh
autoconf         by Free Software Foundation
bat              by David Peter
batt             by charlie0129
broot            by Denys Seguret (Canop)
btm              by Clement Tsang
btop             by Aristocratos
bun              by Oven
checkra1n        by checkra1n team
chezmoi          by twpayne
choma            by opa334
circleci         by CircleCI
cloc             by Al Danial
cloudflared      by cloudflare
cmake            by Kitware, Inc.
columbula        by Sha0huaZhang
cosign           by Sigstore
delta            by dandavison
deno             by the Deno authors
difft            by Wilfred Hughes
direnv           by direnv
dive             by wagoodman
docker-compose   by Docker
doggo            by mr-karan
dtc              by Device Tree Compiler contributors
duckdb           by duckdb
dust             by bootandy
exiftool         by Phil Harvey
eza              by Christina Sørensen and the eza community
fd               by David Peter
ffmpeg           by FFmpeg Team
fileicon         by Michael Klement
fish             by fish-shell contributors
flyctl           by superfly
fx               by antonmedv
fzf              by Junegunn Choi
gbash            by Free Software Foundation
gh               by cli
git              by Git community
git-lfs          by git-lfs
gitleaks         by gitleaks
gitui            by gitui-org
gleam            by Louis Pilfold and Gleam contributors
glow             by charmbracelet
gmakeinfo        by Free Software Foundation
go               by The Go Authors
golangci-lint    by golangci
gpatch           by Free Software Foundation
gpg              by The GnuPG Project
gping            by orf
grpcurl          by fullstorydev
gtar             by Free Software Foundation
gwget            by GNU Project
hadolint         by Hadolint
hamc             by Sha0huaZhang
helm             by helm
htop             by Hisham Muhammad and the htop team
hurl             by Orange-OpenSource
hx               by Helix contributors
hyperfine        by sharkdp
ipsw             by blacktop
java             by Eclipse Adoptium
jj               by Jujutsu contributors
jless            by Paul Julius Martinez
jq               by Stephen Dolan, Nicolas Williams, et al.
just             by Casey Rodarmor
k9s              by derailed
kind             by Kubernetes SIG Testing
kubecolor        by kubecolor
kubeconform      by yannh
kubectx          by ahmetb
kustomize        by Kubernetes SIG CLI
lazydocker       by Jesse Duffield
lazygit          by jesseduffield
ldid             by Jay Freeman (saurik) / Procursus Team
lefthook         by Evil Martians
linuxwave        by Orhun Parmaksız
lsd              by Abin Simon
m4               by Free Software Foundation
macmon           by Vlad Kens
mint             by Yonas Kolb
mise             by jdx
mkcert           by FiloSottile
mlr              by John Kerl
ncdu             by Yoran Heling
nnn              by Arun Prakash Jana
node             by OpenJS Foundation
nu               by Nushell contributors
nvim             by neovim
oh-my-posh       by Jan De Dobbeleer
ollama           by ollama
palera1n         by palera1n Team
pandoc           by John MacFarlane
pipx             by pipx contributors
protoc           by Google LLC
pwsh             by Microsoft Corporation
pyenv            by pyenv contributors
raku             by The Raku community
rclone           by rclone
restic           by restic
rg               by Andrew Gallant
robinsing        by Sha0huaZhang
ruff             by astral-sh
scala            by VirtusLab
scc              by Ben Boyter
sccache          by Mozilla
shellcheck       by koalaman
shfmt            by mvdan
sk               by skim-rs
skopeo           by the containers project
sops             by getsops
spf              by yorukot
starship         by starship
stern            by stern
syncthing        by Syncthing contributors
task             by go-task
taskwarrior-tui  by kdheepak
tectonic         by Tectonic contributors
testdisk         by Christophe Grenier
tldr             by tealdeer-rs
tmux             by Nicholas Marriott and contributors
tofu             by opentofu
tokei            by Erin P. (XAMPPRocky)
tree             by Steve Baker, Thomas Moore, et al.
trivy            by aquasecurity
trollrestore     by JJTech (@JJTech0130)
tsc              by Microsoft Corp.
ty               by Astral
typst            by typst
uv               by astral-sh
v                by The V Authors
vhs              by charmbracelet
watchexec        by Watchexec contributors
websocat         by vi
xcbeautify       by cpisciotta
xclogparser      by MobileNativeFoundation
xcodegen         by Yonas Kolb
xh               by ducaale
yazi             by sxyazi
yq               by Mike Farah
yt-dlp           by yt-dlp
zellij           by zellij-org
zig              by Zig Software Foundation
zoxide           by Ajeet D'Souza
```
## 🌊 开发 Summerwave

Summerwave 由纯 Python 与 Shell 写成，没有构建步骤 —— 本仓库里的文件就是实际运行的代码。
内部实现见 [`docs/TECHNICAL-GUIDE.md`](./docs/TECHNICAL-GUIDE.md) 与
[`docs/CODE-MAP.md`](./docs/CODE-MAP.md)。

若要阅读或修改源码，先把仓库克隆下来：

```bash
mkdir -p ~/src
cd ~/src
git clone https://github.com/SummerwaveOrg/Summerwave.git summerwave
cd macwave
```

在该目录里运行任何东西之前，请先读下面一节。

### 从最新发布分支切出

所有新开发都基于最新的发布分支（当前是 `1.0`），不要从更旧的版本分支切：

```bash
git switch -c <新分支> 1.0
```

旧分支停在旧内容上，缺少后续修复 —— 从它切出去等于把已经解决的问题重新引入。
发布顺序与分支策略见 [`docs/RELEASE-CHECKLIST.md`](./docs/RELEASE-CHECKLIST.md)。

### 不要从仓库里直接运行

本仓库是源码，不是安装结果。在仓库目录里运行 `wave`，或把仓库中的目录加入 `PATH`，
都会**按设计**失败：Summerwave 依赖 `install.sh` 写出的状态文件（在写死的安装根下），
而该文件记录了装的是哪个版本。

完整的 clone 会报：

```
🌊 Error: Summerwave is a git clone!
```

shallow clone 会报：

```
🌊 Error: Summerwave is a shallow clone!
```

两者之后都会给出同样的建议：用 `install.sh` 安装、选择目录，然后使用安装出来的
`wave`。若要验证正在修改的代码，请在临时根目录下安装一份丢弃副本，或直接运行
`scripts/` 下的脚本 —— 它们作用于当前已有的那份安装。

开发与测试脚本另有一个 `--test`：它不是命令旗标，而是开关，用来跳过上面那条
仓库检查（会从命令行里摘掉，不会与真正的旗标冲突）：

```bash
python3 lib/wave.py --test prefix
```

仓库里还有一份 `lib/wave`：与安装后拿到的那个 shell 启动器是同一份（安装树里
`bin/wave` 指向的就是它）。它由 `scripts/build_wave_launcher.py` 从
`lib/install.sh` 的模板渲染而来（改了模板要重跑它；`test/cli/shellenv_test.bash`
会检查是否落后），**不进发版清单**。用法与装好的命令一样：

```bash
./lib/wave --test prefix
```

### 仓库分工

| 仓库 | 存放内容 |
| --- | --- |
| `SummerwaveOrg/Summerwave` | 程序本体 |
| `SummerwaveOrg/SeaLane` | 软件包索引，每个软件包、每种架构各一个目录 |
| `SummerwaveOrg/configdata` | 已发布的版本、自更新的文件清单、自带的解释器 |

### 源码结构

| 目录 | 职责 |
| --- | --- |
| `lib/` | 入口、帮助、配置路径、自更新 |
| `pkg/` | 安装、升级、卸载、链接、版本号解析 |
| `surfboard/` | 依赖解析、解压、Mach-O 重定位 |
| `scripts/` | 测试与数据审计 |

每个命令都是一个模块，各自只有一个处理函数，由 `lib/wave.py` 统一分派。
所有 Mach-O 改写都集中在 `surfboard/`。

### 收录一个软件包

记录放在 `SeaLane` 的 `pkg/pkginfo_<架构>/<软件包名>/` 下，分两类文件：

- `_<软件包名>@common` —— 所有版本共用的元数据：`des`、`hom`、`lic`、`aut`，
  以及 `bin_name`，即二进制文件安装后的名字。
- `_<软件包名>@<版本号>` —— 每个版本一个文件，包含 `url` 与 `sha256`；当这个软件包
  需要 Summerwave 一并安装的库时，再加上 `deps`。

`sha256` 是必填项。缺少它的记录会被拒绝安装，而不是给出警告后照常安装。
依赖写成 `name@version` 并采用引用计数，因此移除一个软件包不会连带删掉其他软件包
仍在使用的库。

### 运行测试

每个脚本都会完整跑一遍，结果以 `PASS` 或 `FAIL` 呈现：

```bash
/bin/bash test/config/configpath_test.bash    # 配置目录的解析规则
/bin/bash test/install/format_test.bash        # 全部受支持的归档格式
/bin/bash test/install/deps_test.bash          # 依赖安装与级联清理
/bin/bash test/install/link_test.bash          # 不含版本号的软链接
/bin/bash test/install/upgrade_test.bash       # wave upgrade（离线）
/bin/bash test/install/selfupdate_test.bash    # 自更新，最后一步会真的更新一遍
python3 test/install/random_test.py     # 随机化端到端回归，需要联网
python3 scripts/audit_deps.py data # 用已装的库审计索引数据
```

`random_test.py --dry-run` 只挑选软件包并打印计划，不访问网络。

### 参与贡献

所有分支都经由 PR 合入，且至少需要一次批准；禁止强制推送与删除分支。
提交 PR 前请先运行上表中的测试，并说明运行了哪些。报告缺陷时，请附上
`wave --version`、`sw_vers` 与 `uname -m` 的输出。

## ☕️ 捐赠 / Donation

项目每月需要约 **¥349 CNY (约 $52 USD)** 以维持运转，如果你喜欢，请帮我买杯咖啡☕️，非常感谢！无论多少，都是一份心意！

**当前费用明细 (Cost Breakdown):**

| 项目 (Item) | 类型/内容 (Type) | 金额 CNY | 金额 USD |
| :--- | :--- | :--- | :--- |
| 域名 (Domains) | `summerwave.org` | ¥8.39 | $1.25 |
| 服务器 (Server) | 香港云服务器 (镜像/官网) | ¥56.00 | $8.34 |
| AI 辅助开发 (API) | DeepSeek API (按量浮动) | ¥285.00 | $42.45 |
| **总计 (Total)** | | **¥349.39** | **$52.04** |

*(注：☕️ 咖啡机正在预热，收款通道配置中，敬请期待！)*

## 🌊 许可证

Summerwave 基于 **Apache License 2.0** 发布 —— 全文见 [LICENSE](LICENSE)。
Summerwave 安装的软件包各自保留自己的许可证。

## 🌊 联系我们

Email：[hi@macwave.org](mailto:hi@macwave.org)
