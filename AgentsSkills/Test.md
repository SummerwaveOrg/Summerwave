## 测试

### 硬规则：不能碰真实安装

判断标准只有一条：**这条测试会不会改动「配置里那个安装目录」**。

- **自带隔离的脚本，直接跑就好**：它们要么自己设 `MACWAVE_TEST`，要么用临时 `HOME` 与
  临时配置，要么全程不碰安装目录。这里**刻意不列名单** —— 名单每加一个脚本就过期一次
  （写过「清单」的那几版都留下过半个库的缺口）。要确认某一条，`grep -n 'MACWAVE_TEST\|mktemp'
  test/<group>/<名字>_test.bash` 比读名单可靠；新加的脚本必须自带隔离，这是硬要求。
- **不要从外面 `export MACWAVE_TEST` 再跑整套脚本**：它会盖住这些脚本自己的隔离，
  把本来能过的测试打成一串红。实测 `export MACWAVE_TEST=…` 后跑 `message_test.bash`，
  11 项全部失败，而报错完全看不出是环境问题。
- **会真装真卸的测试必须自带沙箱**：`format_test.bash`、`deps_test.bash`、`link_test.bash`、
  `selfupdate_test.bash` 都用 `scripts/components.sh` 里的 `sandbox_install_tree` 造一棵
  隔离的安装树，并 `export MACWAVE_TEST` —— 绝不读真实的 `/opt/macwave`。
  （2026-11-24 之前它们读真的，`selfupdate_test.bash` 跑一次就把真实安装的 `var/config.sh`
  写成 `4.0.1/TEST`、把树刷成测试版本。）
  新写这类测试时照抄同一套：**不要**图省事去读 `/opt/macwave`。

### 只为 CI 加的旁路，必须用边界注释标出来

**能在这台 macOS 上正常工作的行为，不要为了 CI 改。** 确实需要按平台分叉的（典型例子：
SIP 只存在于 macOS，`mw_sip_status()` 在非 Darwin 上返回 `unknown`），按这个形状写：

```bash
# ==================== 以下至「CI-ONLY END」专为 CI 而加 ====================
# 这层包装不改任何 macOS 上的行为：macOS 跑的是 else 里那份完整断言。
if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "SKIP: 非 macOS，SIP 判定不适用"
else
# ==================== CI-ONLY END（下面这段是 macOS 上真正跑的断言）====================
    ...原样的断言，一行都不改...
fi
```

注释里要写明两件事：**macOS 上一条断言都没删**、**看到 SKIP 就代表这一节本次没有被验证**
（别让「Linux 绿」被读成「跨平台都验过」）。样板见
[`test/install/install_privilege_test.bash`](../test/install/install_privilege_test.bash) 的 SIP 一节。

反过来，「为了可移植而统一写法」不算 CI 旁路 —— 例如 `mktemp` 的模板写成带 X 的完整路径，
在 macOS 与 Linux 上语义相同，那是对的实现，不该包成条件分支。

### 手工验证一条命令时

`MACWAVE_TEST=<临时目录>` 是单条命令的隔离手段：程序把该目录当作 `/`，安装目录、
状态文件、下载缓存与 `HOME` 全部挂进去（实现见 `config/configpaths.py` 的
`_resolve_test_root`，三份 shell 脚本各自读同一个 `MACWAVE_TEST`）。不隔离就会读写本机真实的
`/opt/macwave`，**包括真删掉你装着的包**。

```bash
MACWAVE_TEST=/tmp/mw-probe python3 lib/wave.py mirror
```

只有在「确实要改动这台机器」时，才在真实环境里跑 `wave install` / `wave uninstall` /
`wave selfupdate`。

### 验证带中文的 shell 输出时，先切到 UTF-8 locale

本机的 `LC_CTYPE` 是 `C`，而 GitHub runner 与绝大多数用户的 macOS 是 UTF-8。
这两者对**变量名断词**的行为不同：

```bash
# LC_ALL=en_US.UTF-8 + /bin/bash 3.2 下报 `v?: unbound variable`
set -u; v=OK; echo "值 $v…… 尾"
```

