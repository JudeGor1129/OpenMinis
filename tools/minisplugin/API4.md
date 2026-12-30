# Minis API 4 · 通用接口与自动交接

## 95 轮 Skill 压缩与续发（新版 iOS 宿主）

[插件 2.1.0](examples/handoff-skill/manifest.json) 默认目标为 95 次完整问答。续发功能由宿主提供，并非可由清单或脚本开启的自动发送 API。旧宿主导入此包仍只会走原交接逻辑。已装 2.0.0 的用户也能在更新宿主后开启；升级同 ID 插件须重新授权。已保存的组设置优先于包默认值。

1. 在插件中心为目标会话组授权「自动交接」等所需权限、确认启用。在「分组设置」选择同一组，打开「Skill → 压缩 → 自动续发」，计数单位将设为 `turn`。每个会话独立计数。切换单位后从新单位开始累计。
2. 选择内置交接摘要或本会话已启用的 Skill（如 `project-handoff`，正文不超过 32 KiB）。选择压缩模型或跟随本轮模型，填入 1–4096 字节非空多行文本，点「保存本组设置」。只发送保存的原文，不展开变量、草稿或附件。重装、撤权后重新开启；Skill 正文变化需检查后重新保存。
3. 达标时，当前模型收到 Skill 正文及本会话的有限摘录，在无工具请求中整理交接资料。不是执行 Skill 配套脚本。选定压缩模型会获得这份资料、旧摘要、本次压缩范围内的历史文本和原生压缩器提取的工具参数及结果片段。压缩模型可能属于另一服务商；需信任相关服务，勿在敏感会话启用。压缩不改变聊天模型，不回退到未选择的压缩服务。
4. 回读本次压缩标记和本地交接文档后，计数清零，原会话自动发送一次预设消息。按正常对话权限运行，可能触发工具及额外费用。自动回复不再计数，其他排队消息独立处理。失败、取消或授权失效不会自动重放续发；已经提交的内容不能撤回。未完成压缩保留计数，下次有效问答再尝试。`/handoffstatus` 查看，`/handoffopen` 打开最近的交接文档。

验收建议：独立组目标先设 2、自动消息用「只回复：接续成功」。确认两次问答仅产生一次压缩和一条接续消息、另一会话不变、草稿不变、计数回到 0。再测目标 1 不递归，模型不可用、停用、断网及取消均不续发。最后恢复 95。

下文的默认交接规则适用于未单独开启上述流程的组。

## 通用接口

扩展版仍用 `"api":4`。旧 API 1–3 和 95 轮插件 2.0.0 无需改包；#614 只支持原 API 4，**新字段需要新版宿主**。不要只根据 `sdk.version` 判断宿主能力。旧宿主会拒绝不支持的字段；脚本可判断 `sdk.host` 是否存在。先读 [API 3](API3.md)，再修改[完整的会话仪表盘](examples/demo.pulse/manifest.json)。

```sh
cd tools/minisplugin
python3 plugin.py check examples/demo.pulse/manifest.json
python3 plugin.py pack examples/demo.pulse/manifest.json dist
python3 plugin.py event examples/demo.pulse/manifest.json step.ended tools
```

### 用最少权限做实时卡片

仅需 `command`、`context`、`event`。下列对象放到 `commands` 数组，`events` 可为空。

```json
{"name":"meter","description":"看本会话用量","input":false,"action":{"kind":"card","context":true,"live":true,"text":"输入 {{context.inputTokens}} · 输出 {{context.outputTokens}} · 排队 {{context.queued}}"}}
```

- `context:true` 要求 `context` 授权。模板 `{{context.xxx}}`，JS `sdk.context.xxx`。数值：`messageCount`（当前聊天列表条目，不等于轮数）、`queued`、`inputTokens`、`outputTokens`、`cacheRead`、`cacheWrite`（会话累计，按提供方报告，未报告可能为零）。布尔：`running`、`canResume`、`grouped`。无聊天正文、模型凭据、会话 ID 或路径。模拟使用零值。
- API 4 另有 `{{host.name}}`、`{{host.version}}`、`{{host.now}}`（UTC ISO 8601）、`{{host.unix}}`（秒），对应 `sdk.host`。所有 SDK 对象只读。只有 host 元数据也可用于文件和工具动作。不要在设置或插件状态保存敏感信息。
- `live:true` 限无输入、非文件的本地命令卡，需 `event`。打开后在用量更新、已提交步骤、回合开始和结束、队列长度变化及视图重开时重算。模板用 `{{host.now}}` / `{{host.unix}}` 或脚本含 `host` 时，卡片在前台显示期间约每秒重算；后台、关闭、锁定或编译繁忙时不执行。交接计数卡单独订阅写入，不按秒增加，关闭或替换后旧结果丢弃。不会自动重新执行写操作。`buttons` 仅用于普通本地命令卡，可选 `copy`、`share`（需 `export`）、`draft`、`newDraft`（需 `draft`）。用户点菜单才复制、打开分享面板、追加草稿或建同组草稿。不读剪贴板、不自动发送。

### 按插件隔离的键值存储

