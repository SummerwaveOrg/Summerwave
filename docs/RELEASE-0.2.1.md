# Summerwave 0.2.1

> 2026-12-04 · 0.2.0 的跟进版。没有改安装布局，没有删东西。
> 上一版：[0.2.0](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.2.0%402026-12-03T1353Z)

这一版对用户可见的只有两件事，其余是打包侧的基础设施 —— 但正是那些设施让 Intel
Mac 上能装的包从 137 个变成 163 个（共 166 个）。

## 一、环境变量的新旧名字互为别名

品牌换成 Summerwave 之后环境变量本应叫 `SUMMERWAVE_*`，但旧名已经散在用户的
`.zshrc`、企业镜像地址、CI 脚本和镜像站自己的同步脚本里。改名只改代码不改别人的
机器，结果会是「升级完镜像地址不生效」—— 而且不报错，只是悄悄退回官方源。

现在三个前缀都认，规则一条：**新的赢，旧的补齐**。

| 优先级 | 前缀 | 来自 |
| --- | --- | --- |
| 1 | `SUMMERWAVE_*` | 现在 |
| 2 | `MACWAVE_*` | 合并前的 macOS 侧 |
| 3 | `LINUXWAVE_*` | 合并前的 Linux 侧 |

```bash
# 下面三种写法等价，都不需要改已有的配置
export SUMMERWAVE_API_DOMAIN=https://mirror.example.cn/Summerwave/sealane/HEAD
export MACWAVE_API_DOMAIN=https://mirror.example.cn/Summerwave/sealane/HEAD
export LINUXWAVE_API_DOMAIN=https://mirror.example.cn/Summerwave/sealane/HEAD
```

同一进程里三个名字永远是同一个值，所以「旧脚本读旧名、新代码读新名」不会打架。
`wave -h` 与手册里只展示新名，并注明旧写法仍然认。

装机器（`install.sh`）与卸载器（`uninstall.sh`）各带一份同规则的实现 —— 它们是
curl 下来直接执行的，等不到 Python 那一层。

## 二、长旗标不缩写

`--pro` 看起来像 `--proxy` 的缩写，但它就是一个未知旗标。以前只说「未知旗标」，
用户会以为自己拼错了；现在单列一条，说清「不缩写」并给出完整写法：

```
🌊 Error: unsafe short prefix --pro for `wave install`
🌊           you ran: wave install jq --pro https://localhost:8080
🌊                                    ^^^^^
🌊 Next      Short prefix matching may cause ambiguity, please output the complete option.
🌊           You probably meant: --proxy
```

只对长旗标生效：短旗标（`-sX` 这类合并写法）从来不缩写。

## 三、打包侧（用户可见的结果是「能装的包更多了」）

- **Intel Mac 缺口收口**：`python3` / `ruby` / `swipl` / `watch` / `gstat` 都补上了
  `macos-amd64`。前两个走 conda 闭包（`python3` 另把 pip graft 进树里），后三个
  源码交叉编。macOS 侧现在 163 / 166，剩下 `batt` / `gitui` / `macmon` 是上游只发
  Apple Silicon 的永久缺口。
- **9 个包补齐 4 个平台**（`atuin` / `circleci` / `cloudflared` / `dua` / `flyctl` /
  `mise` / `shellcheck` / `ty` / `zoxide`），共 33 个产物。
- 新工具 `bottle_coverage.py`（哪个包在哪个平台缺产物）、`conda_closure.py`
  （conda 依赖闭包 → 索引记录 + 产物）。`prepare_bottle` 新增
  `--bundle-dep` / `--wrap-script` / `--move-to-bin` / `--skip-dep`。
- `fill_missing_artifacts.py` 修掉一个命名 bug：上游是裸可执行文件时它去找一个不带
  扩展名的产物，于是「报告说缺、构建说成了、上传找不到、镜像 404」。

## 四、镜像

- 同步工具本身改跟 `1.0` 分支取（原先固定 `main`，服务器因此一直跑几个月前的脚本）。
- 新增第 8/8 步：同步 WaveUI 的站点与**正式 Release** 的 dmg
  （`https://mirror.repohub.top/waveui/`）。dmg 只从 GitHub Release 取，仓库里
  `dmg/` 下的本地调试构建永远不会进镜像。

## 五、升级

```bash
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh \
  -o install.sh && /bin/bash install.sh
```

装好的 0.2.0 也可以直接 `wave selfupdate`。

## 六、一个双击就装好的 .pkg（可选）

除了 `install.sh`，这一版还附了一个磁盘镜像式的安装包：

**`Summerwave-0.2.1@2026-12-04T0205Z.pkg`** —— 双击、下一步、装完。里面是
Summerwave 0.2.1 加 Summerwave UI 0.2.0（universal，Apple Silicon 与 Intel 通用）。

- **全程离线**：代码树、两份 macOS 自带 Python、`requests`/`packaging`/`urllib3`/`rich`
  的十个轮子都在包里，安装过程一次网络请求都不发。
- 装完之后 `/opt/macwave/bin` 通过 `/etc/paths.d/summerwave` 进 PATH —— 不猜你用
  bash、zsh 还是 fish，新开一个终端窗口就生效。
- 包是**未签名**的（我们手上没有 Developer ID），第一次打开请在图标上右键 →「打开」，
  或在「系统设置 → 隐私与安全性」里放行一次。

它和 `install.sh` 装出来的东西完全一样，只是不用开终端。
