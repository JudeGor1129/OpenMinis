# Secure Release Handoff（iOS 15）

## 交付范围

目标工作树：`/var/minis/workspace/10-minis/minis-116-all-missing-20261214`。

本次提供可直接集成的受限 Release 实现，不是上游全部 Handoff 功能的完整移植：

- 支持用户明确选择 `GLOBAL.md` 与合法日期命名的 `YYYY-MM-DD.md`；最多 64 项、单项 1 MiB、总明文 16 MiB、归档 24 MiB。
- 支持加密导出、导入前验证、逐项冲突审批、持久化撤销。
- 文件界面支持口令包；ECIES 与 wrapped bundle-key 导出／接收保留真实密码学实现，但设备配对、密钥持久化和认证传输不在本次范围。调用方必须提供正确设备私钥或经认证传输取得的 bundle key。
- 聊天、技能、提供商、模型组、环境变量、MCP、SOUL、凭据、move、部分／排除项、压缩／ZIP64／外层目录包装的 Handoff 包均明确拒绝，不做隐式降级或部分恢复。
- 未改动 PBX、ContentView、AppDelegate、DeepLink、Network、构建脚本或其他工作树；保留已有 Backup 修改及 MinisApp 的 AlwaysOn 启动代码。构建、发布、提交与推送由主会话负责。

## 安全行为

1. 必须有 `minisbak-enc/1` 加密、匹配的 verifier 和完整 `manifest.mac`；先验证原始 manifest 字节的 HMAC-SHA256，再信任范围及内容。缺少 MAC、未知算法或不支持范围均失败关闭。
2. PBKDF2-HMAC-SHA256 使用 16 字节 salt，接收迭代数限制 600,000–2,000,000；新导出至少 12 字符口令，口令不持久化。
3. ECIES 保留 P-256 ECDH、SPKI 派生 salt、HKDF、AES-GCM，以及绑定 transfer ID 的 AAD；bundle key 必须为 256 bit。wrapped 模式只从调用参数取 key，绝不从 manifest 读取明文密钥。
4. 每个 `.enc` 成员先检查密文 SHA-256，再按正式 MBK1／分段长度／`<path>#<segment>` AAD 解密；检查 UTF-8、明文字节数与内容 hash。scope、items、integrity 和实际归档成员必须精确覆盖；不允许多余成员、缺失成员、重复项或静默丢弃无法解析的项目。
5. 独立有界 STORED-ZIP 读取器拒绝路径穿越、别名、符号链接、重复、重叠、间隙、截断及不匹配的本地／中央目录。它不调用普通备份的 salvage／部分解压路径。
6. 文件打开只展示接收页；用户先点击 Verify，再逐项选择 Import new 或 Replace，最后二次确认。全部操作默认 Skip；同内容项不写入。未验证包不能生成可导入预览。
7. 导入重新比较本地 hash；写入时采用 NSFileCoordinator、目录 fd、O_NOFOLLOW、独占临时文件及 renameat，拒绝预览后已变化的本地文件。与正式备份／恢复共享 BackupActivityLock。
8. 写入前保存有界 before-images；撤销收据在 Application Support/HandoffRelease/undo.json，完全文件保护且排除系统备份，最多保留 7 天。一次只能保留一份收据；新导入前必须撤销或明确丢弃旧收据。部分失败保留收据；撤销只接受 before／after 状态，拒绝覆盖后续本地编辑。
9. BackupManifest 的显式 decoder opt-in 防止用户从普通备份恢复页手动打开 Handoff 绕过冲突审批。外部打开路由对无法可靠探测的 manifest 走安全拒绝页，而不是普通恢复。
10. 根接收 sheet 受 SessionLockStore 锁态控制；验证后、异步写入边界再次检查锁态。无口令／密钥日志。

MAC 证明持有相应密钥者生成了这些字节，不等于验证发送者现实身份。记忆文本可能含敏感信息或指令，UI 明示用户只接收可信内容。此实现没有提供恶意文本过滤。

## 集成：主会话仍需完成

将以下 **10 个 Swift 文件**加入 Minis app target 的 PBXFileReference／PBXBuildFile／Sources；不要加入 extension targets：