普通命令或事件的 action 增加 `scope:"session"`（已保存会话，含分组）或 `scope:"group"`，需 `storage`。用 `{{kv.name}}` 或 `sdk.kv.name` 读取；缺失键模板为空、JS 为 undefined。`set` 覆盖，`append` 直接拼接，`increment` 加有符号规范十进制整数（缺省从 0 开始，限制为 JS 安全整数），`remove` 删除。这四种动作都要 `key`，与设置键同格式。删除要求 `text:"-"` 且无脚本。`patch` 不填 key，脚本用 `return JSON.stringify({a:"1",b:"2"});` 返回非空字符串字典，原子合并。每表 32 键、每值 4096 字节、编码后 16 KiB、每插件 128 张表。模拟不落盘，停用保留，清除数据会删除。旧 `store`/`{{state}}` 仍为单独的组状态，不给 `store` 添加 scope。工具、文件及交接专用命令不能使用新增作用域、统计或按钮。

### 事件与验收

新增 `step.ended`（tools / answer，整批工具结算或正常最终回复）、`usage.updated`（updated）、`queue.changed`（queued / empty，按队列长度变化）、`handoff.started`（started）、`handoff.ended`（saved / failed）。支持 `always`，含旧事件最多 11 种各一条。普通事件每插件、会话和事件类型一秒最多一次，繁忙、锁定、暂停或过期会漏投，不用于精确计费。交接计数不依赖该队列。

真机：选择测试组授权。A 会话 `/pulsenote 早班`、`/pulsemark`、`/pulse`，发带工具的请求，观察显示刷新；B 不应读到 A 的备忘。用 `/pulsepin 组内通知` 与 `/pulsegroup` 验证组内共享。测试按钮和关闭卡片后迟到的事件。交接插件用 `/handoffstatus` 打开一次即可，计数写入成功后原地刷新，关闭不影响计数；`/handoffreset` 后由零继续。切组、暂停、撤权后应停止刷新。

## 自动交接

API 1–3 继续按原有权限运行。95 轮自动交接 2.0.0 必须在支持 API 4 的新版 Minis 中安装；#605 和 SDK 3 不支持。升级同 ID 的旧包会使旧授权失效。请审阅插件，在「插件中心」仅选择要使用的会话组，明确授权自动交接、命令和手动草稿。插件未启用时不计数。不会把旧的组计数分配到单个会话。

## 怎么用

正常发送任务，无需附带插件。每个会话单独累计；阈值和计数单位在「分组设置」中修改并保存。

- `step`（默认）：一次已提交模型回复计一轮。带工具时等整批工具和结果完成，多个并行工具只算一轮。一次长任务也能达到 95。不会强行截断正在输出的文本或中止正在执行的工具。
- `turn`：只计已正常完成且不再调用工具的最终答复，适合 95 次问答后交接。失败、用户中断、未提交的回复、超限截断或摘要请求不计入完整问答。
- 达标后暂缓后续模型请求及排队提示，Minis 另用当前模型请求一次摘要，不提供工具。写入并回读 `PROJECT_STATE.md` 成功后才清零。失败则保留计数，用户继续原任务时下一有效轮再试。原任务没有自动重启；后台已启动的独立作业不会被杀掉。
- 点摘要卡片的「新对话」创建同组新草稿，检查后手动发送。`/handoffopen` 可重新打开最近一次成功保存的摘要。`/handoffstatus` 查进度，`/handoffreset` 手动清零但保留摘要，`/handoff95` 仅预填提前交接提示，不清零。

## 接口与隐私

[示例清单](examples/handoff-auto/manifest.json) 使用 `"api":4`、独立的 `handoff` 权限及顶层字段：

```json
{"handoff":{"thresholdKey":"target","unitKey":"unit"}}
```

键名可变。前者引用 `integer` 设置，范围须在 1–1000 内；后者引用 `choice`，选项恰为 `step` 和 `turn`。同一作用域最多启用一个交接规则。命令需 `command` 权限，指定 `input:false`，动作只可为 `{"kind":"handoffStatus","text":"-"}` 或将 kind 改为 `handoffReset`、`handoffOpen`。禁止附加脚本、模板、文件和其它参数。能力不向 JS 暴露路径、会话记录、摘要或发送接口，不能指定任意提示、模型和输出文件。`model` 权限仍只面向模型调用插件工具，不等同于允许交接。插件详情的模拟不会发请求或读写计数。

授权意味着将当前会话的有限文本摘录、工具名与执行状态发给当前模型，可能计费。使用固定摘要提示，不直接提取工具参数、结果正文、图片和隐藏推理；截断和常见敏感行过滤不能保证完整或无敏感信息，请勿用于含秘密的会话。受锁保护的会话、助手子任务、暂停/撤权和安全启动不执行。运行中撤权会取消任务并拒绝提交过期结果，已经发送的请求不能撤回。

计数与最新 Markdown 保存在应用私有插件存储 `handoffs/<插件摘要>/<范围与会话摘要>/`，不改写项目根目录同名文件。每次成功替换上次版本。更换分组后隔离，计数单位改变后按新单位重新累计。清除插件全部数据或卸载并清除会删除保存的文档。

## 验收

在专用组先设目标 2，模式 `turn`。A、B 两个会话各完成一次问答，分别查进度应为 1/2。A 再完成一次，应得到总结，查看保存结果及 0/2，B 不变。切换为 `step`，验证工具批次后先停再总结，队列保留；确认新草稿未发送。另测停止、撤权、断网、失败不清零和重启后读取。最后恢复 95 并保存。

打包和校验：`python3 plugin.py pack examples/handoff-auto/manifest.json dist`，`python3 plugin.py check dist/handoff95.turns-2.0.0.minisplugin`。运行 `bash check.sh`；macOS 额外运行实际 Swift 存储和模拟摘要测试，不替代真机验证。
