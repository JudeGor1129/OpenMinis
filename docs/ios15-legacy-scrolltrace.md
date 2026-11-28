# iOS 15 分组列表 ScrollTrace 采样

基线：#387（远端 `37efca6`，本地同树 `8eefd40`）。诊断版用于定位卡顿，不是修复版。它不改变列表、帧率、动画或任务调度；普通 Release 默认不带埋点。

## 构建与辨认

- GitHub Actions `iOS 15 port diagnostics`：手动选择 `test/ios15-scrolltrace-from387`，传入 `full_build=true`、`ish_commit=0fd17a135e78b7a0cf08a4f5831217bbb76ed22f`、`aojit_off=false`。诊断归档名为 `Minis-iOS15-TrollStore-ScrollTrace-<运行号>`。
- 确认编译、打包和上传成功，并且 `ci-logs/legacy-scroll-trace.txt` 报告 `PASS: legacy scroll trace markers present`。二进制包含标记不代表真机已采到事件。
- IPA 与 #387 共用 bundle ID，不能并装。先结束正在运行的任务，再由用户自行安装。记录构建号、设备、系统版本及录屏/HUD 状态。

## 同机对照

1. 在配对的 Mac 上，用 Instruments 同录 Animation Hitches / Core Animation、Time Profiler、Points of Interest，目标为 Minis。若无法附加或收不到 `com.openminis.app / LegacyScrollTrace`，不要把空白时间线当作没有卡顿。符号化使用 UUID 匹配的符号文件。
2. 保持同一个「编译」分组展开，以相近的速度和距离往返滑动，分别在空闲和固定测试会话持续输出时各重复三次。测试会话不要运行诊断命令。分开记录手指拖动与松手减速；和 #387 对照时保持其他条件一致。聊天中段和历史页插入单独测试。
3. 采样时不请求无障碍树。以长帧数、帧时分布和主线程栈为依据，不拿截图、CPU 点采样、录屏帧率或两秒级挂起日志替代帧时。

| 区间 | 覆盖 |
| --- | --- |
| `HomeSnapshotApply`、`HomeRowLabel` | 首页快照计算、比较和提交；行标签求值，不涵盖 UIKit 后续排版 |
| `StreamTextApply`、`StreamFinalAttributedCache` | 主线程流式提交和富文本缓存；嵌套区间不可重复计时 |
| `ChatSearchProjection`、`ChatToolProjection`、`ToolCapsuleLabel` | 搜索数据、工具预览和工具胶囊文字求值 |
| `MarkdownViewUpdate`、`MarkdownIntrinsicSizing` | Markdown 视图更新和 iOS 15 内容高度计算 |

埋点只记录静态名称及 `chat_visible`：`1` 为聊天生命周期标记可见，`0` 为不可见，`-1` 为未标注，不代表窗口实际遮挡状态。不记录正文、会话 ID 或工具参数。长帧与埋点重合是线索，需结合对照和调用栈判定；无重合也不排除埋点外的布局开销。
