# 添加软件包检查清单

这份文档只讲一件事：**把一个新软件包加进 Summerwave 时按什么顺序做、每步怎么验**。
每一条都对应一次真实踩过的坑，写在「为什么」里。

配套文档：[RELEASE-CHECKLIST.md](./RELEASE-CHECKLIST.md)（发版本）、
[CI-AND-PITFALLS.md](./CI-AND-PITFALLS.md)（CI 的坑）、
[SYSTEM-LIB-POLICY.md](./SYSTEM-LIB-POLICY.md)（哪些 `/usr/lib` 依赖必须换成 SeaLane 包）。

---

## 零、先认清一件事：一个软件包同时存在于五到七个地方

> **加包和发版都要动官网，而且动的是不同的地方**（2026-11-24 漏过一次）：
>
> - **加包** → `Pages/index.html` 的 `<div class="pkg-list">` 加一行 `<span>包名</span>`。
>   这一处**只列包名，不带版本**，所以加包不需要动 `i18n.js`。
> - **发版** → `Pages/i18n.js` 的 `version.block`（**8 种语言**）+ `index.html` 里
>   那两行静态兜底，外加 `agreement.notice` 的落款日期与版本。
>   细则与校验命令见 [RELEASE-CHECKLIST.md](./RELEASE-CHECKLIST.md) 第 6 步。
>
> 两条都别只改一半：官网是唯一一个「用户不看代码也会看到」的地方。

加包出问题，十次有九次是下面这几处之一漏了或写岔了。

