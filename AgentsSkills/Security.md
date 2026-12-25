## 安全：符号链接不得跳出 prefix

**若一个软件包（payload）里含有符号链接，必须检测它是否跳转到 `prefix` 之外。
凡是解析后落在安装根目录外的链接，一律当作缺陷处理，不许跟随。**

这条规则防两件事，缺一半都不成立：

| 攻击者用越界链接能做什么 | 为什么算漏洞 |
| --- | --- |
| 链接指向隐私文件（`~/.ssh/id_rsa`、`~/Library/Messages/…`），再附带一个读它的程序 | 读到用户从未授权的内容 |
| 链接指向 MacWave 之后**要写入**的路径 —— `surfboard/transfer.sh` 的 `install_name_tool` 改写、`.part` → `mv` 落盘、卸载时的 `rm -rf` | 以用户身份在安装树之外写文件、删文件 |

这与「归档里的 `../` 条目」不是同一件事。一个成员的名字可以老老实实待在目标目录内，
而它的**链接目标**指向任何地方：

```
lib/innocent.dylib -> /Users/someone/.ssh/id_rsa
```

`../` 过滤看不见这个，`tar` 自己也不管。

### 唯一的例外：系统库位置

链接落在下面这些位置（含子目录）时不算越界：

```
/bin   /sbin   /usr/bin   /usr/sbin   /usr/lib   /usr/libexec
/System   /Library/Apple
```

两条理由必须同时成立，所以只给这几处开口子：

1. **SIP 提供保护。** 系统完整性保护（SIP）连 root 都拒绝写这些路径，
   「顺着链接去写」那半边威胁不成立；而上游产物里本来就有指向 `/usr/bin` 的正常引用。
2. **那里不含隐私文件。** 只有操作系统自带的二进制与库，没有用户数据，
   「顺着链接去读」那半边也不成立。

其余一律不例外：`/Users`、`/Applications`、`/Library` 里 `Apple/` 以外的部分、`/private`、
`/opt`、`/etc`、`/var` —— 都有用户数据，且大多不受 SIP 保护。

### 实现位置（MacWave 4.2 起生效）

解压工具自己不做这件事，所以检查放在**解压之后、落盘之前**：

| 环节 | 位置 |
| --- | --- |
| 规则与豁免清单 | [`config/configpaths.py`](../config/configpaths.py) 的 `SYSTEM_LINK_PREFIXES` / `escaping_links()` / `assert_links_inside()` |
| 调用点 | [`surfboard/depsmanager.sh`](../surfboard/depsmanager.sh) 的 `mw_assert_no_escaping_links()`，`tree` 与 `binary` 两种形态都调 |
| 回归 | [`test/install/linksafety_test.bash`](../test/install/linksafety_test.bash)：六种链接的判定、报错内容、真实漏斗拒绝且不留半成品、「合法产物不被误杀」 |

`assert_links_inside()` 是唯一实现，别在别处抄第二份。拒绝时会先删掉解压临时目录
再退出 —— 正常路径上由调用方在装完之后删，而这条路径是 `exit`，轮不到那一步。

新增或修改解压、落盘、重定位、卸载这几条路径时，按这条规则处理链接：

- 落点在 `prefix` 内 → 放行；
- 落在上面那几处系统位置 → 放行；
- 其它 → 拒绝，且报错要指出是哪个成员、指向哪里。

相邻的两个工具函数别混用：[`config/configpaths.py`](../config/configpaths.py) 里
`assert_inside()` 会跟随最后一段软链接，`assert_inside_entry()` 不跟随 —— 判断
「链接本身在不在树内」用后者，判断「顺着它写会不会跑出去」用前者。

### 安全版本怎么对外说

**发布说明一律双语，英文在前**：同一份 `docs/RELEASE-<版本>.md` 里先英文全文、再
`---`、再中文全文，两段各自完整（表格、代码块、实测数据都要有），中文段就是原文、
不因补英文而改写。标题前缀也是英文在前。细则见
[`docs/RELEASE-CHECKLIST.md`](../docs/RELEASE-CHECKLIST.md) 第 6 步。

安全修复的版本，**Release 标题必须带安全前缀**：能让机器被接管或数据被拿走的
（或旧版装出来的结果本身就是坏的）用 `[Urgent security update 紧急安全更新]`，
其余用 `[Security update 安全更新]`；判不准按紧急写。正文要有
可复现的证据而不是「修了 X」：具体威胁场景、新旧版本并排的实测数据、拒绝之后没有
副作用、一个正面对照、以及用户自己能跑的自查命令。

