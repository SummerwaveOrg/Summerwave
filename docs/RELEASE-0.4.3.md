# Summerwave 0.4.3

> 2026-12-26 · 已安装的包装一次会先问要不要重装；`--raw` 全命令去掉水波标记（含 `wave -V --raw`）；`--prefix` 与 `--raw` 任意顺序；`--test` 跳过 git clone 检查；`SUMMERWAVE_TEST_ROOT` 作为 `SUMMERWAVE_TEST` 的别名；checkout 里多了生成好的 `lib/wave`；Linux 上 `wave selfupdate` 不再要密码；测试搬到 `test/` 并分组、多了 `test/run.zsh` 与安全测试。
> 上一版：[0.4.2](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.4.2%402026-12-24T0828Z)

## What's Changed

* `wave install <pkg>` now asks before reinstalling a package that is already
  installed (and when the given version exists too). `-y` / `--yes` proceeds,
  `--no` declines, `-s` / `--json-progress` / no terminal keep the previous
  behaviour; `wave reinstall` skips the prompt — (no issue)
* `--raw` strips the wave mark on every command, not only `install`; `wave -V --raw`
  and `wave version --raw` print a bare `Summerwave <version>` — (no issue)
* `wave --prefix` accepts `--raw` in any position (`wave --prefix --raw`,
  `wave prefix --raw`, `wave --raw --prefix`, `wave --raw prefix`) — (no issue)
* Add `--test`: a development switch that treats `configerror`'s git-clone check
  as passed; it is stripped before dispatch and never reaches a command's own
  flag whitelist — (no issue)
* `SUMMERWAVE_TEST_ROOT` is accepted as an alias of `SUMMERWAVE_TEST` (for all
  three prefixes, `_TEST` first); `install.sh` / `uninstall.sh` resolve the same
  pair — (no issue)
* Add a generated `lib/wave` launcher to the checkout (rendered from `install.sh`
  by `scripts/build_wave_launcher.py`, `--check` in `shellenv_test.bash`) — (no issue)
* Linux: `wave selfupdate` no longer asks for a password — the shared account /
  home setup runs on a fresh install only, and the shared-home paths resolve
  under `SYS_ROOT` — (no issue)
* Build: ELF `DT_RUNPATH` relocation at pack time (`scripts/relocate_rpath.py`)
  and `conda_closure --os linux` (linux-64 / linux-aarch64 subdirs, skips conda
  metapackages), so Linux payloads find deps in `Shore/<dep>/<version>/lib` — (no issue)
* `prepare_bottle.py`: scrub leftover conda placeholders of other lengths
  (openssl 4.1.1), and restore the executable bit on bare single-file payloads — (no issue)
* `apply_rebuilt_records.py`: a `bin/<name>` relative symlink counts as a tree
  payload; `stage_audit.py`: resolve symlinked directories when checking
  dangling links — (no issue)
* `envfile`: an explicit `XDG_CONFIG_HOME` is mapped inside the test root on Linux — (no issue)
* Tests: the whole suite moved to `test/` and grouped (`cli`, `config`, `index`,
  `install`, `meta`, `net`, `release`, `security`), shell tests renamed
  `*_test.bash`, all rewritten to `test/CONTRACT.md` (English, no emoji/colours,
  `===CONTENT===` log blocks, `PASS:`/`FAIL:` lines); new `test/run.zsh` runner
  (selectors, `--ci`, per-script timeout, logs); new `test/security/` covering
  GPG and RSA key correct / missing / wrong and signature type confusion — (no issue)
* CI: drop the Python 3.15 matrix line, fix SC2337 pipefail races across the
  suite, GNU `stat` order, threaded fake server, `git`'s pcre2 dep in
  min-os-smoke; docs (`AGENTS.md` testing section, `CI-AND-PITFALLS.md`,
  `ADD-PACKAGE-CHECKLIST.md`) refreshed — (no issue)

**Full Changelog**: https://github.com/SummerwaveOrg/Summerwave/compare/v0.4.2%402026-12-24T0828Z...v0.4.3%402026-12-26T0914Z

---

# 中文说明

## 一、已安装的包再装一次会先问

`wave install <包>` 发现这个包（或你点名的那个版本）已经装过时，会先问一句要不要重装。
`-y` / `--yes` 直接继续，`--no` 拒绝，`-s` / `--json-progress` / 没有终端时保持原来的
默认行为（照常重装）；`wave reinstall` 不问。

## 二、`--raw` 全命令去标记，`wave -V --raw` 只打版本

- `--raw` 的输出不再带水波标记——不只是 `install`，`info` / `mirror` / `prefix` /
  `list` / `linkquery` / `doctor` / `status` / `version` 连报错路径也走同一层包装。
