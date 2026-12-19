# AGENTS.md

给在此仓库工作的编码代理（Codex、Claude Code、Copilot 等）的项目约定。

`CLAUDE.md` 是指向本文件的符号链接 —— Claude Code 读 `CLAUDE.md`，Codex 读 `AGENTS.md`，两者指向同一份内容，改这里就够，不要分别维护。

## 读什么文件

按照下面的表格，读取`AgentsSkills/`下的对应文件

| 内容 | 读什么文件 |
| --- | --- | 
| 构建/打包发布 | Build.md |
| 网络相关 | Network.md |
| 测试 | Test.md |
| 安全 | Security.md |
| 和用户对话 | Communication.md |
| 代码风格 | Style.md |
| 杂项 | Chore.md |

## 0.1.0 的约定看哪份文件

发布 tag 的形状、自更新为什么没有独立仓库、索引与载荷的布局、产物的形状、安装位置、
域名、构建来源 —— 这些跨仓库的约定**只在** [`docs/CONVENTIONS.md`](./docs/CONVENTIONS.md)
里维护。要改约定，先改那份文件，再改代码；两者不一致时以文档为准。



