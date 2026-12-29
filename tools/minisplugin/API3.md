# Minis 插件 SDK 3 · 在 API 1/2 上扩展

从 [基础指南](README.md) 开始，保留原有清单字段，改 `api` 为 3。插件中心安装时只检查，不执行。旧宿主将拒绝 API 3。以下命令在 `tools/minisplugin` 内运行；以 [清单](manifest.schema.json)、[规则](rules.schema.json) 和 `plugin.py check` 共同校验。不要将密钥或聊天隐私放在设置里。

```sh
p=examples/demo.structured/manifest.json
python3 plugin.py check "$p"
python3 plugin.py pack "$p" dist
python3 plugin.py args "$p" sumints '{"a":2,"b":3}'
python3 plugin.py output "$p" sumints '{"total":5}'
python3 plugin.py event "$p" tool.ended failed --settings '{"notify":"true"}'
```

## 文件与权限

原 ZIP 上限不变。可额外使用根目录 `rules.json` 与 `main.js`，最多五项。`rulesFile:"rules.json"` 时原清单的 commands/tools/events 必须全为空数组，规则文件有且只有这三个数组；单个动作使用 `scriptFile:"main.js"` 或内嵌 `script` 二选一，需 script 权限。合并后清单 ≤65536 字节，脚本 ≤8192。声明的资源缺失、重复、使用目录或链接、夹带未引用的执行文件均拒绝。只存已验证的展开清单。

## 能力目录

- `settings`：文本、开关、步进器、菜单分别为 `kind` text/toggle/integer/choice。`value` 始终是字符串。开关为 true/false 字符串；integer 用规范十进制，另填整数 min/max（±1000000）；choice 需 2–12 个不重复的 options，默认值须在其中。按组保存。见 [分组面板](examples/demo.forms/manifest.json)。
- 任意动作可加 `condition:{"key":"notify","equals":"true"}`，仅匹配当前组有效设置才运行，不满足不记作异常。结果卡片可以设 title 和 style（info/success/warning）。动作仍限于 card、draft、store、return，不从 JS 直接调用宿主。
- AI 工具的 parameters/output 分别为 1–8 个 `{name,description,type,required}` 字段，至少一个必填。只接受扁平对象、已声明键及 string/integer/number/boolean，整数限 JS 安全范围。无 parameters 时沿用 text。脚本返回字符串；声明 output 后用 `JSON.stringify` 返回符合定义的对象。输入 ≤2048，输出 ≤4096 字节。模板可读 `{{arg.a}}`；SDK 3 新增冻结的 `sdk.args`、`sdk.event`。同时需要启用 model 权限；模型只拿到工具说明和主动调用结果，不授予文件、事件或私有状态访问。

- `file:true` 仅适用于 `input:true`、`kind:card` 的本地命令，额外声明 `file`。执行 `/fileprefix` 后用户需每次手动选择纯文本。宿主把选择绑定本次命令与授权，60 秒、单次有效。脚本只获得 `sdk.input` 的首个最多 1024 字节完整 UTF-8 前缀以及 `sdk.file.size`、`sdk.file.truncated`；无路径、文件名、句柄或任意读取权。脚本不把内容发给模型，用户仍须审阅输出。

## 事件字段表

| name | when（另可填 always） | 时机 |
|---|---|---|
| session.opened / session.closed | opened / closed | 聊天视图出现或离开，不表示新建或删除数据库会话 |
| turn.started / turn.ended | started / finished、stopped | 开始处理回合，或回合返回、被停止 |
| tool.started / tool.ended | started / finished、failed、stopped | 已通过预检的非插件工具开始和退出 |

同名最多一个规则。仅有 `{{event}}` 和 `{{status}}`（对应 `sdk.event`、`sdk.status`），无会话正文、路径、工具参数和返回值。事件只允许 card/store，不能回调模型。互斥卡片由用户选择，未指定则不投卡片；相同事件按插件和作用域一秒限一次。最多排队 24 批，遇到编译延后，超 10 秒跳过；内存告警清队列并暂停 12 秒。会话、版本和权限重新核对失败则丢弃结果。事件非可靠消息，不要用于计费或不可逆动作。

## 开发、恢复和发布

运行 `bash check.sh`。Linux 执行 C、离线校验和 OpenSSL 3 的签名测试；macOS 加跑 Swift 宿主用例与 50 个停用、10 个启用、100 次启停，不代表 iPhone 的内存实测。详情页试运行仅显示，不写状态。`E_SCHEMA` 检查字段；`E_OUTPUT` 输出不符；`E_CONDITION` 动作跳过；`E_SYNTAX` / `E_SCRIPT` 参考可用的脚本行号；`E_RETURN` 非字符串；`E_FILE` 检查文本编码；`E_SAFE` 检查系统设置。系统设置 → Minis → 插件安全启动，完全退出后重开，排查完再关闭开关并重启。停用保留授权允许预设恢复；撤权后需再次确认。

[签名工具](catalog_notes.md) · [真机矩阵](DeviceQA.md)。示例目录 `sample-source` 是一次性签名的固定快照。请先通过可信渠道核对公钥，用户自己添加源；不自动添加、安装或授权。没有把测试公钥设为长期发布身份。正式源需独立保管发布者私钥。

## DSH 迁移评估

可手动迁移：将注册的命令/工具、文本偏好和回调翻译为清单、settings、白名单事件与动作；纯计算逻辑抽为同步函数体。需重写：Node/Cordis 生命周期、网络、任意文件、子进程、动态模块、原生控件和需要聊天全文的订阅。当前不直接运行 DSH 包，不扩权限。建议先在独立测试组用无外部依赖的插件对照输入输出，再测撤权、停用与回退；缺少必要接口时拒绝迁移。