3.2 在 UTF-8 locale 下会把紧跟变量的多字节字符读进变量名，`set -u` 于是报
「变量不存在」。本机 `LC_CTYPE=C` 时完全相同的一行却正常 —— 所以这类错误
**永远只能在 CI 或用户机器上炸**，而且已经炸过两次（`install.sh` 的中文文案、
`update_commands.template.sh` 的下载提示）。

规矩有两条：

1. 变量后面紧跟中文标点时**一律加花括号**：`${VAR}……`、`${VAR}（`。不加也能跑，
   但只在 C locale 下能跑。
2. 验证中文输出要显式切 locale，否则等于没验：

```bash
LC_ALL=en_US.UTF-8 LC_CTYPE=en_US.UTF-8 /bin/bash lib/install.sh --help --zh
```

`scripts/shell_lint.sh` 会扫描全部 `.sh` 里「变量紧跟多字节字符」的写法，两条
流水线都跑 —— 但**它只查文本，不查行为**，所以上面第 2 条仍然要做。

### 别给函数起一个和系统命令同名的名字

> 一次调试时作者在会议室不小心粘贴到 bash 终端，他的 Mac 开始大声播报命令：
> “波浪执行下列命令将 MacWave 添加到 PATH，eval（还念成了 evil）…………（此处省略若干字）”
> 以后谁也不许把函数命名为 say！

这不是段子，是 `lib/install.sh` 里 `mw_say()` 定义上方的原话。macOS 自带
`/usr/bin/say`，它把参数念出来。双语输出函数以前正好也叫 `say`，于是任何一行
`say "…" "…"` 被粘进终端时**不会**报 `command not found` —— 它会念给整个房间听。
在会议室、在开着共享屏幕、在录音的场合，代价都不小。

规矩：

1. 只看「粘错了会不会真的执行」。`say`、`eval`、`test`、`time`、`[` 这类系统命令
   都是高风险的函数名；加前缀（`mw_say`、`mw_say_err`）就够，既短又不会撞。
2. 改名的目的不只是「不朗读」：`mw_say "…"` 误粘贴时会得到一句安静的
   `command not found`，止步于此；而 `say "…"` 会真的跑起来。
3. **文档里的代码样例同样算数** —— 读者会复制。`docs/RELEASE-4.2.3.md` 里那两行
   演示 UTF-8 变量断词的 `say "…"` 就是这样被改掉的，同处还留了一句说明，免得
   后来的人以为历史记录写错了。

`scripts/shell_lint.sh` 第 3 节会扫描全部 `.sh`，只要还出现 `say` / `say_err`
（定义或调用）就报红。它自己排除在外 —— 那份文件必须写出被禁的名字。

### 为什么不隔离会很隐蔽

安装根是**写死**的 `/opt/macwave`，而开发机上它真的存在（早就装过了）。不隔离时
程序读到的就是宿主那棵树，测试在开发机上绿、在 CI 上红，报错还指不到原因。同一个
脚本里有多个互不相干的沙箱时，每个沙箱要有**自己的**测试根，否则共享的
`MACWAVE_TEST` 会让它们互相看见。细节见 [`docs/CODE-MAP.md`](../docs/CODE-MAP.md) 的 2.6 节与 3.5 节。

### 怎么跑

| 命令 | 说明 |
| --- | --- |
| `test/run.zsh <selector>` | 统一入口（人工与 CI 共用）：按组/名字/glob 挑脚本、超时、日志、`--ci`；用法与逐条调用方式见 [AGENTS.md](../AGENTS.md)「测试怎么跑」 |
| `/bin/bash test/<group>/<name>_test.bash` | 直接跑单个回归脚本（清单见 AGENTS.md 的分组列表，别写成数字；目录分类见 docs/CODE-MAP.md）；按上面的判据决定要不要额外隔离 |
| `bash test/meta/structure_test.bash` | 项目结构自检：组件清单与 `wave.py` / `install.sh` / CI 是否一致。纯离线、秒级 |
| `bash test/net/net_policy_test.bash` | 传输层契约：每个请求点是否都带策略。纯离线、秒级 |
| `bash test/install/linksafety_test.bash` | 产物里的符号链接不得跳出 prefix（系统库位置除外）。纯离线、秒级 |
| `python3 test/install/random_test.py` | 随机化端到端，自建沙箱（随机 `HOME` + 随机 `prefix`） |
| `python3 test/install/random_test.py --dry-run` | 只选包与生成参数，不执行任何 `wave` 命令 |

