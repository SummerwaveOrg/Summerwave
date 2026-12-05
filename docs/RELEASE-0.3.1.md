# Summerwave 0.3.1

> 2026-12-05 · 0.3.0 的修复版。只动自更新链路，不改变安装布局、包格式或
> `Runtime` 产物。
> 上一版：[0.3.0](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.0%402026-12-05T0715Z)

## 一、带凭据的镜像不再让自更新崩掉

`SUMMERWAVE_RELEASE_DOMAIN` 写成：

```text
https://user:pass@mirror.example.cn/Summerwave/release
```

时，0.2.1 / 0.3.0 的 `selfupdate` 用 `urllib` 下载 `install.sh`，而 `urllib` 不认
`user:pass@`：它把密码当成端口号，抛出：

```text
ValueError: invalid literal for int() with base 10
http.client.InvalidURL: nonnumeric port
```

现在 0.3.1 在 URL 带 userinfo 时改走 `curl`，与安装器/下载器同一套行为。

**注意：已经装好的 0.2.1 / 0.3.0 仍然有旧代码。** 升级到 0.3.1 需要手动执行一次
下面的命令（见第三节），或直接用 `install.sh` 重装。

## 二、自更新能找到 RSA 公钥了

`selfupdate` 验的是 **RSA 分离签名**（`openssl dgst -verify`），不是 GPG。
0.2.1 / 0.3.0 只从 `<安装根>/lib/install.sh` 里找公钥，但安装器不会安装自己，
所以这个文件不存在，报：

```text
Error: no trusted public key; refusing to run an unsigned installer.
```

0.3.1 增加了兜底：

```text
<安装根>/Keys/macwave-rsa.pub.pem
```

这份公钥本来就在安装清单里，和 `Keys/D0E229FB.asc` 一起随安装树下发。

## 三、从 0.2.1 / 0.3.0 升级

旧版本自己找不到公钥，所以第一次升级要显式指一下：

```bash
MACWAVE_RSA_PUB=/opt/macwave/Keys/macwave-rsa.pub.pem wave selfupdate
```

如果 `Keys/macwave-rsa.pub.pem` 不在（0.3.0 的失败安装可能清理过），用安装器：

```bash
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh \
  -o install.sh && /bin/bash install.sh
```

装到 0.3.1 之后，后续自更新不再需要这个环境变量。

## 四、发布签名修正

0.3.0 的 `install.sh.sig` 一开始是 GPG 签名，但 `selfupdate` 用的是 RSA。
现在 Release 与镜像上的 `install.sh.sig` 已替换为 256 字节的 RSA 分离签名，
与 `Keys/macwave-rsa.pub.pem` 匹配。

发布文档 [`RELEASE-PROCESS.md`](./RELEASE-PROCESS.md) 已改成：

```bash
openssl dgst -sha256 -sign "$HOME/MD/密钥/private/macwave-rsa.key" \
    -out dist/install.sh.sig dist/install.sh
```

不再使用 `gpg --detach-sign` 生成 `install.sh.sig`。

## 五、升级

0.3.1 装好之后：

```bash
wave selfupdate
```

不需要额外环境变量。

## 六、.pkg

同时提供：

```text
Summerwave-0.3.1@2026-12-05T0730Z.pkg
```

内容与 0.3.0 的 `.pkg` 相同，只是 CLI 代码更新到 0.3.1。
