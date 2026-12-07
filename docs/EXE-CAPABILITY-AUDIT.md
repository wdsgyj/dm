# AOT 可执行文件能力对照

2026-12-07 更新：公共嵌入接口已改为 [dm_api.h](DM-EXTENSION-API-DESIGN.md)，复用 Dart API；下文的旧会话/RPC 接口现为内部实现。归档产物改交付 dm_api.h、Dart 公共头文件及 dm_program.h。

更新：2026-12-02。基线为 Dart 3.14.2，revision `00891b1a251ec6b56a9819c6e2fedad7a9de5372`。逐项对照官方 CompileNativeCommand、dart2native、CFE 与 standalone runtime 源码；以下为此次落地后的状态。

2026-12-03 原则更新：官方 `dart compile exe` 保留原用法，不能再以“与 dm 既定设计冲突”为包装层限制的豁免。下表记录已实现的 dm 构建/API 能力及旧状态，并非原版全量兼容结论。dm 专属能力边界继续保留，原工具适配器复用时应隔离策略；见[新约定](ORIGINAL-TOOL-CONTRACT.md)和[问题列表](ORIGINAL-TOOL-ISSUES.md)。API 见 [BUILD-BEHAVIOR-API.md](BUILD-BEHAVIOR-API.md)。

## 编译能力

| 官方能力 | dm 对应实现 / 保留差异 |
|---|---|
| 源文件入口 | 公共 BuildRequest.inputFile 支持无 pubspec 的单文件；dmr 继续用工程 executables |
| 已链接 Kernel | 检测 Kernel magic，经 from-dill 编译；不再依赖原源文件存在 |
| 输出路径 | API outputDirectory + outputName；dmr -o 是目录，保留命名约定 |
| defines、条件导入 | API defines / -kflags；探针和最终编译使用相同 product/目标/defines |
| 包配置 | packages / -packages；可自动发现，仍由用户先 pub get |
| frontend verbosity | API verbosity 或 -kflags；全阶段详细日志另由 verbose/-v 控制 |
| 实验选项 | API experiments / -kflags；验证锁定 stable 的 feature/channel/过期状态 |
| depfile | API depfile / -kflags；写最终产物依赖，去除被删 work，纳入 runtime/原生输入；多入口按名称拆分 |
| recorded uses | API recordedUses / -kflags；只由最终前端输出，多入口拆分；尊重锁定版本默认启用的 record-use |
| 前后端附加参数 | kernelFlags/snapshotFlags，或 -kflags/-sflags；受管理的输出/目标/ABI/多 loading-unit 配置拒绝覆盖 |
| 调试信息 | debugInfo/-debug-info；DWARF + 地址堆栈；原生 dSYM/sym 独立保留 |
| 混淆 | obfuscate/-obfuscate；映射与 Dart DWARF 一并保存 |
| 目标 | macOS/Android/OHOS arm64 exe；iOS arm64 为 archive；交叉后端与 runtime 随 SDK 提供，宿主供应 Xcode/NDK/OHOS Native SDK |
| Profile/Release | dm 自行扩展，两档保留；官方 compile exe 无此选择 |
| sanitizer | 上游单文件 exe 仅接受 none；aot-snapshot/build cli 按宿主开放的 sanitizer 另见 R12，不能由 exe 规则统一拒绝 |
| 断言、assets、mirrors | dm 专属 AOT/API 保留限制；原工具不能据此统一拒绝，按上游命令语义和真实 runtime 能力 review，见 R03/R04/R11 |
| 官方 exe 命令 | dm dart compile exe 适配原版选项、文件输出语义和状态码；通过公共 build API 完成，dmr 保留自身规范 |

共同编译设置为 compile invocation、no-embed-sources、单程序静态 AOT。dm 不采用官方“runtime 文件追加快照”的打包方式，而是将 AOT 对象与匹配 runtime 静态链接。失败保留 work 和阶段日志，可重试覆盖该程序 work。

## 原缺失 R1–R8 的处理

