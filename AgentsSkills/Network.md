# 下面的网络环境说明适用于贡献者Sha0huaZhang

## 凭据（本机环境）

本机 `~/.zshrc` 里有 MacWave 的镜像环境变量（`MACWAVE_*_DOMAIN` 等），其中若干项
带着密码。

- **禁止直接读取 `~/.zshrc`**：`cat`、`grep`、`sed`、`source` 一律不行，也不要把它
  的内容复制到别处或贴进对话。
- 需要知道当前生效的地址时，**只用 `wave mirror`**：它默认把密码打码成固定的六个
  星号，星号个数与真实长度无关。
- **禁止给 `wave mirror` 加 `--show-password`** —— 也不要把它写进任何测试、脚本或
  CI 步骤。那会把密码打进入终端、日志与构建产物。
- 输出要转给别人时，再加 `--hide-user`，连用户名一起盖掉。

## 网络（本机环境）

> **走 `api.github.com`（`gh api` / `gh release …`）。无论何时、无论什么用途，这条总是好用。**
>
> 这不是"raw 挂了时的备选"，是**默认做法**：列发布、挑资产、取单个文件、下载产物、
> 读 sha256 —— 全部先想 `gh`。实测同一条链路上，`curl github.com` / `raw.githubusercontent.com`
> 会超时或直接断（退出码 16 / 28 / 35），而 `gh api`、`gh release view`、
> `gh release download` 一次就过。走 API 还顺带省掉两件事：不用自己算 sha256
> （资产的 `digest` 字段就是），不会被 302 到 CDN 那一段弄断。

### 校园网的四个特点（决定默认域名与下载方式）

目标用户和本机都在校园网里。下表是实测出的可达性，**不是猜测，也不是"偶尔慢"**——
它决定了哪些地址能放进默认关键路径：

| 通道 | 实测 | 用法约束 |
| --- | --- | --- |
| `raw.githubusercontent.com` | **几乎总是失败**（退出码 35，握手就断） | 绝不能放在默认关键路径上（索引 `api`、核心本体 `core`、`bash <(curl …)` bootstrap）。镜像 / `api.github.com` 才是出路 |
| `github.com`（含 `releases/download`） | 稳定率未知 | 不宜作为唯一下载路径；能指向镜像就指向镜像 |
| `api.github.com` | 成功率很高，且速度快 | **首选**。资产走 `assets/<id>`（302 到 CDN），内容是 contents / tarball |
| `codeload.github.com` | 有时可用，偶尔慢 | 适合整包下载（核心树 `stage_core_tree` 已用它） |
| aria2c **多线程/分段** | 极易触发限速 | 约束的是**下载方式**，不是软件：单连接（curl 默认）优于分段并发 |

由此得到两条硬规矩：**先想镜像，再想 `gh`，最后才想 `curl github.com`**；
**永远不要写多线程/分段下载**（镜像 TTFB 0.2 s，分段只换来限速）。

完整背景与复核日期见 `docs/PROJECT_CONTEXT.md` 的「校园网环境约束」。

**本机访问 `raw.githubusercontent.com` 经常连不上** —— 实测 `curl` 直接返回退出码 35
（SSL 连接错误），不是慢，是握手就断。这是本机的链路问题，重试通常也无效，别把它
当成代码或配置错误去排查。

取仓库里的文件内容，**优先用 `gh api`**，它走 `api.github.com`，同一条链路上正常：

```bash
gh api repos/MacWaveOrg/configdata/contents/versiondata/latest_version \
  -H "Accept: application/vnd.github.raw"

gh api repos/MacWaveOrg/MacWave/contents/lib/wave.py \
  -H "Accept: application/vnd.github.raw"
```

两点边界：

- **被测行为本身不能换。** 客户端真从 raw 地址取数的那部分（`install.sh`、
  `selfupdate.sh`、`domains.py` 的默认值）照旧用 raw —— 那是要验证的对象，
  用 `gh api` 绕过去等于没测。
- **`git` / `gh` 拉代码不受影响**，只有「用 curl 抓单个 raw 文件」这条路会挂。

常用几招（都是 `api.github.com`，本机实测可用）：

```bash
# 最新发布的 tag 与资产清单（含每个资产的 sha256，字段名 digest）
gh api repos/<owner>/<repo>/releases/latest \
  --jq '.tag_name, (.assets[] | "\(.name)\t\(.size)\t\(.digest)")'

# 下载某个资产（比自己拼 URL 可靠：不用处理 302 到 CDN）
gh release download --repo <owner>/<repo> --pattern '<资产名>' --clobber -O out.tgz

# 仓库里某个文件的内容
gh api repos/<owner>/<repo>/contents/<路径> -H "Accept: application/vnd.github.raw"
```

