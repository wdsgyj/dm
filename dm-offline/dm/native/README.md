# DM native 实现

本目录维护 DM 自己的 C/C++/Objective-C 代码。Dart VM 和第三方库仍取自固定离线源码；不在这里复制或格式化上游代码。

## 格式

统一使用本目录的 `.clang-format`（Google 基础风格、2 空格、80 列、控制语句加花括号）。函数定义、类型定义和 namespace 边界自动保留空行；接口声明逐项分隔，成员变量按职责分组，数据成员与方法之间留空行。声明块的说明注释与后续声明相邻，与前一块留空行。本轮使用 Xcode 的 clang-format 21。已有工具优先通过 `xcrun` 定位，也可显式指定；脚本不会下载工具。

```sh
# 仓库根目录执行，默认只检查；不改写文件。
python3 -B dm-offline/dm/native/tool/format_native.py
# 改写所有维护的 C/C++/Objective-C 文件。
python3 -B dm-offline/dm/native/tool/format_native.py --write
# 可选：--clang-format /path/to/clang-format，或设置 CLANG_FORMAT。
```

Python 构建工具不在 clang-format 的处理范围。格式化工具不是 SDK 用户构建时的新依赖。

## 职责与入口

| 文件 | 职责 |
| --- | --- |
| `runtime/core/include/dm_runtime.h` | 公共 C API、ABI、所有权和宿主线程约定 |
| `runtime/core/src/dm_runtime.cc` | 进程生命周期策略、会话、请求/事件和宿主 pump；不调用 SDK 私有 bootstrap |
| `runtime/core/src/dart_adapter.cc` | 固定 Dart 版本的初始化、IO/VM 回滚、标准库、root/child isolate、Profile service 适配 |
| `runtime/core/src/process_initialization.cc` / `icu_data.cc` | 启动线程信号和固定 ICU 数据注册 |
| `runtime/core/src/c_executor.cc` | C 宿主 executor、wake token 注册与失效 |
| `runtime/core/src/task_runner.cc` | 回调/超时线程、排空或取消任务、join |
| `runtime/core/src/runtime_arguments.cc` | 独立宿主 argv 到公共配置的转换 |
| `runtime/tools/standalone.c` | 可选独立宿主；通过公共 API 驱动会话和最终 shutdown |
| `commands/backend.cc` | SDK 内置编译器后端入口，与业务 runtime 宿主分开 |

## 初始化与退出如何阅读

从 `dart_adapter::Initialize()` 开始，按调用顺序阅读：

1. `InitializeProcessSignals()` / `InitializeICU()` / `InitializeProcessIdentity()`：VM/IO 线程创建前的进程设置。
2. `InitializeIO()`：设置 IO 选项并初始化上游 embedder；成功才登记 `io_ready`。
3. `SetVMFlags()` / `InitializeVM()`：flags 与 VM 回调/初始化参数；成功才登记 `vm_ready`。
4. `InitializeVMCallbacks()`：Profile 后置注册。VM flags、VM 初始化或后置注册失败都走 `RollbackInitialization()`，保留原始错误并附加回滚错误。

adapter 的 `InitializationStage` 表示当前实际持有的资源：`empty → io_ready → vm_ready`。`CleanupVMAndIO()` 反向释放；VM cleanup 失败时停在 `vm_ready`，保留 IO。`Cleanup()` 只在持有资源时读取 IO 的退出码，再清理 VM/IO 和宿主明确配置的退出动作。

`dm_runtime.cc` 的 `VMPhase` 表示公开 API 的进程生命周期，和 adapter 的资源阶段职责不同：

```mermaid
stateDiagram-v2
    [*] --> not_started
    not_started --> running: 首次初始化成功
    not_started --> initialization_failed: 首次初始化失败
    not_started --> shutdown: 未启动即 shutdown
    running --> shutdown: 无活动会话时 shutdown
    initialization_failed --> shutdown: 最终 shutdown
```

初始化只尝试一次；失败的会话仍通过 ERROR/CLOSED 收尾。失败后配置冻结，后续会话获得原失败结果。`shutdown` 是终态，重复调用返回第一次结果。普通 close/reopen 不改变 VM 的 running 状态。

会话层从 `Session::Start()` 阅读：确保 VM → 创建 root/group → `StartRootEntry()` 设置标准库/持久 handle 并启动 main 或业务入口 → make runnable → READY。进入/离开 Dart scope/isolate 的边界留在启动协调函数中。

退出分两层：

1. `Session::Finish()` 停止接收命令，调用 `ShutdownRootIsolate()` 移除通知和持久 handle、关闭 root；等待子 isolate cleanup 后解绑 executor，终止未完成请求，最后发送 CLOSED。等待子 isolate 时让出宿主线程，由最后一个 cleanup 回调唤醒继续关闭。
2. 宿主收到 CLOSED 后从回调之外调用 `dm_runtime_shutdown()`：标记进程终态 → adapter 清 VM 再清 IO → 取消/join watchdog → 排空/join callback。普通会话关闭不走这个入口。

## 锁和线程边界

- `manager_lock`：公开配置/会话预留/进程终态检查；活动会话预留使 VM 初始化互斥。
- `shutdown_lock`：串行化最终 shutdown 和首次结果；join 时不持有 `manager_lock`。
- `Session::lock`：状态、请求、通知及事件入队顺序。Dart 工作和 root 关闭只在绑定 owner 线程执行；尚未启动的会话可直接关闭。
- `registry_lock`：从 Dart 通知取得有生命周期保证的会话引用，不解引用正在退出的 isolate。
- `GroupState::lock`：子 isolate 登记、关闭标记和 cleanup 计数。
- 回调线程不执行最终 shutdown 的 self-join；宿主 wake 不得在 SDK 锁内同步重入 pump/session API。

这些是已有同步协议，重构没有扩大锁区或改变回调线程。完整所有权、失败路径、平台验证和升级检查见仓库的 [初始化与退出流程](../../../docs/DM-RUNTIME-INITIALIZATION.md)。
