# Summerwave 0.3.3

> 2026-12-05 · 0.3.2 的布局与权限更新。自带 `curl` 从 `sbin/` 移到 `libexec/`，
> `sbin/` 专门放必须用 root 执行的命令。
> 上一版：[0.3.2](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.2%402026-12-05T0733Z)

## 一、`bin/`、`sbin/`、`libexec/` 分开

PATH 现在只有两个目录：

```text
/opt/macwave/bin       普通命令的裸名链接；bin/wave -> ../lib/wave
/opt/macwave/sbin      需要 root 的命令
```

- 自带 `curl` 改放到 `/opt/macwave/libexec/curl`。它不再是用户命令，也不进 PATH；
  `wave` 需要协议控制、TLS 选项或离线传输时按绝对路径调用它。
- `lib/` 不再进 PATH。`wave` 通过 `bin/wave` 进入 PATH，启动器会解析软链接并找到
  `lib/wave.py`。
- `wave shellenv` 输出 `PATH="<base>/bin:<base>/sbin:$PATH"`。

## 二、必须 sudo 的包真正只有 root 能装、能跑

SeaLane 里标了 `sudo: "true"` 的包（目前是 `checkra1n`，以及 Linux 版 `palera1n`）：

- 必须用 root 安装：

  ```bash
  sudo /opt/macwave/bin/wave install checkra1n
  ```

  非 root 会在下载前被拒绝，避免包目录归安装者所有、`0700` 拦不住他本人。
- 命令链接建在 `sbin/`，目标二进制设为 `0700 root:wheel`；整树包则把包内的
  `bin/` 设为 `0700 root:wheel`。
- 卸载、重新链接同样需要 root。
- `sbin/` 目录本身保持 `0755 root:wheel`，这样 `command -v` 与 `sudo` 的 PATH
  查找都正常；它不自动提权，执行时仍然要写 `sudo`。

普通用户直接执行会得到 `Permission denied`；正确写法：

```bash
sudo /opt/macwave/sbin/checkra1n --help
```

## 三、Apple 第三方依赖策略

从这一版起，发布构建默认使用 `--strict-system-libs`：仍然链 Apple 系统 ABI，
但不再链 Apple 自带的第三方库（`libxml2`、`libcurl`、`libz`、`libexpat` 等），
而是改用 SeaLane 里对应包的版本。构建侧新增 `libexpat` 映射与审计规则；
普通安装不需要额外操作。

## 四、升级

已经装好 0.3.2 的机器：

```bash
wave selfupdate
```

升级完成后会创建 `bin/wave`、`libexec/` 与新的 `sbin/` 布局。确认：

```bash
command -v wave                 # 应指向 /opt/macwave/bin/wave
sudo /opt/macwave/sbin/checkra1n --help
```

如果当前 shell 的 PATH 还是旧布局，重开终端或重新执行：

```bash
eval "$(wave shellenv)"
```

## 五、.pkg

同时提供 `Summerwave-0.3.3@2026-12-05T1404Z.pkg`，CLI 与安装布局与本次发布一致。
