# 手机端滑动诊断

该测试包包含去分割线和磨砂 UI，以及独立的手动采样工具。普通构建不包含采样代码。诊断版安装、启动后不会自动采样。

1. 在首页点终端图标 → **滑动诊断 → 开始采样**。面板会收起，按平时方式在「编译」分组滑动，也可进入会话试滑。
2. 再从首页终端菜单打开 **滑动诊断 → 停止采样**。约 60 秒（下一次回调时）或 App 失去活跃状态也会停止。没有持续的状态刷新、录屏或上传。
3. 点 **导出 JSON 到文件**，选本机位置。重启 App 之前导出；内存中只保留最近一段已停止的采样，再次完成采样会替换它。保存失败可以重试。

## 报告指标

- `frames`: `atMs` 是回调到达时距离开始的时间；`callbackIntervalMs` 是连续两次主线程 CADisplayLink 回调的实际间隔；`displayTimestampIntervalMs` 和 `scheduledIntervalMs` 来自显示链接时间戳和调度目标。首回调没有回调间隔。**它们不是 GPU 实际呈现帧时，也不能单独判定掉帧来源。** 诊断不请求特定刷新率。
- `intervals`: 各埋点主线程开始时间、耗时、可见性标记（`-1` 无标签、`0` 隐藏、`1` 可见）。首页快照不含数据库查询耗时；视图 `Body`、`Label` 表示视图值的求值，不含 UIKit 之后的排版绘制。嵌套埋点不能直接相加。非主线程求值不采。
- `badgeEvents`: 徽标状态实际改变时的时间与枚举值：0 空闲、1 运行、2 挂起。
- `homeScrollSamples`: 诊断版首页 `List` 的 UIKit 滚动状态快照。`phase` 为 `idle`、`dragging`、`decelerating` 或 `settling`；同时记录 `gestureID`、pan 状态、`contentOffset`、`contentSize`、列表高度、上下 adjusted inset 和任务计数。`taskRunning` 只表示存在活动任务，不含会话 ID。
- `homeProbeBound`: 探针是否成功绑定到首页列表。为 `false` 时 `homeScrollSamples` 为空**不能**解读为“没有滚动”，应先修复绑定。
- `clock` 声明同一单调时钟及相对开始时间，单位毫秒。`frameCapacity`（8192）、`intervalCapacity`（32768）、`badgeEventCapacity`（1024）和 `homeScrollCapacity`（8192）声明容量，超额计入 `dropped*`。开始／停止会包含相关 UI 转场，不要把转场与普通滑动混算。报告不包含会话名称、ID、聊天正文或工具参数。

首页 2×2 对照建议：无任务/有任务 × 空闲/滑动；每种至少重复 2–3 次。优先比较长回调发生时 `phase` 和 `taskRunning`，不要仅凭总帧数判断根因。

真机验收：用同一分组分别采集空闲、会话运行时的短样本；核对报告中帧间隔与埋点值可读、手动停止后样本数不增长、最长期限／后台停止及取消导出后可以重新导出。

## 首页交互对照

当前默认 `home_scroll_mode=tap-actions`：iOS 15 首页不挂载整行长按菜单，分组入口右侧点新建按钮，会话右侧点更多按钮；保留按压反馈、原编辑/导出/移动/选择/删除确认逻辑，普通 Release 同样使用点按入口。旧模式只在手动诊断分支用于对照，构建脚本拒绝在非诊断版本使用关闭功能的实验模式。

#407 baseline 与 #408 no-context 的提交相同（`dda01b8`），用户真机反馈「408不卡顿了，407还是卡」。这强支持首页 contextMenu 挂载相关路径影响该场景，但尚无 UIKit 调用栈，也未分离两处菜单各自贡献；不需继续关闭按压反馈。新点按版本仍需单独验证流畅度和功能。

| 模式 | 首页长按菜单 | 首页自定义按压效果 |
| --- | --- | --- |
| `tap-actions`（默认） | 改为独立点按入口 | 保留 |
| `baseline`（旧诊断） | 保留 | 保留 |
| `no-context` | 暂时移除 | 保留 |
| `no-feedback` | 保留 | 暂时移除 |
| `no-interactions` | 暂时移除 | 暂时移除 |

`no-context` 的「会话分组」长按新建及成员行长按操作暂不可用；原有操作和 sheet 代码保留，换回 baseline 即恢复。点成员进入会话、展开分组及管理按钮保留。按压开关仅作用 Legacy 首页相关按钮，首页终端/聊天右上角菜单的按压及呼出动画不变。

报告升级到 `formatVersion=4`，新增固定枚举 `homeInteractionMode`。诊断页显示当前配置，默认导出为 `Minis-SlideTrace-<mode>.json`，CI 产物也带模式。打包前核对二进制中的固定配置标识；它不代表性能或 UIKit 行为已通过真机验证。

先比较同源码的 baseline 与 no-context：同一「编译」分组、同一成员数据/展开状态，静置 2 秒→上下滑约 10 秒→松手等待 2 秒→停止导出；样本内保持页面和任务条件一致。优先无任务，再单独采有任务；不要用新旧源码不同的两个包直接定责。若菜单关闭无改善，再比较 no-feedback。阶段是回调到达时快照，不一定覆盖整个长间隔；Body 耗时不含布局、渲染和手势仲裁。

## #405 之后的界面验收

- 两个工具菜单继续使用原 `sourceView/sourceRect`、up/down 放置方向和原生 animated present/dismiss；只在菜单专属 surface 裁掉卡片外的箭头/阴影，不移动系统 frame。检查首次展开、关闭、长菜单滚动、旋转和 VoiceOver Escape。
- iOS 15 首页保持实色页级 appearance。会话顶部以图2通透感为目标：公开 `nav.view` 里只放一层 ultraThin `UIVisualEffectView`，alpha=0.85、无白色底色，Auto Layout 覆盖容器顶部到导航栏底部；标题按钮不调 alpha。每个导航控制器共用一份背景，弱 owner，仅 top page 取用，退出/拆卸只移除自己拥有的背景。不可挂载时回退原生超薄材质，降低透明度/增强对比度用实色。没有私有 BarBackground 插入或共享 `isTranslucent` 写入。
- 需真机检查冷启动首次进入、右滑取消/完成、连续进退、旋转与状态栏覆盖；两张参考图的消息偏移不同，不宣称参数已精确复刻。原内容 underlap/导航高度 spacer 和滚动定位保持不变。
- 源码守卫及语法解析不代替真实 Swift 类型编译、Release 构建或上述真机验收。
