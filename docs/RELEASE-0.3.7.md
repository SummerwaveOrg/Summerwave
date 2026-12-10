# Summerwave 0.3.7

> 2026-12-10 · 镜像保留策略、内置 openssl、repack 签名事故。
> 上一版：[0.3.6](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.6%402026-12-05T1746Z)

从这一版起，每个问题都登记成 issue 并编号，发布说明直接引用编号
（[#1](https://github.com/SummerwaveOrg/Summerwave/issues/1) …
[#11](https://github.com/SummerwaveOrg/Summerwave/issues/11)）。

## What's Changed

* `wave -V` hangs on macOS: `detect_lang()` blocks in `defaults`/cfprefsd — #1 — https://github.com/SummerwaveOrg/Summerwave/issues/1
* Mirror only grows: a 40 GB disk fills up in two months — #2 — https://github.com/SummerwaveOrg/Summerwave/issues/2
* No fallback to upstream when the mirror has no payload — #3 — https://github.com/SummerwaveOrg/Summerwave/issues/3
* `--yes` / `--no` used short flags and could be combined — #4 — https://github.com/SummerwaveOrg/Summerwave/issues/4
* curl options could only be passed as a raw string — #5 — https://github.com/SummerwaveOrg/Summerwave/issues/5
* Hashing and signature verification depended on the system `openssl` — #6 — https://github.com/SummerwaveOrg/Summerwave/issues/6
* Mirror sync pins its tools clone to `1.0`, so new steps are skipped silently when `1.0` lags — #7 — https://github.com/SummerwaveOrg/Summerwave/issues/7
* Retention policy is lost when the cron entry is reinstalled — #8 — https://github.com/SummerwaveOrg/Summerwave/issues/8
* conda placeholder rewriting truncates suffixes: ncurses' terminfo directory becomes unusable — #9 — https://github.com/SummerwaveOrg/Summerwave/issues/9
* Repack rewrote bytes without re-signing: SIGKILL on page fault — #10 — https://github.com/SummerwaveOrg/Summerwave/issues/10
* Packaging gate only verified the main binary's signature, not the libraries — #11 — https://github.com/SummerwaveOrg/Summerwave/issues/11

**Full Changelog**: https://github.com/SummerwaveOrg/Summerwave/compare/v0.3.6%402026-12-05T1746Z...v0.3.7%402026-12-10T0651Z

---

# 中文说明

## 一、`wave -V` 挂起（#1）

`-V` 之前会先走 `detect_lang()`，它会阻塞在 `defaults` / cfprefsd 上，命令卡住
不返回。现在在 `detect_lang()` 之前直接短路返回版本号。

## 二、镜像保留策略（#2、#3、#7、#8）

镜像的 `bottle/` 只增不删，实测每天 0.7–1 GB，而 16 GB 里 10.4 GB 从未被下载过。

- **保留策略（#2）**：新增 `--keep-versions N`，每个 `(包, os, 架构)` 只留最新 N 个
  产物；只删产物、不删索引记录，所以版本清单仍然完整。线上按 N=3 跑了一轮：
  产物 1382 → 1101 个，`/` 空闲 9.9 G → 15 G。
- **回退上游（#3）**：镜像上取不到产物时，客户端会提示并询问是否回退到索引记录里的
  上游地址；`--yes` 供 CI 使用，`-s` / `--json-progress` / 非 tty 一律拒绝，避免
  静默走到未校验的字节。
- **工具克隆漂移（#7）**：`mirror-sync.sh` 第 1 步把服务器上的工具克隆强制对齐到
  `1.0`。`1.0` 落后 `main` 时，服务器一直在跑旧脚本，而症状是「某一步凭空不存在」，
  不报错。发布流程里现在要顺手把 `1.0` 快进。
- **策略持久化（#8）**：`sync-install.sh` 支持 `--keep-versions N`，不带参数重装时
  会先把 crontab 里已有的值读回来，不再把手改过的策略擦成「全留」。

## 三、curl 参数改为具名（#5）与 `--yes` / `--no`（#4）

- 不再接受一整串 curl 参数，改为 `--retry`、`--retry-delay`、`-4/-6`、`--interface`、
  `--resolve`、`--ciphers`、`--tls13-ciphers`，由 `net/curl.py` 统一拼装。
- `--yes` / `--no` 只用长参数并互斥；`-y` 仍接受但不再出现在帮助里。

## 四、把 openssl 收进 `libexec/`（#6）

`install.sh` 算 sha256、`wave selfupdate` 验签都要 `openssl`，而 PATH 上到底是哪一个
不由我们决定（实测一台机器上有 4 个），精简 Linux 可能一个都没有。

现在把静态链接的 openssl 3.5.10 打进 `libexec/`，四平台随 Runtime 发布：安装器与
`wave selfupdate` 优先用它，装不出/取不到时才退回系统工具。`wave doctor` 新增
runtime 检查，`scripts/check_runtime_shas.py` 钉住 `install.sh` 与
`config/runtime.toml` 不许走散。

## 五、repack 签名事故（#9、#10、#11）

`python3` 一敲就 `zsh: killed`，而 `python3 --help` 完全正常。根因有两层：

1. **后缀被 NUL 截断（#9）**：`apply_has_prefix` 用「前缀 + NUL 补齐」保持文件长度，
   于是 `<占位符>/share/terminfo` 这条 C 字符串在前缀处就结束了，ncurses 编译进去的
   默认 terminfo 目录成了空路径 —— 所有 ncurses 消费者退化成哑终端
   （`Cannot read termcap database`），python REPL 丢历史和方向键。
   改为「前缀 + 后缀」整体左移、NUL 补在字符串末尾。
2. **改字节没重签（#10）**：macOS 的签名是**缺页才校验**的，`-h` 在解释器初始化之前
   就退出了，所以只有真正启动 REPL（`import readline` → libedit → libtinfo → terminfo）
   才会第一次摸到坏页，内核当场 `SIGKILL`。

配套加了两道闸：

- **逐文件签名闸门（#11）**：`stage_audit` 对产物里每个 Mach-O 跑
  `codesign --verify --strict`（普通 `--verify` 只看 CodeDirectory 结构，查不出坏页）。
- **线上产物体检**：新增 `scripts/audit_payload_signatures.py`，把发布出去的载荷
  逐个下下来验签，可 `--only` / `--limit` / `--jobs`。

已重打并重发 `ncurses@6.6`（macos-arm64 / macos-amd64），`libtinfo` 里现在是完整的
`/opt/macwave/Shore/ncurses/6.6/share/terminfo`。

## 六、升级

```bash
wave selfupdate
```

## 七、.pkg

同时提供 `Summerwave-0.3.7@2026-12-10T0651Z.pkg`。
