## 其它约定

细节在 [`.cursor/rules/style.mdc`](../.cursor/rules/style.mdc)，要点：

- Python 文件头：`#!/usr/bin/env python3` → 空行 → `# 文件名` → 空行 → 代码
- 注释与文档用中文；终端文案用英文（终端可能没有中文 locale）
- 终端输出以 `🌊` 开头；但 `-sS` 的输出例外，一律不带 `🌊`（脚本要读它）
- 报错必须给出下一步；地址进输出前必须打码
- 测试：见「测试」一节 —— 会改动系统的测试必须先设 `MACWAVE_TEST`
- 推送：见「推送」一节 —— 没有实质内容不要单独推，CircleCI 额度有限
- 发布：每个 Release 必须附该 tag 下**全部**源码（`.py` / `.sh` 扁平）+ 2 个源码树归档，
  2026-12-01 起再加 `SHA256SUMS` 与 `SHA256SUMS.asc` 两份签名，
  `资产数 = 文件数 + 4`；缺了等于这版没发完，当场补。脚本与判据见
  [`docs/RELEASE-CHECKLIST.md`](../docs/RELEASE-CHECKLIST.md) 第 7 步
- 密钥：私钥一律不进仓库、不进 CI、不进 Actions secret。签名只在本机做，CI 只负责验
- 用户协议：正文在 `Pages` 仓库的 `agreement/*.md`，官网 `https://summerwave.org/#agreement`
  那节的落款日期就是协议标识。改协议要**同时**改官网正文与 `lib/selfupdate.py` 的
  `AGREEMENT_URL` 指向的那一节。
  **0.1.0 起没有协议闸门**：没有 `AGREEMENT.json`、没有「已同意过」这种状态、没有
  `AGREEMENT_INTRODUCED_IN` 这类版本判定。全新安装时 `install.sh` 问一次
  「Have you read and agreed …?」，按下 y 就是同意；`wave selfupdate` 只打印一句协议
  地址。理由写在 `lib/selfupdate.py`：把同意写进磁盘读回来，只是给自己制造一个
  「记录过期了要不要再问」的问题。
- 许可证：**Apache License 2.0**（`LICENSE` + `NOTICE`，随 `info/` 一起下发到安装树）。
  README 的中英两份、`NOTICE`、这里必须说同一件事 —— 三处各写一句不同口径，
  用户按哪份理解都算数，那才是真麻烦。
- beta：`latest.toml` 永不写 beta；装 beta 只能带
  `MACWAVE_VERSION=<版本> MACWAVE_BRANCH=<分支>` 跑对应 tag 的 `install.sh`
  （不带变量装到的是正式版）；beta 上 `wave selfupdate` 一律拒绝，回稳定线也是重装

发布流程见 [`docs/RELEASE-CHECKLIST.md`](../docs/RELEASE-CHECKLIST.md)，
加软件包见 [`docs/ADD-PACKAGE-CHECKLIST.md`](../docs/ADD-PACKAGE-CHECKLIST.md)。

**发版前第一件事永远是快进 `main`**（`git switch main && git merge --ff-only <版本分支>`）：
tag 打在版本分支上、别人 clone 到的是 `main`，两者不同提交就等于同一版本有两份代码。
版本分支指的是**已发布线** `0.1`；从 `1.0` 发版时要先把 `1.0` 合进 `0.1`（或让 `0.1`
直接快进到 `1.0` 的那个发布提交），再快进 `main` —— 顺序反了就会出现
「`main` 上是未发布的代码」。见 RELEASE-CHECKLIST 第 3.5 步。