**对照表里的 ✅/❌ 一律按读者的利益着色**：✅ = 被拦住（对用户安全）、
❌ = 逃逸成功（对用户危险），并在表头写明这句 —— 「攻击是否成功」和「防护是否生效」
是反的，不写清楚就会被读反。

细则与命令见 [`docs/RELEASE-CHECKLIST.md`](../docs/RELEASE-CHECKLIST.md) 第 7 步，
样板是 [`docs/RELEASE-4.2.0.md`](../docs/RELEASE-4.2.0.md) 第一节。

## 包级元数据：`min_os`（实验性，MacWave 4.3 转正）

索引的版本记录可以带 `min_os: "12.1"`，声明这个包要求的 macOS 下限。

**它只是提示，不是安全边界。** `minos` 是构建时写进 Mach-O 的最低声明，不等于
真实 API 需求：`jq@1.8.2` 声明 14.0，在 12.7.6 上实测照常运行；`pandoc@3.13`
声明 15.0 则可能真的调到新符号。客户端分辨不了这两种情况，所以把决定权交给用户。

行为矩阵（MacWave 4.3 之前保持这个形状，不要单方面改成硬拦截）：

| 情况 | 行为 |
| --- | --- |
| 记录里没有 `min_os` | 静默放行 —— 字段还没普及，误报会让所有人以为坏了 |
| 本机版本 ≥ 声明 | 静默放行 |
| 本机 < 声明，默认 | 黄字警告 + 问 `Continue installing anyway? [y/N]` |
| 同上，答复 `y` / `Y` | 越过，继续安装 |
| 同上，其它任何答复（含直接回车、`yes`、非交互读不到） | 中止，**不下载** |
| 同上，带 `-s`（含 `-sS`） | 不询问，直接中止。纯 `-s` 一个字节都不输出；`-sS` 才把原因打出来 |
| 同上，`-F` / `--force` | 不问，直接装 —— **再看 `-s` 也压不住它** |
| `wave info` | 打印 `Requires macOS: <ver> or later` |

两条实现约定：

- **`-s` 的静默不是靠「每个 print 都判断一下」**。`silent.silence_everything()`
  在 fd 层把 1、2 指向 `/dev/null`，子进程（curl、进度条）也一起闭嘴；带 `-S` 时
  不换 fd，改由 `machine_readable()` 剥掉行首 🌊。
- **`cli/silent.py` 一个文件两段，别混**：A 段是参数层（哪些命令能静默、怎么剥
  旗标），只被 `wave.py` 调用、会 `sys.exit` 也会改 fd；B 段是运行期闸门
  （`say` / `ask` / `show`），`pkg/` 与 `surfboard/` 都用它、**不许退出**。
  往这个文件里加东西时，先想清楚它属于「解析」还是「输出」，放进对应的段。
- **「哪些命令能静默」以 `silent.SILENT_COMMANDS` 为准**。`flags.py` 的
  `COMMAND_FLAGS` 里也有一份，那只是为了让 `describe("-s")` 说得出「只适用于哪几条」；
  加一条能静默的命令要改两处，`test/cli/flags_test.bash` 会拦。`-s` **不能放回
  `GLOBAL`** —— `GLOBAL` 的语义是「任何命令都接受」，而 `wave list -s` 是被拒绝的。
- **`-F`/`--force` 的优先级最高**，判断在 `-s` 之前 —— 否则无人值守安装遇到声明
  偏保守的包（`jq` 那种）就没有出路。

**加新包时**：产物在 macOS 14 上构建，`min_os` 就是 14.x，旧系统用户会看到询问。
这不是错误，但要知道它会挡住一部分人；`-F` 是给批量和 CI 场景留的门。

落点：

| 做什么 | 在哪 |
| --- | --- |
| 安装前判断 | [`pkg/pkginstaller.py`](../pkg/pkginstaller.py) 的 `confirm_min_os`，位于版本记录读完之后、下载之前（`step 6/11`） |
| info 展示 | [`pkg/pkginfohelper.py`](../pkg/pkginfohelper.py) 的 `fetch_version_min_os` |
| 数据回填 | `SeaLane` 仓库两个脚本：`backfill_min_os.py` 取本机已装的树（快，只覆盖装过的）；`backfill_min_os_from_bottle.py` 按包下载 release 资产（能覆盖全库两架构）。都取整包最大值 |
| 回归 | [`test/index/minos_test.bash`](../test/index/minos_test.bash)，双 CI 都跑 |

