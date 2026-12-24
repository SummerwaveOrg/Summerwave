# Summerwave 0.4.1

> 2026-12-24 · 镜像缺少软件包时可改试官方源；`--help-all` 收纳高级网络旗标；`wave manual` 跟随语言；`-x` 是 `--proxy` 的短写法；无法识别的平台明确报错；shell 启动器直接回答 `-V`。
> 上一版：[0.4.0](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.4.0%402026-12-19T0810Z)

## What's Changed

* When a mirror is configured but does not carry the requested package, `wave`
  now asks `Try the official source instead? [Y/n]` and, on yes, switches that
  install to the official addresses (index, bottle, deps) until the package is
  done; `--yes` / `--no`, `-s`, `--json-progress` and non-interactive runs follow
  the existing prompt rules — (no issue)
* Move advanced network flags (`--http-version`, `--proto*`, `--tls-version`,
  `--tls-max`, `--retry*`, `-4/-6`, `--interface`, `--resolve`, `--ciphers`,
  `--tls13-ciphers`) behind `--help-all`; `-h` / `--help` now points to it at
  the bottom (`wave help -a`, `wave help -all`, `wave help-all` and
  `wave <cmd> --help-all` are accepted too) — (no issue)
* `wave manual` now picks Chinese / English the same way `wave -h` and
  `wave help` do (locale detection, `--zh` / `--en` force it) — (no issue)
* Add `-x` as a short spelling of `--proxy`, including the inline
  `-x=URL` / `-vx=URL` forms — (no issue)
* Fail clearly on unknown platforms instead of guessing an install root
  (`wave` exits 2, `install.sh` / `uninstall.sh` exit 2) — (no issue)
* The shell launcher answers `-V` / `--version` by reading the state file,
  without starting Python — (no issue)
* Tests for the new prompts, help output, manual language, proxy short flag and
  shell launcher; docs and man/info pages regenerated — (no issue)

**Full Changelog**: https://github.com/SummerwaveOrg/Summerwave/compare/v0.4.0%402026-12-19T0810Z...v0.4.1%402026-12-24T0619Z

---

# 中文说明

## 一、镜像里没有这个软件包时，询问是否改试官方源

配置了镜像、但镜像索引里没有用户要的包时（列版本 404 且名字不在镜像清单里，或
`@common` / 版本记录 404），`wave install` / `wave upgrade` 会问：

```
🌊 Warning: <pkg> is not on the mirror.
🌊          Try the official source instead? [Y/n]
```

- 回车 / `y`：本次安装的索引、产物与依赖临时改走内置官方地址，官方产物照常校验
  sha256；一个装完就恢复，多包安装与逐包升级不会把下一个包也带去官方源。
- `n` / `no`：保持镜像，按原来的「索引里没有这个包」报错。
- `--yes` 事先同意、`--no` 事先拒绝；`-s`、`--json-progress` 与读不到答复（重定向
  stdin 得到 EOF）按拒绝处理。本来就在用官方源时不会询问。

## 二、`--help-all`：高级网络旗标不再挤在 `-h` 里

- `-h` / `--help` 不再展开 `--http-version`、`--proto*`、`--tls-version`、
  `--tls-max`、`--retry*`、`-4/-6`、`--interface`、`--resolve`、`--ciphers`、
  `--tls13-ciphers`，底部提示 `wave --help-all`。
- 完整列表用 `--help-all` 查看；`wave help -a`、`wave help -all`、`wave help --all`、
  `wave help-all` 以及 `wave <command> --help-all` 都等价。
- `wave manual` 与 man/info 手册仍然列全量旗标。

## 三、`wave manual` 跟随语言

`wave manual` 与 `wave -h` / `wave help` 用同一套规则选择中文或英文：`--zh` / `--en`
强制，否则按 locale / 系统首选语言探测；`wave manual --zh` 的旧用法不变。

## 四、其它更新

- `--proxy` 增加短写法 `-x`（`-x http://127.0.0.1:8080`，也支持 `-x=URL` 与
  `-vx=URL` 这种内联写法；紧贴的 `-xURL` 仍然拒绝）。
- 认不出平台时不再猜安装根：`wave` 打印诊断并以 2 退出，`install.sh` /
  `uninstall.sh` 同样直接报错退出 2。
- shell 启动器直接读取 `<prefix>/var/config.sh` 回答 `-V` / `--version`，不启动
  Python（输出与 `wave -V` 一致）。

## 五、升级

```bash
wave selfupdate
```