### CI 两条都要绿

合并与发版的判据是**两条流水线都成功**，缺一条都不算通过：

- **GitHub Actions `Format Test`** —— 权威，macOS runner，跑全部端到端（十几个分钟）；
- **CircleCI `quick-feedback`** —— Docker、纯离线，一两分钟给结论。

有一条红就停下，别因为另一条绿就放过。CircleCI 只跑离线的子集，但这不代表它是可选项；
面板上看不到 pipeline 也不等于绿，先确认 GitHub App 触发是否还生效。
详见 [`docs/RELEASE-CHECKLIST.md`](../docs/RELEASE-CHECKLIST.md) 第 8 步。

### 随机测试里的假设必须能确定性证伪

`random_test.py` 随机选包、随机拼参数去跑真实命令，再拿 `predict()` 的结果和实际退出码
比对。这个结构有个反复咬人的失效模式：**`predict()` 里只要有一条分支是凭印象写的，
红的是测试而不是代码**，而且由随机种子决定哪天红 —— 你不知道自己什么时候会撞上。

2026-10-31 一天里它连红四次，四次都是同一类错误：把注释或经验当成了事实。

| 断言 | 实际行为 | 我原来的假设 |
| --- | --- | --- |
| `latest --all --bogus` | 拒绝，exit 1 | 静默忽略 |
| 未知旗标 | 只有 `install`/`upgrade`/`info`/`mirror`/`latest` 拒绝 | 所有命令都拒绝 |
| `install -CsX` | `-X` 对 install 非法、被 `-s` 吞掉、零输出 | 抄了 upgrade 的例子，当成合法 |
| `mirror --only-set` | 必须配 `--raw`，否则 exit 1 | 一律成功 |

**规矩：新增或修改 `predict()` 的任何一条分支，先在本地把这些分支穷举钉死，再推。**

做法是直接调用被测的真实解析器（`help.py`、`mirrorinfo.parse_args` 等），把所有参数组合
跑一遍，与 `predict()` 逐组比对 —— 而不是等随机种子抽到某一组：

```python
# 例：mirror 的 7 个旗标，取 0~3 个，共 64 组，逐组比对退出码
for n in range(4):
    for combo in itertools.combinations(FLAGS, n):
        ...
```

几十行、一两秒的事，比一次 CI 往返便宜得多。阶段 0（`phase_flag_sanity`）与阶段 7
（`phase_flag_matrix`）就是把这几处踩过的假设固化成了常驻断言：以后加命令或加旗标，
往这两处补一条，不要只靠随机抽样兜底。

## 分支：`0.1` 是已发布线，`1.0` 是开发线，`main` 跟已发布线

| 分支 | 角色 | 谁能动 |
| --- | --- | --- |
| `0.1` | **已发布线**（当前 0.1.x）。tag 从这里切；线上出问题只往这里修 | 热修 |
| `1.0` | **开发线**。本地索引、下一批功能都在这里，允许长时间不发版 | 日常干活 |
| `main` | **镜像站的工具来源**，内容跟 `0.1` | 只随已发布线走 |

（2026-12-03 切的分线：`0.1` 从当时的 `1.0` 拉出来当已发布线，
`1.0` 继续做本地索引与后续更新。）

## 镜像站的工具从 `main` 拉，所以 main 不能跑没发布的代码

镜像站的同步工具不是本地副本 —— `mirror-sync.sh` 第 1 步会从远端
**`Summerwave main`** 拉一份 checkout（`/root/mirror-src/tools`），后面的
`sync_payloads.py`、`build_versions_index.py`、`audit_min_os.py` 全都从那里跑。

所以：**`main` 落后于已发布线时，改了的那几个工具永远不上服务器**，而同步脚本
只会「跳过」那一步（它以为工具还没写）。

工具改动要区分来源：

- 从 `0.1` 出来的（随版本发布）→ 快进 `main`，一条命令：
**网络畅通**：
```bash
git push origin main
```
**网络不畅**：
```bash
git -c http.version=HTTP/1.1 push origin origin/0.1:refs/heads/main
```
**仍然不行**：
```bash
git push-proxy origin main
```
这是对的，不要检查`git push-proxy`是什么（除非特殊声明或同意），这样只会浪费token。

