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