- `wave -V --raw` 与 `wave version --raw` 输出一行 `Summerwave <版本>`，方便脚本直接取。
- `wave --prefix` 与 `--raw` 任意顺序都认：`wave --prefix --raw`、`wave prefix --raw`、
  `wave --raw --prefix`、`wave --raw prefix` 结果一样。

## 三、`--test` 与 `SUMMERWAVE_TEST_ROOT`

- `--test` 是开发/测试开关：`configerror` 在仓库里检查 git clone 状态时按「通过」处理；
  它在下发命令前被摘掉，不会和各命令自己的旗标白名单打架。
- `SUMMERWAVE_TEST_ROOT` 现在和 `SUMMERWAVE_TEST` 等价（三个前缀都认，同一前缀里
  `_TEST` 优先）；`install.sh` / `uninstall.sh` 按同一个顺序取值。

## 四、checkout 里可以直接跑 `lib/wave`

安装树里的 `wave` 其实是 shell 启动器 `lib/wave`（不是 `lib/wave.py`），以前 checkout
里没有它。现在由 `scripts/build_wave_launcher.py` 从 `install.sh` 的模板渲染一份并入库，
`--check` 在 `shellenv_test.bash` 里比对（它不进发版清单，安装树里那份仍由安装器生成）。

## 五、Linux：`wave selfupdate` 不再要密码

升级时不再重跑共享账户/家目录的准备（账户与 `chmod 755 /home/linuxwave` 首次安装时
就做完了），「家目录不可写就得提权」这条也只对首次安装生效；共享家目录的两处查找改到
`$SYS_ROOT` 下，测试根里不再去看真机的 `/home/linuxwave`。

## 六、构建侧

- `relocate_rpath.py` 现在也会改 ELF：把每个非系统 `DT_NEEDED` 解析到 `Shore/<依赖>/<版本>/lib`
  并写进 `DT_RUNPATH`（`$ORIGIN/…`）；`conda_closure` 增加 `--os linux`（linux-64 /
  linux-aarch64 子目录，跳过 conda 元包）。
- `prepare_bottle.py`：清掉长度不同的 conda 占位符残留（openssl 4.1.1 的 libcrypto 会带上），
  并给裸单文件产物补上执行位（`oh-my-posh` 的 `posh-darwin-arm64` 这类）。
- `apply_rebuilt_records.py`：`bin/<名>` 是相对符号链接时也算树产物；`stage_audit.py`
  检查悬空链接时会把「路径前缀本身是符号链接」的情况解开。
- `envfile`：Linux 上显式设置的 `XDG_CONFIG_HOME` 也映射进测试根，测试根才真的隔离。

## 七、测试

- 测试脚本全部搬到 `test/`，按被测组件分组：`cli/` `config/` `index/` `install/`
  `meta/` `net/` `release/` `security/`；shell 测试统一 `.bash`（zsh 的 `test_wave_version.zsh` 保留）。
- 全部改写成 `test/CONTRACT.md` 的格式：英文输出、无 emoji 无颜色、`set -eEuo pipefail`
  后接 `set -x`、日志写到 `$TEST_DIR/results/<名>.log`、`===CONTENT===` 分块、`PASS:`/`FAIL:` 行。
- 新增 `test/run.zsh`：人工与 CI 共用的入口，按路径/名字/组/glob 挑脚本，`--ci` 跑全部、
  超时、保留日志并打 GitHub 注解；用法见 `AGENTS.md`「测试怎么跑」。
- 新增 `test/security/`：`gpg_test.bash`（`net/signature.py`）与 `rsa_test.bash`
  （`lib/selfupdate.py`），覆盖密钥正确/缺失/错误、签名缺失/不匹配、指纹白名单、锚点，
  以及签名类型混淆（RSA 签名/公钥交给 GPG 验签、GPG 签名/公钥交给 RSA 验签一律不通过）。

## 八、CI

- 去掉 Python 3.15 那条矩阵线（自带解释器固定 3.14.9，wave 不在 3.15 上跑）。
- 修掉 shellcheck 0.12 新增的 SC2337（pipefail 下 `... | grep -q` 的竞态），全仓 56 处。
- GNU `stat` 顺序（Linux `stat -f` 会先打一串文件系统信息）、`fallback_test` 的假服务端
  改线程版并按 HTTP 200 探活、min-os-smoke 补抓 `git` 依赖的 `pcre2`。
- 文档：`AGENTS.md` 加「测试怎么跑」、`docs/CI-AND-PITFALLS.md` 记录 3.15 的来龙去脉、
  `docs/ADD-PACKAGE-CHECKLIST.md` 按现在的 SeaLane 布局重写。

## 九、升级

```bash
wave selfupdate
```
