# curl 8.23.0（自带下载器）

- 上游：<https://curl.se/>（源码来自 curl 8.23.0 release）
- HTTP/2：nghttp2 1.71.0，静态链接
- TLS：OpenSSL 3.5.10，静态链接（macOS 上不再依赖 Homebrew 的 dylib）
- 部署地板：macOS arm64 15.0
- 许可：curl（MIT 风格）+ OpenSSL（Apache-2.0）+ nghttp2（MIT）

## 为什么单独打一份

- 位置固定 `<prefix>/sbin/curl`，不链接 `Shore/`：`wave uninstall` 不会把下载能力删掉；
- 和用户的 curl 隔离：PATH 上的 curl 被换掉、被 alias、版本太老都不影响 wave；
- HTTP/2 / `--proto` / `--tls-version` 需要一份行为确定的 curl。

## 安全

- curl 是网络攻击面较大的组件，升级流程必须把它当作普通包看待：有新 CVE 就重打并
  更新安装器里的 sha256。
- 自带 curl 用 OpenSSL，不读 macOS Keychain；`net/curl.py` 在没有
  `SUMMERWAVE_CACERT` 时会给它 `--cacert <certifi>`。企业根证书继续走
  `SUMMERWAVE_CACERT`。

## 产物

`build/ports/out/curl@8.23.0.<os>-<arch>`，上传到 `SummerwaveOrg/Runtime` 的
`curl-8.23.0` release，安装器通过 `SUMMERWAVE_RUNTIME_DOMAIN` 下载到
`<prefix>/sbin/curl`。四个平台都已构建：`macos-arm64`、`macos-amd64`、
`linux-amd64`、`linux-arm64`。

## 没有 HTTP/3

产物没链 ngtcp2/nghttp3，`--http-version` 只提供 `auto` / `1.0` / `1.1` /
`2` / `2-prior`；`3` 不在可选项里，避免收下参数再报一句 curl 的
"option --http3 ... does not support"。
