# 统一 Dart C SDK：当前设计与实现

2026-12-07 更新：公共嵌入接口已改为 [dm_api.h](DM-EXTENSION-API-DESIGN.md)，复用 Dart API；下文的旧会话/RPC 接口现为内部实现。归档产物改交付 dm_api.h、Dart 公共头文件及 dm_program.h。

更新：2026-12-02。本文替代旧 Kotlin/Swift wrapper 交付方案。用户自行实现各平台和 Godot 等宿主的适配。当前阶段专注完成独立移动 AOT SDK；字节码后置，不计入本阶段验收。当前基线为 stable 3.14.2 AOT，ABI 8 / protocol 4。

Pubspec 驱动构建、Kernel 签名推导、单一合并静态库和 executables 多入口均已实现，配置与设计见 [Pubspec 驱动构建](PUBSPEC-BUILD-PLAN.md)。下文描述当前 ABI 8 实现；最新发布及验证范围见 [当前上下文](CONTEXT.md#最新发布与验证范围)。

新的编译/宿主行为分离约定见 [BUILD-BEHAVIOR-API.md](BUILD-BEHAVIOR-API.md)：共同编译 API 分离入口行为与产物 emitter，统一 C API 分离进程配置、session 上下文及行为预设，exe 专属 host/退出流程可整体切割。此分离已实现；API 调用方不经过 CLI 也能构建标准 main 执行行为。原版 compile exe 按其自身契约维护，dm 专属产品策略不得作为豁免，当前缺口见 [能力审计](EXE-CAPABILITY-AUDIT.md)。

本文描述 dm 专属业务 C SDK，不把业务 AOT 的断言、反射、hooks 和调试限制传播到原工具；原工具按[能力边界](ORIGINAL-TOOL-CONTRACT.md)单独复核。

## 交付物

- 一个公共头文件 `dm_runtime.h`，不暴露 Dart_Handle、Dart 私有 C++ 类型、JNI 或 Apple 类型。
- 每个目标一份 `libdm_runtime.a`：统一 C 实现、官方 VM、所需私有 C++ 支持合并在同一 archive。macOS 使用系统 C++；Android/iOS 的固定 VM C++ 支持不再作为另一份用户库交付。
- `dmr build -buildmode c-archive`：Pubspec 驱动的 Dart 工程 → 单一 `lib<package>.a`，其中包含匹配 runtime、AOT 与 `dm_program_get()` 描述符。没有第二份业务公共头文件。
- `dmr build -buildmode exe`：Pubspec executables + 匹配 runtime + 最小 C 宿主 → **macOS、Android 或 OHOS arm64** 可执行文件。iOS 不提供此交付方式，App 自行链接上述静态库。

构建工具由 Dart 实现，经两阶段自举生成 dm。C++ 命令静态链接，Dart 工具函数直接调用。SDK 产品读取相邻标准库、Kernel 和 runtime 数据；只有 required/tools/bootstrap/ 的种子与自举阶段携带构建输入。不需要外部 Dart SDK、Python 或 gen_snapshot 来使用产品；源码维护构建仍使用宿主 Python/GN/Ninja/CMake 与目标 Xcode/NDK，用户工程依赖由用户 pub get。维护代码位于 dm-offline/dm/，全部生成物位于 dm-offline/build/。

库按目标、固定 Dart 提交和核心源码哈希配对。编译和链接清单记录归档哈希；C API 再验证描述符中的 build ID。不能跨 Dart 版本、目标或构建配置混用。VM 与 AOT 静态链接不等于无系统动态依赖，系统 libc、framework 等仍正常使用。

## C API 与线程

`DmProgram` 是进程固定程序，描述符和 AOT 地址保留到进程退出。`DmSession` 是一个根 isolate 的生命周期。进程同时只允许一个活动 session；关闭后同一程序可用新 executor 重新打开。关闭不会卸载程序、停止宿主 loop 或调用 Dart_Cleanup。

宿主用 `DmExecutorOptions` 提供：

- `wake(context, token)`：线程安全、非阻塞，将数字 token 投递到选定线程。
- `is_current(context)`：确认调用线程归属。
- 可选配对 `retain/release`：保留 context 到 executor 最后销毁。

宿主收到 token 后调用 `dm_executor_pump(token)`。没有 Looper/RunLoop 类型、默认 loop 捕获、UI 线程限制或自动迁移。旧 wrapper 中“省略参数捕获当前 loop”的策略交给调用方。`wake` 在 SDK 锁内执行，禁止内联 pump、回调 session API 或同步等待选定线程；`is_current` 同样不可重入 SDK。过期 token 安全忽略。执行线程改变时拒绝执行，已有 isolate 仍只能在原线程关闭。

核心负责 VM 初始化、会话/队列、每批最多 32 次工作、微任务、消息通知、背压、watchdog、关闭屏障。callback 与 watchdog 各用一个共享 SDK 工作者；根 Dart isolate 只在调用方选择的线程运行。事件 callback 串行，借用 value/message/stack_trace 到函数返回；CLOSED 是最后事件，每个已接受请求恰好一个 REPLY。

启动超时不能中断正在运行的 Dart/FFI。Ready 后宿主停止 pump，关闭也需等待宿主恢复。wake 返回成功并不保证宿主最终执行。不能在 callback 中阻塞等待另一个事件。

根 isolate 未处理异常通过同一 callback 的 `DM_EVENT_UNHANDLED_EXCEPTION` 报告：code=`DM_DART_ERROR`、request_id=0，message 为异常文本，stack_trace 为堆栈（未提供时为空）。默认保持 session 和其他请求存活，不自动重试失败的异步操作、不回滚状态，也不推断所属请求。宿主可在 callback 中调用 dm_session_close；事件字段仅在回调期间有效。诊断文本和堆栈各不超过 1 MiB，过长时截断。终止性的 `DM_EVENT_ERROR` 仍会关闭 session。

bootstrap 使用公开 Dart Isolate.addErrorListener/setErrorsFatal(false) 安装根错误监听，RawReceivePort.keepIsolateAlive=false，不妨碍可执行程序自然退出。直接微任务调用返回的未处理异常由 C 核心补报；仍会继续调度剩余微任务。业务 try/catch 或 Zone 已处理的异常不会重复上报。被调用函数或其返回 Future 的异常仍为对应请求的 REPLY/DM_DART_ERROR，不产生全局错误事件。同程序子 isolate 由 VM 线程调度，继承上下文并归属 session；子 isolate 错误仍遵循 Dart onError/onExit 规则。

## 业务 ABI

`dm_session_send(session, request_id, route, arguments, argument_count)` 是异步、线程安全且在返回前复制输入的提交。支持 null、bool、int64、double、UTF8 和 bytes；输入字符串/字节串合计最多 1 MiB，输出缓冲最多 1 MiB，支持嵌入 NUL。非法 UTF8 在 Dart 解码阶段产生错误 REPLY。pending 限制 1..256，重复 ID 和背压同步拒绝，不产生 REPLY。

根 Pubspec 的 dart_mobile.libraries 将路由映射到 Dart 顶层/static 函数，类型从未优化 Kernel 推导。生成的 bootstrap 直接静态调用函数，支持 0..32 个位置参数、可空基础类型、void/Future 结果和公开 static 方法。零参数用空数组；显式null与省略可选尾参不同。构建期检查真实Kernel签名，拒绝命名参数、泛型和其他对象类型。详见 [类型化调用](AOT-TYPED-CALLS.md)。不支持任意对象图、DTO、流或任意函数名反射。

数据经 Dart_PostCObject 复制进入 VM；FFI function pointer 将结果同步复制回 C，之后 callback 工作者交付结果。字符串/bytes 输出使用注入的 malloc/free 函数指针，不依赖进程符号查找。这是可明确计算的异步与复制成本；尚未实现或测量同步零复制快路，不能宣称零开销。

Dart private API 固定在内部 `dart_adapter.cc`：embedder 初始化、DartUtils::SetupCoreLibraries 和 `_runPendingImmediateCallback`。它们不出现在公共头文件；升级 VM 时必须重新验证。公共 Dart_Invoke 仅用于固定 bootstrap/运行时钩子，不对外开放业务反射。dm 专属业务编译的前端以 `--no-support-mirrors` 拒绝直接/传递 dart:mirrors；runtimeType/dynamic 不因此被禁止。

## 可执行文件

`MainBehavior` 通过 CFE 解析导出的 main 及合法签名；通过 dart:isolate._startMainIsolate 启动。main 不受 C 路由类型限制，不等待返回 Future，以 Dart_HasLivePorts 判断端口/Timer/IO 是否空闲。

`ExecutableEmitter` 链接独立 C host，argv 通过 DmSessionContext 直接传入 typed List<String>，script 使用当前实际可执行路径，业务 argv 不变成 VM flags。host 读取逗号分隔 DART_VM_OPTIONS 后通过 dm_runtime_configure 应用。兼容的 heap/profiler/观测参数支持，冲突的断言/调试/热重载设置拒绝。

独立策略允许 exit()、传播 exitCode，未处理异常打印诊断并退出255；嵌入默认禁止 exit()。行为、上下文和进程配置均公开，host 只使用 dm_runtime.h。CLOSED 后可调用不可逆 dm_runtime_shutdown 清理进程 VM；普通 close 仍允许重开。ArchiveEmitter不合入C main，也可与 MainBehavior 组合。Android为PIE ELF、16 KiB LOAD对齐，仍依赖系统库。

## 验证边界

测试入口为 `dm-offline/dm/test/verify.dart`，记录写入调用者指定的输出目录，不保留历史验收。相同 C 测试覆盖类型与输入生命周期、Timer/异步文件、错误、重复 ID、背压、恰好一次取消/关闭、同程序重开、未 pump 的启动超时、错误线程与过期 token。

最新 macOS 原生、Android API 36 arm64 模拟器和 iOS 27 arm64 Simulator 已运行共同 C 测试；Android NativeActivity APK 与 iOS UIKit Scene App 均通过 Profile/Release 沙箱回归。测试宿主不作为产品 wrapper。iOS 真机 ABI 8 已交叉链接，当前真机离线，未验证真机部署运行。

当前未覆盖：iOS 真机签名沙箱与 16 KiB 真机；Native Assets hooks 尚未支持。首期完成不代表完整生产发布资格。上游 runtime 已恢复 verify_sdk_hash=true；本地 SDK 自己的 build ID/归档哈希检查不替代上游快照兼容检查。Godot 以后直接消费 C API；现在不实现新 wrapper。


## Profile VM Service

Profile 在首次打开 session 前调用 `dm_service_configure(port)`，`port=0` 自动选择 loopback 端口。`dm_service_uri` 复制带认证 token 的 HTTP URI。服务属于进程 VM，session 关闭不会关闭服务；Release 返回不支持。根 isolate 完成 bootstrap 后调用官方 MakeRunnable，继续由宿主 pump 调度。macOS、Android 模拟器与 iOS Simulator 已验证 getVM、getIsolate、getMemoryUsage、getAllocationProfile、getCpuSamples 和 getVMTimeline RPC。这证明协议端点可用，尚不证明已有非空 CPU 采样数据或完整 DevTools UI 兼容。没有 Flutter Inspector、热重载或断点调试。