```text
src/ios/Agent/Handoff/HandoffCanonicalJSON.swift
src/ios/Agent/Handoff/HandoffManifest.swift
src/ios/Agent/Handoff/HandoffOfflineCrypto.swift
src/ios/Agent/Handoff/HandoffReleaseArchive.swift
src/ios/Agent/Handoff/HandoffReleaseExporter.swift
src/ios/Agent/Handoff/HandoffReleasePolicy.swift
src/ios/Agent/Handoff/HandoffReleaseReceiver.swift
src/ios/Agent/Handoff/HandoffReleaseStore.swift
src/ios/Views/Handoff/HandoffReleaseReceiveView.swift
src/ios/Views/Handoff/HandoffReleaseView.swift
```

已有文件变更／保留：

```text
src/ios/Agent/Backup/BackupCrypto.swift
src/ios/Agent/Backup/BackupFormat.swift
src/ios/Agent/Backup/BackupOpenRouter.swift
src/ios/MinisApp.swift
```

新增非编译文件：

```text
scripts/ios15/check-handoff-release.py
docs/handoff-release.md
```

在主会话负责的入口 View 中加入：

```swift
@State private var showSecureHandoff = false

Button("Secure Handoff") { showSecureHandoff = true }
    .sheet(isPresented: $showSecureHandoff) {
        HandoffReleaseView() // 自带 MinisNavigationContainer，不要重复嵌套
    }
```

入口也应遵守应用锁定策略。外部 .minisbak 接收 sheet 已在 MinisApp 中加入，无需重复添加：

```swift
.sheet(item: Binding(
    get: { sessionLockStore.appIsLocked ? nil : openRouter.pendingHandoff },
    set: { openRouter.pendingHandoff = $0 }
)) { pending in
    HandoffReleaseReceiveView(packageURL: pending.url)
}
```

受信调用方的设备密钥／wrapped-key 接收仍必须经过 preview、用户 choices 和 apply：

```swift
let opened = try HandoffReleaseReceiver.open(
    url, password: nil, agreementKey: recipientPrivateKey
)
// 或：open(url, password: nil, bundleKey: authenticatedBundleKey)
let preview = try await HandoffReleaseStore.shared.preview(opened)
// 展示 preview.rows；默认 .skip，让用户选择；二次确认后再调用：
let count = try await HandoffReleaseStore.shared.apply(preview, choices: userChoices)
```

不要自动生成 replace 选择或自动调用 apply。ECIES 导出的 target 指纹为接收方 agreement-key SPKI 的 SHA-256；本次未接入独立配对身份映射。

## 实测结果与限制

执行：

```sh
python3 scripts/ios15/check-handoff-release.py --require-syntax
git diff --check
```

结果：20 个测试通过；14 个相关 Swift 文件 tree-sitter 解析为 0 ERROR／missing；diff 空白检查通过。检查脚本包含源码安全门禁，以及独立 Python 参考策略测试：空 MBK1 文档的认证包、MAC／错误 key／内容 hash 篡改、缺失／额外成员、不支持范围、KDF 边界、路径别名、重复／符号链接、压缩与截断拒绝、冲突／撤销策略及 HKDF 域分离。Linux O_NOFOLLOW 用例也通过。

这些结果 **不是 Swift 类型检查、CryptoKit P-256／AES-GCM 运行测试、iOS UI 测试或完整构建成功**。本地没有 Swift 编译器；未执行 build、install、MCP、提交或推送。CI 必须以 iOS 15 deployment target 编译 app，并测试：

- 非空／空口令包往返；非空 AES-GCM 段篡改／截断／重排；错误口令；ECIES 正确／错误设备与 transfer ID；wrapped-key 正确／错误 key。
- 正常备份（含旧压缩包与大 ZIP64 包）仍能路由与恢复；带 Handoff 标记的手动普通恢复被拒绝。
- 文件选择／外部打开、锁屏前后、取消、默认跳过、逐项冲突、二次确认、运行中编辑后的重新验证。
- 部分写入／进程终止后恢复收据、撤销后续编辑拒绝、撤销中断重试、收据到期与明确丢弃、磁盘满和文件保护。

导入和撤销不是跨文档原子事务；失败会留下可重试的 durable receipt。非合作 shell／其他进程不受 NSFileCoordinator 或本进程 BackupActivityLock 约束，无法保证它们在最后一次 hash 比较和 rename 之间不写入。导入前应停止写记忆的 agent／编辑器；此竞态不能标为已消除。7 天是使用 Handoff 时检查的保留上限，不是后台准时清除服务。

原生文件工具在并发会话中可能将 /var/minis/workspace 解析到错误会话。本次新增文件均通过真实 AppGroup 绝对路径或 shell 原子写入，并由 shell 验证目标工作树可见；后续请继续核对实际落盘位置。
