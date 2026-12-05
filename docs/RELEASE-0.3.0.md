# Summerwave 0.3.0

> 2026-12-05 · 0.2.1 之后的第一个功能版。安装布局不变，新增网络策略旗标与内置
> curl，并把内置产物搬进独立的 `Runtime` 仓库。
> 上一版：[0.2.1](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.2.1%402026-12-04T0205Z)

## 一、可以指定 HTTP 版本、协议和 TLS 版本了

`requests` 只会 HTTP/1.1，也表达不了协议白名单。需要这些能力时，安装/升级/重装
现在可以显式切到自带 curl：

```bash
wave install jq --http-version 2
wave install jq --proto '=https'
wave install jq --proto-redir '=https' --proto-default https
wave install jq --tls-version 1.2 --tls-max 1.3
```

支持的旗标：

| 旗标 | 作用 |
| --- | --- |
| `--http-version auto\|1.0\|1.1\|2\|2-prior` | 强制 HTTP 版本；除 `auto` / `1.1` 外都走 curl |
| `--proto <list>` | curl 风格的协议白名单，例如 `=https`、`-all,+https` |
| `--proto-redir <list>` | 重定向后重新应用的协议白名单 |
| `--proto-default <scheme>` | URL 没写协议时使用哪个协议 |
| `--tls-version <1.0\|1.1\|1.2\|1.3>` | 最低 TLS 版本 |
| `--tls-max <1.0\|1.1\|1.2\|1.3>` | 最高 TLS 版本 |

`auto` 与 `1.1` 仍然走 `requests`；其余组合走 `<安装根>/sbin/curl`。值既支持
`--flag value`，也支持 `--flag=value`；值可以以 `-` 或 `=` 开头。

## 二、内置 curl（独立 Runtime 仓库）

自带 curl 是静态链接的单文件，OpenSSL 与 nghttp2 都编在里面，运行时不需要额外的
`lib/` 或头文件：

```text
/opt/macwave/sbin/curl              # macOS
/home/linuxwave/.linuxwave/sbin/curl # Linux
```

四个平台都已构建：`macos-arm64`、`macos-amd64`、`linux-amd64`、`linux-arm64`。

它不再放在 Bottle，而是发在独立仓库：

```text
https://github.com/SummerwaveOrg/Runtime/releases/download/curl-8.23.0/
```

镜像对应路径：

```text
https://mirror.repohub.top/Summerwave/runtime/curl-8.23.0/
```

新增环境变量：

```bash
export SUMMERWAVE_RUNTIME_DOMAIN=https://mirror.example.cn/Summerwave/runtime
```

`wave mirror set --all <站点根>` 现在会一次写七条地址（多了 `runtime`）。
`wave mirror` 也会列出它来自环境变量、配置文件还是内置默认值。

没有自带 curl 的平台/安装不会阻断普通包安装，只会在显式使用上面那些旗标时给出
明确错误。

## 三、拼错取值旗标不再把值当成包名

以前：

```bash
wave install jq --limit-rte 10k
```

会把 `10k` 当成第二个包，并对两个包各报一次同样的错。现在先校验旗标，再拆包名：

```text
🌊 Error: illegal option --limit-rte for `wave install`
🌊           you ran: wave install jq
🌊 Next      Did you mean --limit-rate?
🌊           wave install jq --limit-rate 10k
```

## 四、pyenv

新增 `pyenv@2.8.15`（macOS + Linux，四个平台）。`wave install pyenv` 之后：

- `pyenv` 会扫描 `Shore/*/*/bin/python3`，把 Summerwave 装的 Python 自动注册为
  `summerwave-<包名>-<版本>`；
- 新安装的 Python 下次调用 `pyenv` 时自动出现，不需要手动 `pyenv install`；
- `PYENV_ROOT` 默认是 `<安装根>/var/pyenv`，多用户共享；没有写权限时回落到
  `~/.pyenv`。

## 五、升级

```bash
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh \
  -o install.sh && /bin/bash install.sh
```

装好的 0.2.x 也可以直接 `wave selfupdate`。

## 六、一个双击就装好的 .pkg（可选）

**`Summerwave-0.3.0@2026-12-05T0715Z.pkg`** —— 双击、下一步、装完。里面是
Summerwave 0.3.0 加 Summerwave UI 0.2.0（universal，Apple Silicon 与 Intel 通用）。

- 全程离线：代码树、两份 macOS 自带 Python、两份 macOS 自带 curl、Python
  依赖的轮子都在包里；
- 装完 `/opt/macwave/bin` 与 `/opt/macwave/lib` 通过 `/etc/paths.d/summerwave`
  进 PATH，新开终端即可；
- 未签名（没有 Developer ID），第一次打开请右键 →「打开」。

打包步骤写在 [`RELEASE-PROCESS.md`](./RELEASE-PROCESS.md)。

## 已知限制

- `wave selfupdate` 暂不接受 `--http-version` / `--proto*` / `--tls-*`；这些旗标
  只作用于软件包下载（install / upgrade / reinstall），自更新会明确拒绝而不是静默忽略。
- 自带 curl 没有 HTTP/3（未链接 ngtcp2/nghttp3），`--http-version` 只提供
  `auto` / `1.0` / `1.1` / `2` / `2-prior`。
