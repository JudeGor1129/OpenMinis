# Minis 插件开发指南 · API 1 / 2 / 3 / 4

[API 4 自动交接](API4.md)：单独授权、按会话计数、工具完成后暂停并用当前模型总结。

**使用新功能请先读 [SDK 3](API3.md)**。下文是兼容 API 1/2 的基础规范；API 3 的结构化工具、外部资源和事件以新文档为准。另见[签发工具](catalog_notes.md)和[真机验收清单](DeviceQA.md)。

宿主入口为「插件中心」。这是独立于宿主源码的开发目录。插件没有原生二进制、远端入口或常驻进程，不用安装 Node。没有预装示例，也不会自动开启插件。

## 从零到首次运行

在 `tools/minisplugin` 目录用 Python 3.9+：

```sh
cp -R template my-plugin
# 编辑 my-plugin/manifest.json，换成自己的 id、名称、命令和动作
python3 plugin.py check my-plugin/manifest.json
python3 plugin.py pack my-plugin/manifest.json dist
python3 plugin.py check dist/org.starter-1.0.0.minisplugin
```

将包存到「文件」，用插件中心导入，核对来源、权限和代码。默认关闭；选允许的会话组或全局，确认所需授权并启用。在该组发送 `/hello 测试`，应显示本机卡片「测试」。停用后命令入口消失。不要把敏感内容发送到已不存在的命令。包是 UTF-8 清单的 ZIP，推荐只用打包器，不要压缩外层文件夹。原始包 ≤256 KiB，最多包含根目录 `manifest.json`、`README.md`、`icon.png`，每项 ≤64 KiB；不允许目录、链接、重复键、重复文件、加密、注释、额外字段或数据描述符。只安装清单。

## 清单及权限

结构见 [manifest.schema.json](manifest.schema.json)，另有下列语义约束。离线校验是预检；以宿主解析为准。顶层字段全部必填，空集合用 `[]`，拒绝未知字段。全篇长度限制按 UTF-8 字节计算。

- `api` 整数 1 或 2；`id` 两段小写字母数字，每段以字母开头、2–12 位，点号分隔；`version` 三段十进制 0–9999，不补零；`name`、`author` 各 1–64。版本升级应保留 ID；改变数据含义时先做兼容或另起 ID。
- `settings` 最多 8 项，`{key,label,value}`，标题 1–64，默认值 0–512。每组独立，未分组会话共用一份。设置可以被插件所有动作读取，包括模型工具，勿存密钥。
- `commands` 最多 8 项，`{name,description,input,action}`。名称不含 `/`，禁止 clear、compact、memory、thinking、remember、forget。`input` 是布尔值，true 时需要 1–2048 字节输入。动作 `card` 显示本地纯文本、`draft` 填入草稿而不发送、`store` 覆盖本组私有状态。
- `tools` 最多 8 项，`{name,description,action}`。模型工具接收 `text` 字符串，仅支持 `return`。模型授权独立，授权后工具说明、调用结果可能发送给所用模型。不要依赖宿主生成的临时工具名。
- 设置键和命令、工具名以小写字母开头，其后可有小写字母、数字和下划线，1–16 位，各集合内唯一；描述 1–200。至少提供一个命令、工具或事件。
- `events` 最多一项，`{name:"turn.ended",when:"always",action:…}`，条件还可用 `finished` / `stopped`。只会收到结束状态，不含聊天或工具内容。支持 `card` 与 `store`，不允许自动发送。按回合去重、同组同插件限频；多个事件卡片冲突需指定优先插件。
- `action` 必填 `kind` 和 `text`（1–2048）。模板只支持 `{{setting.key}}`、命令参数或工具的 `{{input}}`、事件的 `{{status}}`、非模型动作的 `{{state}}`。其余花括号非法。单次模板展开、最终输出及状态各 ≤4096。每插件最多 64 份组数据，每份 ≤64 KiB。
- `permissions` 必须精确列出使用的能力，不多报、不重复：命令 `command`，工具 `model`，事件 `event`，填草稿 `draft`，读写状态 `storage`，执行脚本 `script`。更新和回退都要重新授权。会话暂停、全局暂停、切换范围、撤权、更新版本会让旧调用失效。重叠范围的重名命令/工具不允许同时启用。

## SDK 2 和调试

在 `api: 2` 的任一动作增加可选的 `script`（函数体字符串，1–8192 字节），同时申请 `script`。例：`"script":"return sdk.text.toUpperCase();"`。SDK 是只读对象：`version` 为 2，`input`、`status` 不适用时是空字符串，`text` 是已展开的模板，`settings` 是本组有效设置。只允许同步返回字符串，后续效果仍由 `kind` 和宿主权限决定。不是浏览器或 Node：无模块、网络、系统、文件、计时器、异步任务或宿主对象，不承诺完整 JS 标准库。每次独立 QuickJS 实例，单并发，4 MiB 引擎堆、128 KiB 栈限制、100 ms 中断预算。此为进程内限制，不是独立系统进程隔离。首次执行前需通过设备自检。

详情页可用已授权范围模拟命令、工具和事件，预览不写状态。运行记录只用于定位插件、版本、触发方式、耗时和结果。`E_MANIFEST` 检查清单，`E_PERMISSION` 检查声明/授权，`E_STALE` 重新选取当前会话或版本，`E_CONFLICT` 改名或换范围，`E_SCRIPT` 检查语法、内存及返回类型，`E_TIMEOUT` 减少计算，`E_BUSY` 稍后再试，`E_LIMIT` 缩小数据，`E_ISOLATION` 禁用脚本并检查环境。连续运行失败三次隔离单个插件。可全局暂停后逐个排查。

```sh
python3 plugin.py event examples/demo.turn/manifest.json finished   # 仅预览事件模板，不执行脚本
python3 plugin.py pack examples/demo.format/manifest.json dist     # 草稿与可选工具
python3 plugin.py pack examples/demo.turn/manifest.json dist       # 事件和私有状态
python3 plugin.py pack examples/demo.count/manifest.json dist      # /countchars abc → 3 characters
bash check.sh   # 在源码树内执行 C 隔离、离线打包测试；macOS 另跑 Swift 宿主测试
```

## 发布签名源、更新、回退

每个 HTTPS 目录同级放置 `id-version.minisplugin` 文件。`catalog.json` 为 `{"payload":"…","signature":"…"}`，两值分别是原始 UTF-8 JSON 数组字节、这些字节的 Ed25519 签名（64 字节）的标准 Base64。数组至多 100 项、ID 唯一；例 `[{"id":"org.starter","name":"示例","version":"1.0.0","sha256":"完整包的小写 SHA-256 十六进制"}]`。用发布者自己的离线签名工具签署**原始数组字节**，不要在签名后重排或重新序列化。只发布公钥，私钥不要放入源或仓库。

用户在「插件市场与签名源」添加目录的完整 HTTPS 地址和经独立渠道核对的原始 32 字节 Ed25519 公钥（Base64）。不支持重定向、登录、查询串，单个响应 ≤256 KiB。仅主动打开源时加载，验签后列出，点条目时校验完整包摘要和清单身份，再提示安装。签名不保证内容安全或版本最新，无自动更新。对比当前版本再确认。按 ID 保留最近五份不同历史清单；回退不回滚私有数据。更换作者或来源前先清除数据。组合预设保存启用集合和内容摘要，不保存可恢复授权；应用会关闭集合外插件，变更版本、已撤权或隔离时需重新确认。