- 只在 `1.0` 上、但服务器现在就需要（例如本地索引要的 `build_catalog.py`
  得先让 `mirror-sync.sh` 生成 `catalog.json`）→ **只挑那几个文件过去**，
  不要整条线快进，否则服务器会跑未发布的客户端代码：

```bash
git switch main && git checkout 1.0 -- scripts/build_catalog.py scripts/mirror-sync/mirror-sync.sh
git commit -m "tools: 在 main 上先落 generate catalog 这一步（0.1 的客户端不读它）"
```

这个坑踩过一次真实代价：`audit_min_os.py` 加进 `mirror-sync` 第 7 步之后，
第一次跑显示「工具克隆是旧的，跳过」—— 全绿，但什么也没查。

`push -u` 那种写法不行（本机走 HTTPS 且要求 HTTP/1.1），用上面这一行。

## 推送（仅限本仓库）

**CircleCI 的额度有限**，每次 push 都要花掉一轮 `quick-feedback`。所以：

- **没有实质内容的改动不要单独推。** 只改文档、README、注释、版本号这类，留在本地提交里，
  攒到下一次真正改代码时一起推。
- **一次改动只推一次。** 改一处推一次，额度全花在往返上，还把「是哪次提交坏的」搅浑。
- **不要为了看 CI 变绿去推空提交或 `--allow-empty`。** 想验证行为用
  `python3 test/install/random_test.py --dry-run` 或对应的本地脚本。
- **提交本身不受限制** —— 本地随时可以提交，受限的只是推送频率。
- **例外：要进发布的内容必须在打 tag 前推上去。** 文档改动攒着没问题，但
  `docs/RELEASE-*.md` 这类要随 tag 一起交付的，得在打 tag 前那一次推送里带上，否则
  tag 里就缺文件（3.2.1 的 tar 就少过两个文件）。

### 纯文档推送用 `[skip ci]`

CircleCI 与 GitHub Actions 都认提交信息里的 `[ci skip]` / `[skip ci]`：只要推送里
**最后一条**提交带这个标记，整次推送都不建 pipeline，CircleCI 面板上也不会出现这条
记录。纯文档、注释、README 的推送就走这条路 —— 既不给 CircleCI 花额度，也不用等
`Format Test` 跑十几分钟：

```bash
git commit -m "docs: 补充发布说明 [skip ci]"
git push origin 4.1
```

四条注意：

- **只标记纯文档提交。** 碰了 `lib/`、`pkg/`、`surfboard/`、`scripts/` 就照常跑，
  双绿门槛见上一节。
- **一次推送里既有代码又有文档时，别把带标记的那条放在最后。** 判据是「最后一条」，
  所以「先推代码、再补一条 docs + 标记」会让**整次**推送不建 pipeline，代码提交
  从未被验证 —— 2026-11-16 实际发生过（`912eeef` 是代码，`50740b7` 是文档带标记）。
  要么把文档提交放到代码提交之前，要么事后手动补一次：
  `gh workflow run format-test.yml --ref <分支>`（`workflow_dispatch` 不受标记影响）。
- **`sync-release-branch.yml` 也会被跳过** —— 往 `4.1` 推 `[skip ci]` 之后 `main`
  不会自动跟上。要么等下一次正常推送（它会自己补），要么手动跑一次：
  `gh workflow run sync-release-branch.yml --repo MacWaveOrg/MacWave`。
- **被跳过的提交不显示任何状态**，别把「没看到红线」当成「绿了」。要发版的内容
  该跑还得跑，被跳过的提交从未被验证过。
- 通过 API、定时任务触发的 pipeline **不会被跳过**，`[skip ci]` 只对 push 有效；
  fork 的 PR 也不支持。
- **提交信息里只要「出现」这个字符串就会跳过，哪怕你是想批评它。** 判据是子串匹配，
  不看语境 —— 一句「main 上那 7 个 [skip ci] 提交……」就让整次推送静默地没有流水线。
  2026-11-13 实际踩过：改完代码、推了 main 与 4.4，两条流水线一条都没建，而面板上
  只是「没有新记录」，看不出是被跳过的。要提这件事就写成「skip-ci 标记」。
  自查：`gh run list --commit <sha>` 为空 = 没跑，不是「还在排队」。

这条规则只对 Summerwave 生效，本机其它仓库不适用。

