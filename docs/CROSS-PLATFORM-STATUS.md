# 测试范围与平台状态

固定 Dart3.14.2，ABI8/protocol4。测试源码统一在 `dm-offline/dm/test/`，入口和用法见该目录README。构建与测试结果是可删除产物，不保留历史验收记录；当前产物是否通过以重新执行结果为准。

截至 2026-12-02，最新发布为 `dist/2026-12-02_13-57-47-501/dart-sdk/`（相对 `dm-offline/`），默认八组验收均通过。该次验收在 macOS 执行，移动目标交叉构建/链接，OHOS 为 `device_execution=false`。3.14.2 升级另有 Android/iOS Simulator 的 Profile/Release 四组应用运行通过，但使用的 dm 二进制哈希与最新发布不同；不能将其视为最新 SDK 的设备重验。发布身份、报告路径及已有模拟器运行范围见 [当前上下文](CONTEXT.md#最新发布与验证范围)。

| 范围 | 测试入口 | 平台 |
| --- | --- | --- |
| 多包库、双档runtime、最终链接、混淆/DWARF、FFI、回调、参数拒绝 | test/verify.dart | 四目标交叉构建；macOS执行，Android/iOS Simulator可指定设备执行 |
| C类型、异步、全局异常、生命周期、服务RPC | test/verify.dart和test/app_check.dart | macOS、Android模拟器、iOS Simulator；真机待验证 |
| 原宿主示例和业务程序 | dm/native/test/typed_calls.c、test/fixtures/business | 已转为断言/执行测试，纳入verify.dart |
| 独立程序argv/Timer/exit/异常/FFI | test/verify.dart | macOS和Android |
| 同进程前后端/JIT/AOT、Pub、JS/Wasm、多模块优化 | test/verify_tools.dart | macOS宿主 |
| 官方 exe 命令、44项运行选项分类、官方运行器差异、公共 C 配置 | test/verify_exe_compatibility.dart（tools组） | macOS宿主 |
| dmr test 的真实 AOT 套件、双档runtime、筛选/报告/退出码/workspace/缓存覆盖回收/并发锁 | test/verify_aot_test.dart（tools组） | macOS arm64宿主 |
| 内存 Kernel 管线、选择器、报告目录与测试缓存 | test/verify_kernel_pipeline.dart、test/verify_pipeline_options.dart（tools组） | macOS宿主；管线交叉构建需显式启用 |
| 字符串/字节序列转换、常量语义边界与报告 | test/verify_constant_obfuscation.dart（tools组） | macOS宿主；交叉构建需显式启用 |
| Dart AOT 堆栈还原与 .dmsym 完整性 | test/verify_symbolize.dart（tools组） | macOS宿主 |
| macOS 子进程相对路径、workingDirectory 与 PATH | test/verify_process_paths.dart（tools组） | macOS宿主，JIT / Release AOT / Profile AOT |
| 独立程序运行选项、namespace、socket/watch、子isolate、信号和退出 | test/verify_exe_android.dart（指定Android设备时随aot组执行） | Android模拟器、双档runtime |
| OHOS exe、pubspec多入口、公开构建API、flags、符号与运行/退出 | test/verify_exe_ohos.dart（ohos组） | OHOS ARM64模拟器shell、双档runtime |
| OHOS静态嵌入、业务调用、FFI回调和Profile服务 | test/verify_ohos.dart、test/verify_ohos_app.dart | OHOS ARM64交叉链接与normal_hap应用进程 |
| 搬移/只读SDK、符号、无重复内嵌数据 | test/verify_sdk_layout.dart | macOS宿主 |
| 最小种子独立编译 | test/verify_minimal.dart | macOS宿主 |
| 禁网/空缓存自举和最终SDK运行 | test/verify_offline.dart | macOS宿主 |
| 上游归档/vendor源码完整性和patch | test/source_integrity.py、test/upstream_patches.py | 源码层检查 |
| 断点续建、发布恢复与稳定源码版本提示 | test/offline_resume_test.py、test/stable_version_test.py（patches组） | 模拟编译产物/网络响应；不替代真实 SDK 验收 |

共同C套件覆盖ABI/buildID、单session、UTF8/bytes/NUL/输入复制、Timer/异步文件、非法类型/UTF8、可选与nullable/Future、重复ID/背压、一次回复、CLOSED最后、未处理异常出口与继续调用、回调关闭/同程序重开、超时/错线程/过期token。

Profile RPC检查getVM/getIsolate/getMemoryUsage/getAllocationProfile/getCpuSamples/getVMTimeline的可用性和返回，不承诺完整DevToolsUI或非空CPU采样。runtime静态库保留优化后的原生DWARF，最终映像dSYM/ELF符号匹配通过测试验证。

Android使用模拟器，iOS真机当前离线，签名部署和真机运行未验证；模拟器或ELF16KiB对齐检查不能替代真机/16KiB设备验收。Native Assets hooks、任意对象/构造/实例/命名参数C调用尚未支持；同程序业务子isolate已支持；普通FFI保留，字节码后置。

Windows 不在支持范围内。
