# OpenMinis 插件源：离线签发与核验

把 `catalog.py` 与可信的 SDK `plugin.py` 放在同一工具目录，**不要放进发布目录**。需要 POSIX、Python 3.9+（含 ctypes、zlib）和可加载的 OpenSSL 3 `libcrypto.so.3`（macOS 为 `libcrypto.3.dylib`）。无需 openssl 命令、pip 或网络。

## 先自测

```sh
python3 -IB catalog.py test
```

自测只在系统临时目录下使用一次性 Ed25519 测试密钥和样例包，不读取用户密钥。临时目录在正常结束或异常退出时由上下文管理器清理；请确保临时目录可信、位于发布目录外。`PASS` 表示签发、验签、重复生成、边界与负例符合预期。测试密钥不能用于发布。

## 签发和验证

准备一个独占、可信、本地的暂存目录，操作期间不要并发修改。仅放入 SDK 打包的 `id-version.minisplugin`，例如 `demo.hello-1.0.0.minisplugin`。同 ID 只能保留一个版本，最多 100 个。已有 `catalog.json` 须为可解析的签名信封；不要放其他文件、隐藏文件、子目录、链接或密钥。路径不能含 `..` 或符号链接，使用真实绝对路径。

以下路径仅作示例，请替换为自己的路径。`--key` 只接受发布目录外已有的本地 Ed25519 私钥文件：未加密 PKCS#8 PEM（RFC 8410，版本 0，无属性，32 字节种子），不超过 4096 字节，归当前用户所有，权限建议 0600 或 0400。不要把密钥内容粘入命令、上传、提交、打包或写进日志。工具不会创建发布密钥、修改私钥或输出私钥。

```sh
set -eu
DIST=/absolute/path/to/dist
KEY=/absolute/private/path/ed25519.pem
PUB=$(python3 -IB catalog.py public-key "$DIST" --key "$KEY")
printf '%s\n' "$PUB"
python3 -IB catalog.py build "$DIST" --key "$KEY"
python3 -IB catalog.py verify "$DIST" --public-key "$PUB"
```

`public-key` 也要求指定发布目录，以检查密钥位置；仅输出原始 32 字节公钥的标准 Base64，不是 PEM 或完整 DER。`build` 按 ID 排序，签后自验，在同目录原子替换 `catalog.json`。旧信封的可解析性检查不等于验签；如需确认旧版本，请先 `verify`。任何命令非零退出都应停止发布。独立核验者只需 `verify` 和从可信渠道事先核对的公钥，不需要私钥。

## 与 iOS 对接

- `catalog.json` 是 UTF-8 JSON 对象，只有 `payload` 和 `signature`。前者为条目数组 UTF-8 JSON 字节的标准 Base64；后者为 Ed25519 签这段**解码后的原始字节**得到的 64 字节签名的标准 Base64。不要签 Base64 文本、摘要或重新序列化后的数组。
- 条目只有 `id`、`name`、`version`、`sha256`。摘要为整个包文件的 SHA-256 小写十六进制。完整信封及每个包各不超过 262144 字节。验证时先验签，再比对本地完整包集合、摘要和 SDK `plugin.read(Path)` 校验后的清单身份。不会从 JSON 拼接任意路径，不运行插件脚本。
- 逐个发布已验证的包和 `catalog.json`，不要整体上传工作区。建议包先上线、目录最后切换。输出文件可能仅所有者可读，请在部署时单独设置公开文件的读取权限。保证 HTTPS 同目录直接返回 200，不重定向、不改写包字节。在 iOS 填完整 URL（如 `https://example.org/plugins/catalog.json`，不含凭证、查询或片段）和独立确认的公钥。
- `E_SIGNATURE` 查公钥和签名载荷；`E_DIGEST` 查包字节；`E_PACKAGE_SET` 查缺包或多包；`E_IDENTITY` 查文件名、名称与版本；`E_KEY_LOCATION`、`E_KEY_MODE`、`E_KEY_IN_PACKAGE` 需先排除密钥泄露风险。检测常见 PEM 标记及 Ed25519 PKCS#8 前缀只是防误操作，不替代内容审查。签名不保证插件可信，也不防止重放旧的有效目录。
