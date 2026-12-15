# iSH Runtime JIT / procfs 升级

## 版本与范围

目标源码锁定为 `OpenMinis/ish-arm64@8a61cd5d3a6e226d6a56cfd556123b8658225f69`。原始归档 `/tmp/ish-upgrade-8a61cd5` 保持未修改；测试使用独立副本 `/tmp/minis-ish-runtime-8a61cd5-test`，在副本中 fetch 精确 commit 并建立真实 Git HEAD，无生产 pin override。

保留上游 `JIT_CODE_VERSION 10`。旧 CODE_VERSION 8 / ABI `1f3bb5a0` 镜像无效，不能改 tag 冒充兼容。AOJIT 重录、镜像锁、CI workflow、子模块 pin 由集成负责人处理，本次不修改。

## 实现

- `apply-getcpu.py` 锁定新的三个原始文件。原生 `sys_getcpu` 原位加固独立输出、边界溢出和 EFAULT；声明及 syscall 168 为 identity recipe，不再新增或重复注册。
- `apply-procfs.py` 更新 15 个完整源文件摘要与 task/thread 启动锚点。保留新上游 exit/netfs procfs 支持、SIGUSR1 解屏蔽与诊断逻辑；procfs 字段追加在 `task.netfs_call` 后，绝不插到已有字段前。
- 保留 TGID self、动态路径缓存隔离、非零 birth ticks、PID generation 绑定、clone 发布、目标凭据、每读鉴权、set-id/dumpability 撤销、成功 exec 环境边界以及 native offload 环境隔离。
- `apply-runtime-jit.py` 精确锁定新版 jit.c，适配新增 `region_full`。有界 CAS allocator 避免容量计数/取整溢出并保留上游 region-full 统计。上游 PIC helper-stub 初始化不删除、不替换。
- Runtime JIT 默认 OFF；正常构建 `jit_emit=false`。显式请求与 OS 许可通过之后才可能触发可执行区域映射；编译禁用、未请求、权限拒绝、环境关闭、映射失败保留原回退。状态读取不初始化、不映射；计数器不等于实际执行证明。
- JIT 仅四个精确替换：support include、allocator、初始化前门控、初始化完成状态发布。逆向还原测试证明其余 jit.c 字节未改。未修改 CPU/TLB/jit_block/gadget 布局或 ABI 算法。
- `build_ish.sh` pin 更新，Meson 目录及库身份加入 pin / `runtime-procfs-v2-code10` / code version。源身份变化或缺失时隔离两种 SDK 的旧 iSH 库，即使 emitter mode 未变；保留其他库。preflight、分阶段应用、完整 apply/check 顺序与漂移拒绝继续生效。
- App 检查脚本只允许完整 SHA-256 锁定的升级文件例外；其他 217 个继承测试/权限文件的精确检查继续保留。新增 `--ish-source` 只读核验全部真实上游/支持文件。

## 已执行验证

1. 真实 pin 的归档副本：完整应用成功；重复 apply 与 `--check` 均 `changed_files=0`，核验 21 个文件（19 个上游锁定文件、2 个支持文件）。原生声明及 syscall 表不写入。
2. `check-runtime-jit-core.py --ish-source /tmp/minis-ish-runtime-8a61cd5-test`：通过。32 个编译门控场景、8 个平台编译、4 个平台突变拒绝、5 个门控突变拒绝、有界 allocator 并发测试；新版实际 initializer 的 40 个 GCC/Clang × emit/no-emit 场景通过；21 个漂移目标逐个拒绝且不发生其他写入，另含错 pin、staged、无关 dirty、symlink、缺失支持文件与中断恢复。
3. `check-runtime-jit-build.py`：通过。12 组 SDK/mode/setup × 两次调用、7 个非法配置，以及 mode/source 变化、缺失源身份标记的库隔离测试。补齐并验证 clean 精确清理 legacy/当前 pin 的两种 SDK、两种 emitter mode 缓存，保留其他 revision 及隔离备份；clean 仅在一次性测试目录内执行。实际编译命令被 mock，没有构建 App。
4. `check-runtime-jit-app.py --ish-source /tmp/minis-ish-runtime-8a61cd5-test`：通过源契约和 GCC/Clang 权限 helper 测试；21 个源锁只读验证通过，217 个继承测试/权限保护仍启用。
5. `check-ish-procfs.py --ish-source /tmp/minis-ish-runtime-8a61cd5-test`：23 项中 22 项通过；唯一失败是旧 AOJIT `images.lock.json` 的 pin 与新运行时不一致。已通过真实 patched translation units 主机编译、16 个既有 task/mm offset（含 exit_started/netfs_call）和生成 CPU offsets 比较、23 个环境/身份边界、真实凭据 setter、PID generation、clone 发布、TGID、2000 次并发路径解析及旧缓存反例。
6. `check-ish-getcpu.py`：11 项中 10 项通过，包括 34 个生产 handler ABI/边界场景及 provenance/恢复负例；唯一失败同样为旧 AOJIT lock pin。
7. `git diff --check`：通过。

## 未验证与集成门槛

- AOJIT 锁失败是保留的真实门槛，不删除断言或临时 retag。需集成负责人用精确新 pin 的真实记录重建、验收镜像；之后重跑 getcpu/procfs/source/app 全套。若继承的 AOJIT 锁或测试随真实重录改变，App preservation 也必须增加对应精确、审查过的升级例外，不能放开整个目录。
- Swift/XCTest、SwiftUI iOS15 typecheck、可选 Swift grammar parser 此环境不可用；未声称通过。
- 未构建/安装/运行 iOS App，未验证真实 executable mmap、Runtime JIT 执行、设备实时 procfs、REA/Ghidra 或新 AOJIT 镜像性能。
- 没有提交、推送、MCP、系统配置/权限修改；未触碰其他工作树、Swift、pbx、workflow、AOJIT 文件。已有 `.probe-host` 未处理。