| 项目 | 落地实现 |
|---|---|
| R1 子 isolate | 同 AOT 内 Isolate.spawn / Isolate.run 使用 VM 工作线程；初始化 dart:io/上下文，绑定 session，关闭根时终止剩余子 isolate并等待 cleanup |
| R2 main 发现/参数 | CFE 导出命名空间检查，支持转导出及官方合法参数形态；不受 C 路由基础类型限制 |
| R3 main Future | 直接经 dart:isolate._startMainIsolate 启动，不 await main Future；没有活动端口的未完成 Future 不阻止退出 |
| R4 运行上下文 | DmRuntimeOptions 设置进程身份/VM 参数，DmSessionContext 设置 script/package URI 和启动参数；exe 使用当前真实路径 |
| R5 异常详情 | REPLY 和全局错误都通过 DmEvent.message/stack_trace；嵌入默认保留 session，独立 host 输出诊断并映射 255 |
| R6 最终清理 | session close 与不可逆 dm_runtime_shutdown 分离；独立 host 在 CLOSED 后清理 VM/IO；VM 初始化失败回收 IO |
| R7 VM/Profile | 公共 runtime/service 配置；兼容 VM flags、网络/微任务 profiling、服务信息和 stdout/stderr 订阅；独立 host 解析 DART_VM_OPTIONS |
| R8 argv/退出 | typed List<String> 启动参数，不经 JSON 或业务 send 容量；独立/嵌入策略和产物退出权限显式区分 |

`standalone.c` 是可移除 C 宿主，仅依赖公共 dm_runtime.h。ArchiveEmitter 不合入该 main。共同 core 实现进程配置、事件调度、子 isolate和清理；调用方不需要私有 Dart 接口。

ABI 升至 8，内部 protocol 升至 4。所有旧业务静态库/宿主必须使用同次 SDK 重建，不能混用。

## 验证范围与限制

默认 tools 组覆盖 CLI 和直接公共构建 API；AOT 组覆盖四目标双档归档、macOS 执行，并可指定 Android 模拟器和 iOS Simulator 执行。纯 C main 宿主证明入口/上下文/子 isolate/清理不依赖 CLI。Profile VM Service 测试实际发出 getVM 请求；Dart 符号测试使用同次 DWARF 解析实际错误 PC。

本节 dm 专属业务 runtime 不支持另一个 AOT 程序/Isolate.spawnUri 动态加载、Native Assets hooks、mirrors、断点或热重载；不承诺关机执行所有 Finalizer。不扩展一期 C 路由到任意对象、构造函数或命名参数。iOS 真机当前离线，交叉链接和 Simulator 测试不能代替真机签名沙箱验收；16 KiB 真机仍待验证。

本清单不代表整个 dartdev 工具集已完整接入。原工具命令覆盖情况仍见 [COMMAND-LINE.md](COMMAND-LINE.md)。


## 已实现的运行配置、差异验收与官方入口

1. 运行配置：统一 C API 增加证书文件/缓存、TLS 评估、socket 短读写、文件监听延迟、确定性 IO 并发、namespace、退出限制、core dump、加载日志、根 isolate 标识、服务端口回退/不自动监听、运行时包 URI 初始化、可执行参数及退出清理/depfile。`dm_runtime_configure_arguments` 与有类型的 `DmRuntimeOptions` 共用同一配置路径；默认宿主仅切分环境变量，不再独立实现这些设置。ABI8/protocol4，全部静态库和宿主需同次重建。
2. 差异验收：test/exe_runtime_options.json 分类锁定 main_options.h 的全部 44 项声明；升级新增/删改选项会使测试失败。test/verify_exe_compatibility.dart 用锁定的官方 standalone driver 和原版 Mach-O 包装源码生成独立参考程序，比较 argv、Future/Timer、子 isolate、进程、信号、IO、异常、退出、包配置、证书信任和 VM 选项；地址/随机日志 isolate ID 不做字节一致承诺。另验证纯 C 自定义宿主及 Profile 端口占用后的实际回退。Android 模拟器执行两档相同行为，iOS 继续检验共同归档核心。
3. 官方命令入口：`dm dart compile exe` 复用 `package:dm/build.dart`，不调用外部 Dart 编译工具；源文件、Kernel、默认/指定文件名、defines、精确符号路径、depfile/recorded uses、额外参数和混淆均纳入验证。`ExecutableEmitter(outputFile: ...)`、`BuildRequest.debugInfoFile/obfuscationMapFile` 也公开给 API 使用者。

业务 runtime 不自动启动 pause/debug/hot reload、额外 AOT 模块、JIT 快照或外部 DDS/DevTools/Observatory/DTD；Profile 的运行时选项仍只配置进程内 VM Service，请求自动启动配套服务器的运行时选项仍明确拒绝。SDK 现另行提供 dart development-service/devtools/tooling-daemon/debug-adapter 等官方服务命令及完整 DevTools Web 资源，可显式连接目标 VM；这不改变业务 runtime 的选项边界。官方 Product 下无效的配套服务开关保持无操作；AOT 下的编译器内部开关不据此承诺 JIT 行为。上述范围属于明确边界，不能表述为整个 dartdev 工具集兼容。