| # | 位置 | 谁读它 | 漏了的后果 |
| --- | --- | --- | --- |
| 1 | `SeaLane/<包名>/`（`_<包名>@common` 与 `_<包名>@<版本>.<os>-<arch>`） | `wave install` / `search` / `info` | 装不上，或装到一半 404 |
| 2 | **Bottle 仓库的 Release（tag = 包名）** | `wave install` 的下载步骤 | 索引有记录但下不到文件 |
| 3 | `SeaLane/README.md` 的 Supported Packages | 人 | 说明与事实不符 |
| 4 | **`Summerwave/README.md` + `Summerwave/README.zh-Hans.md`** | 人 | 同上，中英各一份 |
| 5 | **`Pages/index.html`（summerwave.org）** | 人 | 官网清单少一个包 |
| 6 | **recipe 与产物**（recipe 在 `SummerwaveOrg/Ports`；历史产物在已归档的 `MacWaveOrg/Ports` 的 Release） | 人、审计 | 只有自建包才有这一处；缺了等于自建产物没有溯源（见[五之二](#五之二自建包上游不发-macos-产物怎么办)） |

第 3、4、5 处是**同一份清单的四个副本**（三份 README + 官网），内容一字不差。改就要四处一起改，
下面第 6 步给了自动核对的办法。第 6 处只对自建包存在 —— 上游发了 macOS 产物的
包不需要它。

> 这几份副本是同形的，所以它们**必然**会一起落后 —— 4.1.4 发布时官网还停在
> 24 个包，而索引里已经有 33 个。谁也没错，只是没人记得改。

---

## 一、选哪些版本

**规则：最近三个大版本，各取最后一个小版本。**

```
delta      0.18.2  0.19.2  0.20.1     ← 三条线各一个
atuin      18.22.0 18.23.0 18.24.4
hyperfine  1.20.0  1.21.0  2.0.0
```

不是「最近三个发布」，也不是「全都收」。理由：同一个大版本内的小版本互相兼容，
用户通常只需要最新那个；而跨大版本时行为可能变（`hyperfine 1.x → 2.0`），
留旧的一条线给人退路就够了。全收会让索引里堆几十条没人装的记录。

### 为什么不选 zip

（本清单只写规则。）

---

## 二、动手前必须确认的三件事

### 0. GNU 项目的包一律带 `g` 前缀

上游是 **GNU 项目**（`hom` 指向 `gnu.org`/`savannah.gnu.org`，`aut` 是 Free Software
Foundation / GNU Project）的，包名与 `bin_name` 都加 `g`：`gtar` / `gpatch` / `gbash` /
`gwget`。**不管当下是否撞车** —— 撞不撞取决于用户装的 macOS 版本，而包名一旦发布就
不好再改。

理由：系统自带的那份往往是**另一个实现**（`/usr/bin/tar` 是 bsdtar、`/usr/bin/patch`
是 Apple 派生的旧版、`/bin/bash` 卡在 3.2），同名安装会把它们顶掉；GNU 版加个 `g`
两边并存，这也是 Homebrew（`gtar`/`gpatch`/`gmake`）与 MacPorts（`gsed`/`gawk`）的惯例。

**不是 GNU 的不要加**：`git`（自有项目，只是用 GPL）、`ffmpeg`、`tmux`、`dtc`、
`testdisk` 都保持原名。

产物通常不用重编译：把已有 Ports 二进制改名 + 重新 ad-hoc 签名即可，见
`Ports/gnu-prefix/relabel.sh`。归档型产物还要把包内登记了原路径的元数据一起改掉
（conda 的 `info/has_prefix`）。

### 1. `bin_name` == 用户在终端敲的命令

`bin_name` 决定 `Shore/<包名>/` 里的树形与 `bin/` 下链接的名字，也决定用户敲什么。

| 情况 | 做法 | 先例 |
| --- | --- | --- |
| 上游产物名就是命令名 | 照抄 | 大多数包 |
| 上游产物名带后缀（`choma_cli`） | 用**用户敲的那个词** | `choma` |
| 上游项目名与命令名不同 | **包名也改成命令名** | `sk`（项目叫 skim） |

最后一条的依据是 `rg`：包名与二进制名一致（`ripgrep` 的包名就是 `rg`）。

```bash
# cd ~/Projects/SummerwaveOrg/SeaLane；加完包之后一次核对全部，不该有任何输出
python3 - <<'PY'
import re, pathlib
root = pathlib.Path(".")
for d in sorted(p for p in root.iterdir() if p.is_dir()):
    common = d / f"_{d.name}@common"
    if not common.exists():
        continue
    m = re.search(r'^bin_name:\s*"([^"]*)"', common.read_text(), re.M)
    if m and m.group(1) != d.name:
        print(f"{d.name}: bin_name = {m.group(1)}")
PY
```

### 2. 上游给不给 sha256

curl 上游 Release 的 `digest` 字段或 `sha256sums.txt`：

| 情况 | 做法 |
| --- | --- |
| 上游有官方 digest | 直接用 |
| 上游没有 | 先用全零占位，再让 Runner 算（见第 3 步的 `probe_sha`） |

**本地不要下载产物算哈希。** 本机连不上 `raw.githubusercontent.com`，而且
26 MB × 几十个包的流量没必要。

#### 已经下载了的产物：别浪费

有两种情况本机会真的把产物拉下来：上游没有 `digest`（只能自己算），或者要补
`min_os`（它只存在于 Mach-O 的 `LC_BUILD_VERSION` 里，见
`SeaLane/scripts/backfill_min_os_from_bottle.py`）。这些文件不要丢在临时目录里等系统清理，
装成命令，顺手就能用：

| 本机 | 放到 | 为什么 |
| --- | --- | --- |
| Apple Silicon | `/usr/local/bin` | Homebrew 的前缀是 `/opt/homebrew`，这里不冲突，而且本来就在 `PATH` 里 |
| **Intel Mac** | `~/opt/mw-source/` | Intel 版 Homebrew 的前缀**就是** `/usr/local`，放进去会和 brew 的包同名顶掉（Mac 开发机基本都装了 Homebrew），所以一律避开 |

- 只搬本机架构的**最新稳定版**；归档文件留着给 Bottle 用，**一个都不要删**。
- `~/opt/mw-source/` 需要自己加进 `PATH`；**不要**在 Intel Mac 上往 `/usr/local/bin`
  里放任何东西 —— 那是 Homebrew 的地盘。

### 3. 这个包有没有依赖

需要动态库的包要在 `deps` 字段登记，否则装完跑不起来。`deps` 写在**版本记录**里
（不是 `@common`），格式是引号包起来的列表，跨行时只声明一次、后续行与首个引号对齐：

```
deps: "libfoo@1.2.3"
      "libbar@2.0.0"
```

---

## 二点五、上游发了新版本（自动更新器开的那个 PR）

包已经在了，只是多了一版。**PR 合并之后还不算完** —— 自动更新器只写
`sha256`/`file`/`url` 三个字段，**产物不会自己出现**。不补产物的话：
`mirror-sync` 第 5 步每天失败（cron 报 `rc=1`），客户端能查到新版本、装到一半 404。

四条命令：

```bash
# 1. 把缺的产物一次补齐（重打 → 上传 → 回填 sha256/file）。默认只报告，--apply 才动手。
/opt/homebrew/bin/python3 scripts/fill_missing_artifacts.py            # 先看缺什么
/opt/homebrew/bin/python3 scripts/fill_missing_artifacts.py --apply    # 真跑，默认 4 并发

# 2. 回填后的索引提交推送
git -C ../SeaLane commit -am 'feat(index): 回填新版本的 sha256/file' && git -C ../SeaLane push

# 3. 同步镜像（产物 + versions 清单；不同步等于线上没有）
ssh <镜像> /root/mirror-sync/sync-run.sh

# 4. 真装一次新版本（沙箱即可，别碰 /opt/macwave）
SUMMERWAVE_TEST=/tmp/s1 /bin/bash lib/install.sh --ci && \
  SUMMERWAVE_TEST=/tmp/s1 /tmp/s1/opt/macwave/lib/wave install <名>@<新版本>
```

几个坑，`fill_missing_artifacts.py` 已经替你处理，但看日志时要认得出：

| 现象 | 含义 |
| --- | --- |
| `resolves to an upstream source tarball` | 这个包上游只发源码，没有 macOS 产物 —— 要去 `SummerwaveOrg/Ports` 加端口，脚本帮不了 |
| `not provided by staging tree: /opt/homebrew/…` | 产物链着构建机的库，要么上游本来就这样（换版本），要么要自己编 |
| 同一个 dylib 有两份（`zlib` 与 `libzlib`） | 依赖闭包里有两个提供者，重定位会判「歧义」，得统一到其中一个 |
| `the payload cannot start on this machine` | 冒烟失败：依赖没装全，或者根本跑不起来 —— 不要上传 |

## 二点六、部署地板：产物到底能跑在哪一版 macOS 上

`minos`（`LC_BUILD_VERSION.minos`）是 dyld 在**加载那一刻**检查的东西。它写错的
后果不是安装失败，是**装完跑不起来**，而且客户端看不出任何异常。

三条规矩：

1. **我们自己编的包**守构建地板：`arm64 = 15.0`、`amd64 = 12.0`
   （`SummerwaveOrg/Ports` 的 `scripts/build-env.sh` 的 `MW_DEPLOYMENT_TARGET_ARM64` /
   `MW_DEPLOYMENT_TARGET_X86_64`）。客户端自身的系统下限由 `config/platforminfo.py`
   的 `MIN_SUPPORTED_OS` 决定（`arm64 = 15.0`、`amd64 = 13.0`），比构建地板更严。
2. **上游产物**的部署目标是别人的构建机定的，我们改不了 —— 只能在索引记录里
   如实写 `min_os`，让客户端在旧系统上给出提示。
3. `min_os` 缺失而产物实际要更高系统 = **谎报兼容性**，是最该修的一种。

查的办法（在镜像站上跑，读本地归档，不下载）：

```bash
# 只看有没有问题
python3 scripts/audit_min_os.py --mirror /www/wwwroot/mirror.repohub.top/Summerwave \
    --arch arm64 --infosource /www/wwwroot/mirror.repohub.top/Summerwave/sealane/HEAD

# 让工具告诉你每条记录该写什么（只提「地板上方」的那类，其余是噪音）
python3 scripts/audit_min_os.py --mirror <镜像> --arch amd64 \
    --infosource <镜像>/sealane/HEAD --suggest /tmp/suggest.tsv
```

`--suggest` 的输出是 `包名<TAB>版本<TAB>平台标签<TAB>需要的 min_os<TAB>当前值`，
照着回填索引即可。**不要**给「地板上方本来就能跑」的产物加 `min_os` —— 那只会让
客户端去警告早就停更的系统。

`scripts/mirror-sync/mirror-sync.sh` 第 7 步会自动跑这一层，有一条不合规就让同步失败。真跑（不只是
声明对得上）仍然只能靠 CI 的 `min-os-smoke`（钉死 `macos-15`）或在旧机器上装一遍。

## 三、正确的顺序

### 第 1 步：查清上游的下载地址

每个版本记录需要 `url`（`https://` 开头，指上游源，审计与制作 Bottle 用；客户端不从它下载）与 `file`（统一为 `<包名>@<版本>.<os>-<arch>.tar.bz2`）。

```bash
gh release view <tag> -R <owner>/<repo> --json assets \
  --jq '.assets[] | "\(.name)\t\(.size)\t\(.digest // "-")"'
```

只认**公开 GitHub Release** 的产物。其他来源（自建站点、私有仓库）都不行 ——
`Sync payloads` 的定时任务只能跟进 GitHub Release。

确认文件名里带架构标记（`arm64`/`aarch64`、`amd64`/`x86_64`），且**两个架构各有一个
明确的产物**。通用二进制（universal）与命名含糊的一律按人工处理，不要猜。

### 第 2 步：写索引记录

```
SeaLane/<包名>/_<包名>@common
SeaLane/<包名>/_<包名>@<版本>.<os>-<arch>
```

字段格式的最终契约在 `SeaLane/CONTRACT.md`（`AGENTS.md` 软链到它）；下面是写入时的要点。

**索引不再按架构分目录**：单远端，架构写在记录名（和产物名）的瓶子标签里。
词表只有 `macos|linux` + `arm64|amd64`（`x86_64` 归一成 `amd64`），由
`config/platforminfo.bottle_tag()` 定义，见 `docs/DATA-LAYER.md` 末节。
所以同一个包的两个架构是**同一个目录下的两条记录**：
`_delta@0.20.1.macos-arm64` 与 `_delta@0.20.1.macos-amd64`。

`_<包名>@common`（各平台共用一份）：

```
kind: "pkg"
des: "A syntax-highlighting pager for git, diff, grep, rg --json, and blame output"
hom: "https://dandavison.github.io/delta/"
lic: "MIT"
aut: "dandavison"
bin_name: "delta"
```

`_<包名>@<版本>.<os>-<arch>`：

```
sha256: "<64 位小写十六进制>"
file: "delta@0.20.1.macos-arm64.tar.bz2"
url: "https://github.com/dandavison/delta/releases/download/0.20.1/delta-0.20.1-aarch64-apple-darwin.tar.gz"
```

要点：

- `kind` 只能是 `"pkg"`（用 `bin_name`）或 `"deps"`（用 `dep_name`），且必须等于目录名
- `aut` 写**上游作者**，会原样出现在四份清单里
- 上游没有官方 digest 时，`sha256` 先写 64 个 `0`，第 3 步会把它换掉
- 不要留空字段，也不要省略 `bin_name` / `kind`
- `file` 一律是 `<包名>@<版本>.<os>-<arch>.tar.bz2`；`url` 只用于审计与制作 Bottle（契约见 `SeaLane/CONTRACT.md`）
- 别名是可选的：在 `_<包名>@common` 加 `aliases: "openjdk"`（多个就照 `deps` 的
  多行引号写法），并同步在索引根的 `ALIASES.toml`（`[aliases]` 表）里加一行
  `openjdk = "java"`。别名只用于
  输入解析（`wave install openjdk`、`wave info openjdk` 等），**不改变**包名、安装目录
  `Shore/<bin_name>/` 和链接 `bin/<bin_name>`，也不会生成 `bin/openjdk`

### 第 3 步：在 GitHub Runner 上补齐 sha256

本地算哈希不可行（见第二节第 2 点）。用 workflow 当探针：

```
Actions → Sync payloads → Run workflow
  kinds          = bottle
  only           = <包名>            ← 只跑这一个，别全量
  publish        = false             ← 先只校验，不上传
  infosource_ref = <你推记录的分支>   ← 记录还在分支上时用这个
  probe_sha      = true              ← 只对全零占位有效
```

日志里会出现：

```
PROBE delta|0.20.1|arm64 bc1839cea69288d4673a24faffbb825d408ca907e0f7d33b1678c9e6cdd5e58e
```

把值回填进 `_<包名>@<版本>`，然后重跑一次（`probe_sha=false`、`publish=false`）
确认不再报校验失败。

> `probe_sha` 只处理 `sha256` 全为零的记录。已经有非零值的记录它一句都不说 ——
> 想让某个包重算，先把那一位改成 0。

### 第 4 步：发布产物到 Bottle 并逐字节回读

```
Actions → Sync payloads → Run workflow
  kinds          = bottle
  only           = <包名>
  publish        = true
  infosource_ref = <分支>
```

产物的形状是固定的（由 `net/domains.py` 决定，别自己拼）：

```
Bottle Release tag  = <包名>
资产名              = <包名>@<版本>.<os>-<arch>.tar.bz2   例：delta@0.20.1.macos-arm64.tar.bz2
```

回读校验，**该包所有平台的产物都要对得上**：

```bash
PKG=delta
for asset in $(gh release view "$PKG" -R SummerwaveOrg/Bottle --json assets --jq '.assets[].name'); do
  printf '%-40s ' "$asset"
  echo "$asset" | grep -q "@" && echo "ok"
done
gh release view "$PKG" -R SummerwaveOrg/Bottle --json assets --jq '.assets[].size'
```

包名改过名时（`skim` → `sk`）：新建一个 tag = 新包名的 Release。
**旧的不要删** —— 已经装了旧名的用户还要靠它卸载。

### 第 5 步：在真实客户端上装一次

索引与产物都对，不代表装得上。至少验证两条：

```bash
wave install <包名>            # 装得上
<命令> --version               # 跑得起来（依赖齐不齐在这一步暴露）
wave uninstall <包名>          # 卸得掉，不带版本号的链接被清掉
```

有条件时两个架构都过一遍。**只测 arm64 是本机方便，不是覆盖**。

**收尾必做：跑一次覆盖矩阵。**

```bash
python3 scripts/bottle_coverage.py            # 汇总：每个平台有几个包有产物
python3 scripts/bottle_coverage.py --missing macos-amd64
```

它同时查两件事，第二件是最容易漏的：

| 缺口 | 客户端表现 | 怎么发现 |
| --- | --- | --- |
| `no record` | `wave install` 说「没有可装版本」 | 索引里这个平台压根没有记录 |
| `no payload` | 装到下载那一步 404 | 有记录，但 Bottle 上没有对应产物 |

「只发 Apple Silicon 上游」这类**永久缺口**要写进本文件（见下方清单），否则下一个
人会当成自己的漏做。当前已知：`batt` / `macmon` / `gitui`（上游只发 arm64）。

`gstat` / `watch` / `python3` / `ruby` / `swipl` 曾经也在这份名单上，现在都能补了 ——
它们的 macOS 侧来源分别是 Homebrew ghcr（Intel 那份已下架）、procps 源码、
conda 闭包 + pip graft、conda 闭包、SWI 源码。补法：

```bash
# conda 闭包（python3 / ruby）：先解析依赖记录并下产物，再用 prepare_bottle 打根包
python3 scripts/conda_closure.py --name ruby --version 4.0.10 --arch amd64 \
    --infosource /tmp/ad/index --cache /tmp/ad/cache
# Linux 上加 --os linux（conda 的 subdir 换成 linux-64 / linux-aarch64）；conda 的
# metapackage（`_openmp_mutex` 这类 `_` 开头的）没有运行时文件，自动跳过
python3 scripts/prepare_bottle.py --kind pkg --name ruby --version 4.0.10 \
    --arch amd64 --infosource /tmp/ad/index --cache /tmp/ad/cache --out /tmp/ad/out

# python3 还要 graft pip（noarch，两个架构同一份字节）
python3 scripts/prepare_bottle.py --kind pkg --name python3 --version 3.15.2 \
    --arch amd64 --infosource /tmp/ad/index --cache /tmp/ad/cache --out /tmp/ad/out \
    --ca-bundle --prune __pycache__ \
    --graft https://conda.anaconda.org/conda-forge/noarch/pip-26.2.2-pyh145f28c_2.conda \
    --graft-sha256 05d34ae3b49973c05c0f2f0f742e202acc6145f733460a0798944b231efd5c1a

# 源码交叉编（swipl / watch / gstat）：../Ports/<名>/build.sh <arch>
SUMMERWAVE_DEPS_DOMAIN=https://<凭据>@mirror.repohub.top/Summerwave/deps \
    /bin/bash ../Ports/swipl/build.sh amd64
```

交叉编有两处必须显式给，否则产物在 Intel 上是坏的：`-DSWIPL_ARCH=x86_64-darwin`
（SWI 默认拿构建机的 CPU 拼架构子目录）、以及 `-Wl,-headerpad_max_install_names`
（改 `@rpath` 要留空间）。

arm64 机器上验 amd64 产物可以走 Rosetta，但必须**按真实布局摆好**：

```bash
mkdir -p /tmp/t/Shore && cd /tmp/t/Shore
mkdir -p cmake/4.5.1 && tar -xjf cmake@4.5.1.macos-amd64.tar.bz2 -C cmake/4.5.1
# 依赖也要摆到各自的 Shore/<名>/<版本>/，否则 @loader_path/../../../ 解析不到
arch -x86_64 ./cmake/4.5.1/bin/cmake --version
```

### 第 6 步：把包加到四份清单（包含官网）

**这一步最容易漏，因为它不在 `SeaLane` 里。**

四份副本，**两种格式**：

- 三份 README：`<包名>` 左对齐 + `by <作者>`；
- 官网 `Pages/index.html`：`<div class="pkg-list">` 里一行一个 `<span>包名</span>`，只有包名、没有作者。

三份 README 之间必须**逐行相同**；官网那份必须是同一批包名、同一顺序。所以不要拿 README
的码块去逐行比官网，格式本来就不一样 —— 比的是「包名序列」：

| 文件 | 位置 |
| --- | --- |
| `SeaLane/README.md` | `# 🌊 Supported Packages` → `(Listed in alphabetical order)` 之后的代码块 |
| `Summerwave/README.md` | `## 🌊 Supported Packages` → `(Listed in alphabetical order)` 之后 |
| `Summerwave/README.zh-Hans.md` | `## 🌊 支持的软件包` → `（按字母顺序排列）` 之后 |
| **`Pages/index.html`** | `Supported Packages` 标题之后 `<div class="pkg-list">` 与它对应的 `</div>` 之间的 `<span>` 列表 |

不要手打。从左对齐的码块里删掉多余空格、重新对齐很费神，而且几处对不齐就看不出来。
用索引把**两份内容一次生成**：

```bash
cd ~/Projects/SummerwaveOrg/SeaLane
python3 - <<'PY'
import re, pathlib

# 已被官网简化过的署名保持简洁，不要让元数据的长串覆盖它
SIMPLE = {"jq": "Stephen Dolan, Nicolas Williams, et al.",
          "tree": "Steve Baker, Thomas Moore, et al."}

root = pathlib.Path(".")                     # 在 SeaLane 仓库根执行
rows = []
for d in sorted(p for p in root.iterdir() if p.is_dir()):
    if d.name.startswith("test_"):           # 测试包不进清单
        continue
    common = d / f"_{d.name}@common"
    if not common.exists():                  # docs/、scripts/ 不是包
        continue
    text = common.read_text()
    if not re.search(r'^kind:\s*"pkg"', text, re.M):
        continue                             # 依赖（kind: "deps"）不进清单
    m = re.search(r'^aut:\s*"([^"]*)"', text, re.M)
    aut = m.group(1) if m else ""
    rows.append((d.name, SIMPLE.get(d.name, aut)))

width = max(len(n) for n, _ in rows) + 2
print("# 三份 README：整段替换代码块内容")
print("\n".join(f"{n:<{width}}by {a}" for n, a in rows))
print()
print('# Pages/index.html：整段替换 <div class="pkg-list"> 里的 <span> 列表')
print("\n".join(f"            <span>{n}</span>" for n, _ in rows))
PY
```

改完一次核对全部四处（README 之间逐行比，官网比包名序列，最后与索引集合比）：

```bash
cd ~/Projects/SummerwaveOrg
python3 - <<'PY'
import pathlib, re


def readme_rows(path, marker):
    s = pathlib.Path(path).read_text()
    start = s.index("```\n", s.index(marker)) + 4
    end = s.index("```", start)
    return [l for l in s[start:end].strip().splitlines() if l.strip()]


def site_rows(path):
    s = pathlib.Path(path).read_text()
    i = s.index('<div class="pkg-list">')
    start = s.index("<span>", i)
    end = s.index("</div>", start)
    return re.findall(r"<span>([^<]+)</span>", s[start:end])


readmes = {
    "Summerwave/README.md": readme_rows("Summerwave/README.md", "(Listed in alphabetical order)"),
    "Summerwave/README.zh-Hans.md": readme_rows("Summerwave/README.zh-Hans.md", "（按字母顺序排列）"),
    "SeaLane/README.md": readme_rows("SeaLane/README.md", "(Listed in alphabetical order)"),
}
ref_name, ref = next(iter(readmes.items()))
for name, got in readmes.items():
    print(f"{name:<32} {len(got):>2} 行  {'一致' if got == ref else '不一致 ← 与 ' + ref_name}")

names = [l.split()[0] for l in ref]
site = site_rows("Pages/index.html")
print(f"{'Pages/index.html':<32} {len(site):>2} 行  "
      f"{'与 README 一致' if site == names else '不一致 ← 与 README'}")

def is_pkg(d):
    common = d / f"_{d.name}@common"
    return common.exists() and re.search(r'^kind:\s*"pkg"', common.read_text(), re.M)


sealane = pathlib.Path("SeaLane")
real = sorted(p.name for p in sealane.iterdir()
              if p.is_dir() and not p.name.startswith("test_") and is_pkg(p))
print("清单缺:", [x for x in real if x not in site])
print("清单多:", [x for x in site if x not in real])
print("按字母序:", site == sorted(site))
PY
```

### 第 7 步：推送与部署

```bash
# 索引 + 它的 README
cd ~/Projects/SummerwaveOrg/SeaLane && git add -A && git commit -m "Add <包名>" && git push origin main

# Summerwave 的两份 README
cd ~/Projects/SummerwaveOrg/Summerwave && git add README.md README.zh-Hans.md && git commit -m "List <包名>" && git push origin <分支>

# 官网：推上去就自动部署（build_type: legacy，无需手动）
cd ~/Projects/SummerwaveOrg/Pages && git add index.html && git commit -m "List <包名>" && git push origin main
```

`summerwave.org` 是 GitHub Pages，推送后自动构建，约 1～3 分钟。确认：

```bash
gh api repos/SummerwaveOrg/Pages/pages --jq .status     # 等到 built
curl -s https://summerwave.org/ | grep -c "<包名>"
```

**`mirror.repohub.top` 不一样**：它是自有服务器，没有自动部署，要自己同步
（见 `docs/MIRROR-SETUP.md`）。镜像不同步时，用镜像的用户装不到新包 ——
索引更新了、产物也发了，但只要镜像没拉，那边的 `wave install` 就找不到记录。

---

## 四、绝对不要做的四件事

### 1. 不要本地打包产物

`sync_payloads.py` 是**字节原样搬运**。自己重新打包会改变字节，
`sha256` 与索引立刻不一致，客户端会拒绝安装（这是对的）。

### 2. 不要用 `contents` API 提交记录

`PUT /repos/…/contents/<path>` 不带 mode，会把 `100755` 重置成 `100644`。
脚本类的包会因此丢可执行位。用 Git Data API，或本地 `git push`。

### 3. 不要把测试包留进清单

`SeaLane` 里有 `test_001`、`test_bin_*`、`test_no_sha256`、`test_wrong_sha256`
这些**故意存在**的测试记录（`test_wrong_sha256` 的哈希就该是错的）。
它们必须留在索引里（测试要用），但**绝不能出现在四份 Supported Packages 清单里**。
第 6 步的生成脚本已经用 `startswith("test_")` 排除。

### 4. 不要在索引里写 `http://`

`url` 必须是 `https://`。客户端会拒绝明文 http（回环地址除外）。

---

## 五、一次加多个包时

用户一次要六个工具是常态。做法完全一样，只是 `only` 收逗号列表：

```
only = delta,atuin,starship,hyperfine,fx,sk
```

但**`probe_sha` 阶段不要合并**：一条记录算错就得重跑全部。先一次探完（反正只打印），
回填后分开验（`publish=true` 时按包拆开跑，某个包失败不连累其他）。

### 关于「最近三个大版本」的实操

上游 tag 往往比预想的多。先列全再挑：

```bash
gh release list -R <owner>/<repo> --limit 40 --json tagName,publishedAt,isPrerelease \
  --jq '.[] | select(.isPrerelease == false) | "\(.tagName)\t\(.publishedAt[0:10])"'
```

- 跳过 prerelease / rc / beta
- 同一大版本里只留**最新**那个小版本（`0.18.2` 而不是 `0.18.0`）
- 三条线各一个，不多不少

---

## 五之二、自建包：上游不发 macOS 产物怎么办

上面整份清单假设「上游有现成的 macOS 产物」。**但有些工具从来不发布 macOS 二进制**，
只能自己编译。`aria2` 就是：1.35.0 之后只剩 Windows 与源码，1.36/1.37 一个 macOS 资产都没有。

自建包没有上游把关，坏包一旦进了索引，用户装完跑不起来 —— 代价是我们的公信力。
所以「能不能上线」不靠人记得，靠下面五道闸门。

### 产物放两处，各管一件事

| 放哪 | 放什么 | 谁读 |
| --- | --- | --- |
| **`SummerwaveOrg/Ports`**（独立仓库；历史产物在已归档的 `MacWaveOrg/Ports` 的 Release） | 构建脚本 + recipe | 人、审计 |
| **`SummerwaveOrg/Bottle`** 的 Release（tag = 包名） | 所有平台的产物，文件名按 `<包名>@<版本>.<os>-<arch>.tar.bz2` | **客户端与镜像** |

**这不是重复劳动，是硬约束。** 客户端的取件地址是拼出来的：

```python
# net/domains.py
url = payload_url(kind, name, filename)      # <BOTTLE_DOMAIN>/<包名>/<文件>
```

索引记录里的 `url` 字段**不参与下载**（`--install-from-source` 已在 0.1.0 删除，没有任何路径读它去下载）。
`choma` 曾经是双份：`Sha0huaZhang/ChOma-macwave` 存原始产物，`SummerwaveOrg/Bottle` 的
`choma` release 供下载。2026-11-21 起原始产物那一份迁到了旧 `MacWaveOrg/Ports`，现已随 Ports 一起归到 `SummerwaveOrg/Ports`。

`Ports` 里每个包三个文件：

```
<包名>/README.md    为什么自建、上游从哪一版起不发 macOS 产物、产物大小与 sha256
<包名>/build.sh     可复现构建：固定上游 tag、固定 configure 参数、两架构分别编、ad-hoc 签名
<包名>/notes.md     实测记录：lipo -archs、min_os、otool -L 输出、跑过的命令
```

### 整树软件包：`install: "tree"`

有些工具天生不是一个文件：`git` 要 `libexec/git-core/git-remote-http`（https 远程全靠它）
和 `share/git-core/templates`，`neovim` / `helix` 要 `runtime/`。这种包在版本记录里多写一行：

```
sha256: "…"
file: "git@2.56.1.macos-arm64.tar.bz2"
url: "https://github.com/SummerwaveOrg/Ports/releases/download/git/git-2.56.1-arm64.tar.xz"
deps: "pcre2@10.50"
relocated: "loader_path"
install: "tree"
min_os: "12.0"
```

| 写法 | 装完长什么样 |
| --- | --- |
| 不写 / `install: "binary"` | `bin/{名}@{版本}/{名}`，只有一个可执行文件 |
| `install: "tree"` | `bin/{名}@{版本}/` 整棵目录（`bin/`、`libexec/`、`share/`…）；`bin/` 下**每个可执行文件**各链一条 |

**缺省是 `binary`，所以这条字段出现之前写的所有记录一个字都不用改。**
写错值（既不是 `binary` 也不是 `tree`）客户端会直接拒绝安装，`validate_update_records.py`
也会拦下。

需要 root 的命令（目前只有 Linux 版 `palera1n` 这类）在版本记录里多写一行：

```
sudo: "true"
```

它只影响链接位置：主命令与整树包 `bin/` 下的其余命令进 `<根>/sbin/`，不进
`<根>/bin/`；安装必须用 `sudo /opt/macwave/bin/wave install <名>`，目标会被
设成 `0700 root:wheel`。客户端**不会**自动加 `sudo`。目录分工、`sudo` 的
`secure_path` 和迁移规则见 [PATH-AND-SBIN.md](./PATH-AND-SBIN.md)。

注意这是**平台相关**的：`palera1n` 在 Linux 官方写 `sudo palera1n -l`，所以 Linux
记录标 `true`；macOS 官方写 `palera1n -l`，macOS 记录不标。`checkra1n` 在 macOS
实测普通用户也能直接运行，同样不标。

安装时 `depsmanager.sh` 会在包目录根下写一个空文件 `Shore/{名}/{版本}/.is_a_tree`。
它是**给装好之后的逻辑看的**，索引里不写它：

- `linker` 据此把链接指向 `…/Shore/{名}/{版本}/bin/{名}`，反推版本时知道要多走一层
- 包内 `bin/` 下其余可执行文件也各有一条带版本号的链接在 `<根>/bin/`（`dtc` 的 `fdtget`/`fdtput`、
  `testdisk` 的 `photorec`、`dpkg` 的 `dpkg-deb`…）。只链主命令等于把包装残：
  这些命令是同一个包里必须一起用的，`wave unlink` 会把它们一起摘掉
- `uninstall` / `upgrade` 删的是整个目录，不关心内部结构

两条硬要求：

- **产物里必须有 `bin/{bin_name}`**，否则安装直接失败（不会悄悄退化成「取第一个文件」）。
- **自动更新器会跳过 `install: "tree"` 的记录**（和 `deps:` 非空一样）。它生成的记录只有
  `sha256`/`file`/`url`，把整树当单二进制装会立刻坏。

自建包还要额外注意编译期写死的路径：`git` 的 `--libexecdir` 是绝对路径，装到
`/opt/macwave/Shore/git/…` 就对不上。收法是产物里带一个两行的 wrapper：
设好 `GIT_EXEC_PATH` / `GIT_TEMPLATE_DIR` 后 `exec` 真正的 `libexec/git-core/git`。

### 五道闸门（顺序不能换）

**① 构建脚本必须可复现。** 固定上游 tag，不跟 `main`；两个架构分别编（不要
universal —— 索引里每个架构各一条记录）；编完 `codesign --force --sign -`。

**② `scripts/selfbuilt_check.sh` 必须全绿。** 一条命令查完架构、签名、min_os、
依赖闭包、sha256、实跑：

```bash
/bin/bash scripts/selfbuilt_check.sh out/aria2@1.37.0.arm64 \
     --arch arm64 --bin-name aria2c --deps "zlib@1.2.13" --run-args "--version"
```

它查出的三类问题，恰好是自建包最常见的三种死法：

| 症状 | 后果 |
| --- | --- |
| 链着构建机的 `/opt/homebrew/...` 或 `/opt/local/...` | 用户机器上 `dyld: Library not loaded` |
| 没声明 `deps:` | 依赖不会跟着装，路径改写找不到目标 |
| universal 或架构标错 | 另一架构的用户装到跑不了的东西 |

**③ 沙箱真装一次，再真跑一次。** 装的是「安装后的产物」而不是原始文件 —— 因为
`install_name_tool` 会改写依赖、`codesign` 会重签，装完的 sha256 **必然**与 Release
里的不同。所以 `--expect-sha` 只对上传前的原始产物用。

**④ 产物里的路径必须指向「装完之后真的在那儿」。** 分两种，都得管：

- **临时路径**：打包必然要解到 `mktemp -d`，那个目录打包完就没了。
  `prepare_bottle.py` 打完包会重读归档搜本轮 `work` / `stage` 路径，命中就删产物并拒绝继续。
- **构建机路径**：conda 的占位前缀（`info/has_prefix`）会被 `apply_has_prefix()`
  换成安装后的绝对路径 `<安装根>/Shore/<名>/<版本>`；`.pc` 的 `prefix`、`#!/` wrapper、
  编译进去的资源目录都属于这一类。改完会复查，占位符还在就拒绝出包。

**不要拿「改了 sha256 会变」当理由放着** —— 重编本来就会变，算出来回填即可。
判据与「什么不算违规」见 [`DATA-LAYER.md`](./DATA-LAYER.md) 的两节。

**⑤ 索引最后写。** 客户端只有从 `SeaLane` 的版本记录看到才会去装；记录不写，谁也不知道它
存在。所以顺序是：产物 → Ports + Bottle → 沙箱实测 → 索引 → 镜像同步 → 四处清单。

### 不再需要 `min_client_version`

`install: "tree"`（整树包）是唯一形态，所有客户端都认它。以前这里要求 tree 记录写
`min_client_version: "4.5.0"` 来拦住更老的客户端 —— 那些客户端跑的是 MacWave 4.x，
读的是另一套索引，已经够不到这条记录了。版本号重置成 0.1.x 之后，这个字段还会反过来
误伤（0.1.x 小于 MacWave 4.5，等于自己拒自己），所以字段与检查一起删掉。

现在记录里**不写**它；写了也不会被读。

### `aria2c`：第一个按这条路走完的包（2026-11-21 上线）

`configure` 里这几个开关把依赖面砍到只剩系统库，值得照抄：

```
--with-appletls          TLS 走 macOS 自带的 Secure Transport（不引 openssl）
--without-gnutls --without-openssl   明确不要另外两种 TLS 后端
--without-libxml2        不引 libxml2（Metalink 随之关闭）
--without-libexpat       不引 expat（同上）
--without-libcares       不引 c-ares（DNS 退回同步 getaddrinfo）
--without-libssh2        不引 libssh2（代价：没有 SFTP）
--without-libnettle      不引 nettle/gmp/gcrypt（消息摘要用 CommonCrypto）
--without-sqlite3        不引 sqlite3
--disable-nls            不引 gettext
```

结果是 `otool -L` 只有 `libz` / `Security` / `CoreFoundation` / `libc++` / `libSystem`，
**索引记录里不需要 `deps:`** —— 这是与 `choma` 最大的区别（那个必须声明
`deps: "openssl@3.0.15"`）。BitTorrent 保留：它不引外部库，且那是 aria2 的主要用途。

> 2026-12-24 更新：aria2c 已按「功能完整」重编，改为动态链接 SeaLane deps
> （`libssh2` / `libexpat` / `c-ares` / `libsqlite` / `libzlib` → SFTP / Metalink /
> 异步 DNS / SQLite cookie / zlib），记录里带 `deps:`；上面这组 `--without-*`
> 只作为「最小依赖」历史写法保留。做法见 `Ports/aria2c/build.sh` 与 `notes.md`。

三个坑：

- **包名与 `bin_name` 都写 `aria2c`**，不是 `aria2`。上游项目叫 aria2，命令叫 aria2c，
  而索引里包名一律等于用户敲的命令名（SeaLane `60e8376`）。叫 `aria2` 会让
  `wave list` / `uninstall` / link 系命令找不到版本 —— 安装目录是按 `bin_name` 建的。
  `wave search aria2` 仍能命中，搜索是子串匹配。
- **1.35.0 的 `osx-darwin.tar.bz2` 是 2022 年的 x86_64**，不能当 arm64 用，也不能当
  「上游还有 macOS 产物」的证据。
- **`selfbuilt_check.sh --arch` 只认 `arm64` / `amd64`**（也接受 `x86_64` / `aarch64`）。
  写成别的值会在参数校验阶段就以 exit 2 退出；早期版本会一路走到架构比对，
  报成「架构不符」，看起来像产物的问题。

实测数据与逐步命令在 `SummerwaveOrg/Ports` 的 `aria2c/notes.md`。

### 坏了怎么止损

发现某个版本确实不能用时，按这个顺序，别改历史：

1. 删掉 `SeaLane` 里那条版本记录（客户端立刻看不到它）；
2. 把包名写进 `scripts/known-bad-records.txt` —— 镜像同步会跳过它，不会把坏产物复制出去
   （目前里面是 `test_001` / `test_no_sha256` / `test_wrong_sha256` 三个测试记录）；
3. Release 上留一句说明（`choma` 那种「已由 X 取代」），不要删资产：删了就没法复核。

**已经装上的用户不受影响**（客户端每次校验 sha256，也不会回收已装的文件），他们看到的是
`wave latest` 里那个版本消失。

### 一个真实案例：`choma` 曾经是坏包

2026-11-21 迁移产物时，闸门②当场发现问题：

```
❌ 依赖 libcrypto.3.dylib 来自 openssl@3.0.15，但索引记录里没声明
```

产物的 `otool -L` 里写着 `/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib`
（arm64）与 `/opt/local/libexec/openssl3/lib/libcrypto.3.dylib`（amd64，MacPorts 的路径），
而记录里没有 `deps:` —— 于是 `wave install choma` 不会装 openssl，路径改写找不到
`libcrypto.3.dylib`，在没装 Homebrew 的机器上直接 `dyld: Library not loaded`。

修法是给两个架构的记录各加一行 `deps: "openssl@3.0.15"`。修完实测：

```
$ otool -L /opt/macwave/Shore/choma/1.0-macwaveteam2/bin/choma | tail -n +2
   /System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation
   @loader_path/../../../openssl/3.0.15/lib/libcrypto.3.dylib
   /usr/lib/libSystem.B.dylib
$ choma
Options: …            ← 跑起来了
```

教训：**「装得上」和「跑得起来」是两件事**，而只有第 6 项依赖检查能提前发现后者。

---

## 六、收尾

```bash
# 索引里的记录数与产物数应当对得上
find ~/Projects/SummerwaveOrg/SeaLane -maxdepth 2 -name '_*@common' | grep -vc '/test_'
gh release list -R SummerwaveOrg/Bottle --limit 100 | wc -l
```

再确认一次第 2 步的 `bin_name` 审计没有输出 —— 加包时最容易顺手把
`bin_name` 写成上游产物名。
