# Summerwave 0.3.2

> 2026-12-05 · 0.3.1 的补丁。只改自更新的信任根查找，不改安装布局。
> 上一版：[0.3.1](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.1%402026-12-05T0730Z)

## 一、RSA 公钥随代码走

0.3.1 增加了 `<安装根>/Keys/macwave-rsa.pub.pem` 兜底，但安装器的 prune 仍可能把
这个文件当成“新版本不再提供的旧文件”清掉。清掉之后下一次 `wave selfupdate`
又会报：

```text
Error: no trusted public key
```

0.3.2 把 RSA 公钥直接嵌进 `lib/selfupdate.py`：

```python
# >>> RSA public key (managed by scripts/embed_rsa_pub.py) >>>
RSA_PUBLIC_KEY = """-----BEGIN PUBLIC KEY----- ..."""
# <<< RSA public key <<<
```

验签不再依赖 `lib/install.sh` 或 `Keys/` 是否存在。公钥轮换时跑：

```bash
python3 scripts/embed_rsa_pub.py
```

`install.sh` 与 `selfupdate.py` 两处会一起重嵌。

## 二、升级

已经装好 0.3.1 的机器，如果 `Keys/macwave-rsa.pub.pem` 还在：

```bash
wave selfupdate
```

如果它已经被清掉，第一次升级仍要指一下：

```bash
MACWAVE_RSA_PUB=/Users/<你>/Projects/SummerwaveOrg/Summerwave/Keys/macwave-rsa.pub.pem \
    wave selfupdate
```

装到 0.3.2 之后不再需要这个变量。

## 三、.pkg

同时提供 `Summerwave-0.3.2@2026-12-05T0733Z.pkg`，内容与 0.3.1 的包相同，
只是 CLI 代码更新到 0.3.2。
