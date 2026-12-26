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

## 测试怎么跑

测试规则（隔离要求、CI 旁路、locale 等）在 [`AgentsSkills/Test.md`](./AgentsSkills/Test.md)；
脚本在 `test/<group>/`（`cli config index install meta net release`），格式契约见
`test/CONTRACT.md`。入口是 `test/run.zsh`（人工与 CI 共用）。

### 用 `test/run.zsh`（推荐）

```sh
test/run.zsh cli/doctor          # 精确：路径、扩展名与 _test 都可省
test/run.zsh doctor              # 名字唯一子串（匹配多个会报歧义并列出候选）
test/run.zsh cli      cli/       # 整组
test/run.zsh 'install/*multi*'   # glob（zsh 的 ** 可用：'**/multi*'）
test/run.zsh all                 # 全部 72 条
test/run.zsh -l all              # 只列不跑
test/run.zsh --ci                # CI 模式：不选就是 all、超时 420s、日志保留、GitHub 注解
test/run.zsh -v -t 60 --env ZZ=1 cli/flags
test/run.zsh install/random -- --dry-run --infosource ../SeaLane   # -- 之后透传给脚本
```

- 发现规则：`test/**/(*_test|test_*).(bash|zsh|py)`（辅助脚本如
  `test/cli/clean_up_test_env.zsh` 不算）。
- 解释器：`.bash → /bin/bash`（**不是裸 `bash`**，macOS 自带是 3.2，CI 与
  `scripts/shell_lint.sh` 都按它验）、`.zsh → zsh`、`.py → $PYTHON`。
- 其他选项：`-x/--stop` 遇错即停、`-L/--logs DIR`（默认 `/tmp/sw_run/<时间戳>`，
  `--ci` 下为 `${RUNNER_TEMP:-/tmp/sw_run}/ci`）、`--keep` 全绿也留日志、
  `--no-skip` 在 Linux 上强跑 macOS 专属用例、`-p/--python PATH`。
  退出码 0 全过 / 1 有失败 / 2 用法或选择器错误。
- 每个脚本的 stdout+stderr 落在 `$logs_dir/<脚本 basename>.log`，失败时打末 40 行；
  脚本自己另外还会写 `/tmp/sw_<name>/results/<name>.log`（CONTRACT 约定）。

### 直接单独调用某个脚本

```sh
/bin/bash test/cli/doctor_test.bash                                 # .bash：固定用 /bin/bash
zsh test/cli/test_wave_version.zsh                                  # .zsh
python3 test/install/random_test.py --infosource ../SeaLane --dry-run
PYTHON=/path/to/python3 /bin/bash test/config/errorcode_test.bash   # 换成带 requests/packaging/rich 的解释器
```

- 每个脚本自己建 `/tmp/sw_<name>` 沙箱，**不要**在外面 `export MACWAVE_TEST`
  （会盖掉脚本自己的隔离，见 `AgentsSkills/Test.md`）。
- 需要参数 / 特殊条件的：
  - `test/install/deps_test.bash [--infosource <SeaLane 检出>] [pkg@version bin_name ...]`：
    真装真卸，要联网；不给参数时扫 infosource 里所有声明了 `deps:` 的包。Perl 脚本的
    shebang 钉死生产前缀的包（如 autoconf）在测试根下会记 SKIP。
  - `test/install/random_test.py [--infosource DIR] [--time-budget MIN] [--packages a,b]
    [--seed N] [--dry-run] [--log-file FILE]`：随机化端到端。
  - `test/install/format_test.bash`：要联网（真索引 + 真产物），探不通索引会自行跳过。
  - `test/meta/depsync_test.bash`、`test/meta/markdown_test.bash`、`test/meta/docs_test.bash`：
    纯离线秒级，改依赖清单或文档后先跑这三条。
  - `test/security/gpg_test.bash`、`test/security/rsa_test.bash`：纯离线，钥匙现生成；
    改 `Keys/`、`net/signature.py`、`lib/selfupdate.py` 或 `scripts/embed_rsa_pub.py` 后必跑。
    没有 gpg / gpg-agent 时 GPG 那条的钥匙相关断言记 SKIP（缺失/无 gpg 的仍会跑）。
- macOS 专属 4 条（Linux 上别在 CI 跑；`run.zsh --no-skip` 可强跑）：
  `test/install/sandbox_test.bash`、`test/release/prepare_bottle_test.bash`、
  `test/release/relocate_test.bash`、`test/net/tls_test.bash`。
- 输出约定：无颜色无 emoji、英文、`PASS:`/`FAIL:` 行，退出码 0 = 全过。

### 全部脚本清单（按组）

- `test/cli/`：`commands_test.bash` `consent_test.bash` `doctor_test.bash` `flags_test.bash`
  `info_format_test.bash` `json_progress_test.bash` `latest_test.bash` `list_format_test.bash`
  `message_test.bash` `mirror_test.bash` `prefix_test.bash` `raw_test.bash` `shellenv_test.bash`
  `status_test.bash` `suggest_test.bash` `test_wave_version.zsh` `uilang_test.bash`
  `version_test.bash` `versioncompare_test.bash`
- `test/config/`：`configpath_test.bash` `envcompat_test.bash` `envfile_test.bash`
  `errorcode_test.bash`
- `test/index/`：`bottle_coverage_test.bash` `build_catalog_test.bash` `catalog_test.bash`
  `fill_missing_artifacts_test.bash` `migrate_index_layout_test.bash` `minos_test.bash`
  `prune_test.bash` `release_candidate_test.bash` `taginfo_test.bash` `versions_index_test.bash`
- `test/install/`：`alias_test.bash` `binary_payload_test.bash` `channel_test.bash`
  `deps_not_packages_test.bash` `deps_test.bash` `downloads_test.bash` `fallback_test.bash`
  `format_test.bash` `install_flags_test.bash` `install_privilege_test.bash` `link_test.bash`
  `linksafety_test.bash` `lock_test.bash` `multi_install_test.bash` `multi_uninstall_test.bash`
  `random_test.py` `resume_test.bash` `sandbox_test.bash` `selfupdate_test.bash`
  `tree_reinstall_test.bash` `unarchive_test.bash` `uninstall_gate_test.bash` `upgrade_test.bash`
- `test/meta/`：`depsync_test.bash` `docs_test.bash` `markdown_test.bash` `structure_test.bash`
- `test/security/`：`gpg_test.bash`（OpenPGP，`net/signature.py`：钥匙正确/缺失/错误、签名缺失/不匹配、指纹白名单）
  `rsa_test.bash`（RSA，`lib/selfupdate.py`：钥匙正确/缺失/错误、签名缺失/不匹配、锚点）
- `test/net/`：`domains_test.bash` `net_policy_test.bash` `network_flags_test.bash`
  `openssl_cli_test.bash` `tls_test.bash`
- `test/release/`：`apply_rebuilt_test.bash` `build_installer_test.bash` `prepare_bottle_test.bash`
  `relocate_test.bash` `signature_test.bash` `stage_audit_test.bash` `update_commands_test.bash`

辅助脚本（不是测试、不会被 `run.zsh` 选中）：`test/run.zsh`、`test/cli/clean_up_test_env.zsh`。



