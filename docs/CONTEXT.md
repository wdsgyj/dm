# 当前有效上下文

更新：2026-12-02。本文汇总当前源码、最新发布和现存验收记录；功能细节以链接的专题及实现为准。构建与测试记录均为可删除产物，清理后不要求保留历史副本。

## 最新发布与验证范围

唯一维护源码工程为 `dm-offline/`，设计说明在 `docs/`；旧 Go/Godot 工程属于父工作区，当前不触碰。

| 项目 | 当前记录 |
| --- | --- |
| 最新已发布 SDK | `dm-offline/dist/2026-12-02_13-57-47-501/dart-sdk/` |
| Dart 基线 | 3.14.2，revision `00891b1a251ec6b56a9819c6e2fedad7a9de5372` |
| C ABI / 内部协议 | ABI 8 / protocol 4 |
| `bin/dm` SHA-256 | `61be94e757aa82d032dcd573ca813dda8ccb2d4b6f31cc3b6571fc6c745d20ac` |
| `bin/dm` 大小 | 136,546,176 bytes |
| 发布索引 | `dm-offline/build/metadata/publication.json` |
| 发布时的详细记录 | `dm-offline/build/metadata/distributions/2026-12-02_13-57-47-501/` |
| 默认验收汇总 | `dm-offline/build/tests/default/verification.json` |

发布的 `package.json` 与默认验收汇总记录同一 dm 哈希，source、patches、smoke、tools、aot、layout、minimal、ohos 八组均通过。最新产品已包含命令帮助与简写、`.dmsym` / `dmr symbolize`、混淆默认值、Kernel pipeline 选择器和报告、工具链自动发现，以及 3.14.2 的 macOS 子进程路径修复。此前 `build/tests/pipeline-options/dart-sdk/`、`dmsym-sdk/` 等临时 SDK 不再作为当前入口。发布完成后 `build/sdk/` 已删除，使用上述 dist 目录。

3.14.2 升级先从新源码重建原生模块，记录在 `build/metadata/distributions/2026-12-02_12-44-09-792/source-build.json`；最新发布的 `source-build.json` 记录 `native_commands_reused=true`，复用同一新源码锁和维护输入下已校验的原生命令归档，不表示再次全量编译所有命令。构建阶段及验收组是否复用由 `build/metadata/resume/` 的内容指纹记录。

最新默认验收包含 macOS 实际执行、四目标双档 AOT 构建及 OHOS 双档 archive/exe/FFI 最终链接，OHOS 报告为 `device_execution=false`。3.14.2 升级另有 Android ARM64 和 iOS ARM64 Simulator 的 Profile/Release 四组应用运行通过，记录在 `build/tests/upgrade-3.14.2-devices/verification.json`；其 dm 哈希为 `c58df0a79ad1cbe7ab5a5791c729e48e37028b77fb662e92930bd6dba7cbcd0c`，与最新发布不同，不能写成最新二进制重新完成设备验收。此前 OHOS 模拟器执行发生在 2026-11-28，亦不替代最新版本的设备运行。

iOS 真机签名和运行、16 KiB 真机、OHOS 真机签名/安装及长时间压力测试仍待验证。当前 macOS 子进程路径回归运行于 macOS 27.2.1，不能替代上游问题涉及的 macOS 26 之前系统验证。更多范围见 [平台状态](CROSS-PLATFORM-STATUS.md)和 [OHOS](OHOS.md)。

## 工程与构建

离线工程的维护输入为 `build.sh`、`dm/`、`required/`；中间、临时及测试产物进入 `build/`，最终 SDK 进入 `dist/<构建日期时间>/dart-sdk/`。`dm/pubspec.yaml` 是标准 workspace 根，成员为 `packages/dm_build` 和 `packages/dm_constant_obfuscation`；全部 C/C++ 维护代码集中在 `dm/native/`。Dart 标准 `.dart_tool` 目录保留。

默认流程：最小种子 → Stage1 → 锁定源码重建原生模块 → Stage2 → `build/sdk/` → 默认八组验收 → dist 发布。`--reuse-native` 复用锁定上游归档并重编当前 C API 核心；`--resume` 按输入和产物内容指纹复用成功阶段和验收组，两者可组合。没有阶段记录的旧构建先保守执行一次；发布成功后输入未变的续建不会重复发布。发布先在 `build/publish/` 暂存，成功后移入 dist 并删除中间 SDK；失败保留构建状态和原生对象缓存。见 [断点续建](BUILD-RESUME.md)。

`./build.sh` 默认尝试查询官方 Dart SDK 最新稳定源码版本，最长等待 6 秒；只提示，不切换源码或依赖，查询失败继续构建。`--check-version` 仅检查版本，不需要完整构建工具链；`--skip-version-check` 跳过查询以完全离线构建。自动升级流程尚未实现。

`./build.sh clean` 单独执行，删除整个 `build/`（含缓存、测试产物、模拟器数据和续建记录），保留源码、`required/` 和 `dist/`。不需要 Python、平台工具链或网络；执行前停止构建和使用该目录的模拟器，清理后重新构建。

离线构建无需代理。版本查询和上游维护下载使用调用进程的标准 `https_proxy` / `HTTPS_PROXY`、`no_proxy` / `NO_PROXY`，无内置本地代理地址，不再读取 `DM_PROXY`。维护下载不属于常规离线构建；后者设置 `DM_OFFLINE=1`，依赖缺失时报错而非下载。使用与迁移说明见 [维护工程](../dm-offline/dm/README.md)。

宿主为 macOS arm64；完整 Xcode、Android NDK、OHOS Native SDK、Git、Python >=3.10、Ninja >=1.12、CMake >=3.16.3 使用宿主安装，GN 固定携带。默认及 `--reuse-native` 均预检完整 Xcode、三个 Apple SDK、NDK 和 OHOS Native SDK；复用模式跳过 GN/Ninja/CMake 与维护用 LLVM 检查。缺失、版本或配置问题逐项报告安装/修复方法，不自动安装。

源码锁定 Dart 3.14.2、Binaryen 133 revision `1c0c9f3836e858e01c4f94ac2e5a936d16a6ba1d`，另有 29 份 DEPS 依赖，共 30 份依赖源码归档。`required/sources.lock.json` 保存提交及归档哈希，`required/metadata/upstream.json` 保存版本，`required/metadata/vendor.json` 保存 121 个依赖包的原始路径、离线元数据与文件哈希。依赖源码在 workspace 阶段还原至 `build/vendor/`，required 不重复保存展开副本。当前 `required/offline.json` 索引 236 项输入；维护文件修改后同步其中对应哈希。无全局代理配置修改。

五份 Dart 工具 patch 覆盖 9 个文件，OHOS 的 `dart-runtime` 组件另有一份 patch 覆盖 3 个 GN 文件；Binaryen 有一份成功退出改返回 patch。补丁严格校验基线、patch 和输入/输出哈希，仅应用到构建副本，不改写原始归档。独立 C++/Dart 适配、生成配置及升级检查见 [patches README](../dm-offline/required/patches/README.md)。源码构建身份记录实际维护代码与 patch 哈希。

Bootstrap 种子当前 99,069,536 bytes，约 94.5 MiB；链接资源为 `required/tools/bootstrap/resources.tar.xz` 与 `resources.json`，构建时解包到 `build/resources/bootstrap/`。资源包含五目标双档 runtime 和十一个原生命令静态库，原生 DWARF 保留；两份重复 platform Kernel 从标准路径恢复，两个未使用的内部头文件不收录。SDK 产品通过 `-link-tools` 构建，不含 `__dm_resources`，直接读取相邻 SDK 数据；产品及用户业务构建不需要维护端 Python/GN。

`dm/tool/offline.dart --out <新目录>` 从当前工程导出无构建/测试产物的离线副本，不依赖外部 projects/toolchains 或独立 SDK 副本。`tool/prepare.dart` 默认使用 `build/native/`，完整构建由 `DM_ROOT` 明确传入。详见 [离线自举](BOOTSTRAP-SDK.md)和[维护工程](../dm-offline/dm/README.md)。

## 公共构建 API 与产物

官方 `dart compile exe` 支持且不与既定产品设计冲突的能力均由公共 API 承接。`package:dm/build.dart` 提供有类型的 `BuildRequest`、`MainBehavior` / `ExportBehavior` 和 `ExecutableEmitter` / `ArchiveEmitter`，独立于 CLI 解析。支持源文件或已链接 Kernel、defines、实验、depfile、recorded uses、三组 flags，以及精确输出/符号路径。`MainBehavior` 可与静态库组合，自定义 host/emitter 可复用公共编译链。见 [行为 API](BUILD-BEHAVIOR-API.md)和[能力审计](EXE-CAPABILITY-AUDIT.md)。

目标为 macOS、Android、iOS 真机、iOS Simulator、OHOS 的 arm64；`exe` 支持 macOS/Android/OHOS，iOS 使用 `c-archive`。五目标双档 runtime 和八套 snapshot 后端默认交付；所有后端运行在 macOS arm64 宿主，OHOS 使用 Linux ARM64 生成后端，iOS Simulator 复用 iOS 生成后端但使用独立链接 ABI。OHOS 的 `Platform.operatingSystem` 为 `linux`，系统 ABI 为 OHOS musl，不使用 Android Bionic。

`dmr` 和公开 `BuildRequest` 自动发现工具链，不接受 NDK/OHOS/Xcode 路径参数；旧 `-ndk`、`-ohos-sdk` 显式报错。Android 先查 `ANDROID_NDK_HOME` / `ANDROID_NDK_ROOT`，再查 `ANDROID_HOME` / `ANDROID_SDK_ROOT` 及默认 SDK 下按数字版本选择的最新完整 NDK；OHOS 查 `OHOS_NATIVE_HOME` / `OHOS_NDK_HOME` / DevEco 默认目录；空值忽略、无效路径回退。Apple 遵循 `DEVELOPER_DIR` / `xcode-select`。维护入口 `build.sh --ohos-sdk` 仍保留可选覆盖；它与产品命令的参数边界不同。完整规则见 [命令规范](COMMAND-LINE.md#工具链自动发现)。

业务静态库包含 AOT、匹配 runtime、C 核心和必要 C++ 支持；不单独交付业务 AOT 库。Profile/Release 均优化，业务 assert 关闭，runtime 保留原生 DWARF；最终链接后 Apple 生成匹配 UUID 的 dSYM，Android/OHOS 生成匹配 build ID 的 `.sym` 后 strip。`dmr build` / API 默认 Release 开启名称混淆、Profile 关闭，可显式覆盖；混淆或请求 debug info 时默认将 Dart DWARF 和可选混淆映射打包为 `.dmsym`。官方 `dart compile exe` / `build cli` 保留其默认行为，精确符号路径使用 raw 格式。

长期分析资料在 `analysis/<程序>/`，配套符号在 `symbols/native/` 与 `symbols/dart/`，日志在 `logs/`，`work/` 成功清理、失败保留。索引按哈希对应最终产物；静态库没有宿主最终链接图，不复制整套 runtime 或临时对象。公共 API 可关闭 `retainAnalysis`，官方临时适配器不保留长期分析物料。SDK 自身分析只进入维护记录；体积分析命令尚未实现。见 [构建分析物料](BUILD-ANALYSIS.md)。

## Kernel pipeline 与常量混淆

公开 `build(..., pipeline: KernelPipeline(...))` 接受有序 `FutureOr<Component> Function(Component, KernelTransformContext)` 阶段，运行于 CFE 常量求值/模块转换之后、VM 全局转换/TFA/裁剪及后端混淆之前。每个程序仅在最终编译执行一轮，签名探测不执行；支持已链接 Kernel、修改或替换 Component，每步验证结构，错误携带阶段名并阻止后端继续。回调按次调用传入，无全局 hook。维护者负责语义、入口/桥接签名和引用关系；独立 AOT 构建驱动需链接相应原生后端。

内置扩展在 `dm/lib/src/pipeline_extensions.dart` 注册。`dmr build/test -pipeline=+constant-obfuscation` 启用，`-pipeline=-constant-obfuscation` 关闭；裸名也表示开启，可重复或逗号分隔，同名最后生效，未知/空名提前报错。Release/Profile 均默认关闭，与后端名称混淆独立。`BuildRequest.pipelineExtensions` 使用同一规则；内置按注册顺序执行，再执行显式阶段，重名拒绝；关闭内置不影响显式阶段。无 CLI 动态插件加载。见 [编译 pipeline](BUILD-PIPELINE.md)。

独立 workspace package `dm_constant_obfuscation` 仅依赖锁定 Kernel API，支持 UTF-16 字符串和字节范围 0..255 的只读/可变列表及相关 typed-data 输入。XOR/xorshift32 掩码默认使用 `Random.secure` 逐载荷 seed，也可用固定 seed 重现。恢复逻辑及 import 关系直接注入 IR，不需业务 runtime package；每个 isolate 惰性恢复并缓存，可变列表每次复制。恢复函数 never-inline，避免调用点折回明文。

支持 strings/bytes 开关、长度下限、库筛选与报告回调。注解、默认参数、switch/模式、const 构造器及相关实例字段、嵌套 const 对象/集合等保持常量语义；不保证转换值与未转换 canonical 常量 `identical`，保留上下文仍可能含明文。混淆可逆，首次恢复与可变列表复制有随长度增长的开销。完整范围见 [package README](../dm-offline/dm/packages/dm_constant_obfuscation/README.md)。

持久报告位于 `<输出>/pipeline/<package>/<程序>/`，由 `context.outputDirectoryForPackage` 提供目录，按程序重建，关闭扩展也清理旧报告；manifest 记录相对路径与 SHA-256。常量混淆输出 `report.json` / `report.txt`，逐 IR 常量叶子或整段字节记录 URI/行列、转换/保留原因与位置精度；嵌套 DAG 使用外围位置，缺失坐标为 null。统计全体和字符串/字节候选两种比例，不含明文/密钥，不统计 SDK 与生成恢复库；不是源码字面量计数或最终明文残留证明。`dmr test` 的有效扩展状态及报告纳入缓存校验、复用和替换。

## 命令、符号与开发服务

原工具统一 `dm <tool> <原参数>...`，SDK 的 dart/dartvm/dartaotruntime/utils 脚本仅转发；专属命令为 `dmr ...`，等价 `dm run ...`，使用单减号选项，透传选项保留原语法。顶层 `dm compile/pub/format/analyze/文件` 别名已移除。支持 `dmr help <命令>` 和命令自身帮助，固定简写为 `b=build`、`t=test`、`g=gen_snapshot`、`a=analyze`、`f=format`。analyze/format 复用官方命令；`dm gen_snapshot` 保留原版 macOS arm64 Release CLI，只有 `dmr gen_snapshot` 解析目标与档位选择。

`dmr symbolize -d <同次构建的.dmsym>` 支持文件、stdin 或 `-text` 输入，默认 stdout，可用 `-o` 原子写文件，`-v` 仅写 stderr。官方 `native_stack_traces` 0.7.0 编入 dm，无外部解码工具、Flutter 或网络依赖；保留原文和未识别帧，支持可选内部帧。必须保留完整堆栈头并选择同次构建的符号包；双方提供 build ID 时校验，不处理 C/C++ 崩溃。用法错误退出 64，IO/符号/解码错误退出 1；禁止覆盖输入及符号文件，包括符号/硬链接别名。

`.dmsym` v1 使用 ZIP32（Deflate/Stored），包含 `manifest.json`、`program.dwarf` 和可选 `obfuscation.json`，记录版本、目标/档位、Dart revision、程序/runtime 身份、最终产物及成员哈希。内存解压校验 CRC、长度、SHA-256、成员及版本，不接受单独 DWARF/JSON；校验和不是签名。符号索引只登记本次实际输出；同名重建替换包，旧零散符号和用户文件不自动删除。SDK 自身也保留 `.dmsym`。

工程命令 create/fix/migrate/doc/info/test、compile 六种公开格式及隐藏 js-dev、CLI build/install/installed/uninstall、run/analyze/全局选项均接入锁定官方 dartdev。run/resident compiler 使用同一个 dm 的内部 frontend-server，Product JIT 缓存拒绝不兼容宿主。analyze 使用官方 LSP，analytics 复用 DartdevRunner 生命周期。官方 `dart test` 保留用户工程 package:test/JIT 流程并启用测试断言。托管包和特殊路径使用 `Uri.file` 避免 URI 转义错误；安装测试隔离 `DART_DATA_HOME` 与 Pub 缓存。

language-server、debug-adapter（含别名）、devtools、development-service、tooling-daemon、mcp-server、compilation-server start/shutdown 均已集成。DevTools UI 2.61.0 / devtools_shared 来自锁定 CIPD revision `85f945ac99379d64d4df6f67d9b011e4cc418e7e`；MCP 固定内置 dart_mcp_server 1.2.2 / dart_mcp 0.5.2。DDS 通过 patch 注入已链接 DTD isolate；其他内部服务运行同一个 dm。SDK snapshot 标准路径为受识别的分派脚本，不释放工具可执行文件。工具覆盖和边界见 [命令规范](COMMAND-LINE.md)及[进程内工具](OFFLINE-AND-SDK-TOOLS.md)。

## C API、宿主与生命周期

一个公共头 `dm_runtime.h`，每进程固定一个 AOT 程序、同时一个活动根 session；close 不卸载 VM 或停止宿主循环，同程序可重开，不可逆 `dm_runtime_shutdown` 单独执行。活跃根 isolate 固定在线程，后台子 isolate 由 VM 工作线程调度、归属 session 并在关闭时清理。executor 的 wake/is_current 禁止重入、内联 pump 或阻塞等待；callback 串行，过期 token 安全忽略。

`dm_session_send` 支持 0..32 个位置参数、可空 bool/int64/double/String/Uint8List 和尾部可选参数，返回另支持 void/Future。输入复制，输出借用到 callback 返回；每个已接受请求恰好一次 REPLY，CLOSED 最后。根 isolate 未处理异常通过 `DM_EVENT_UNHANDLED_EXCEPTION`（request_id=0）报告 message/stack，默认 session 继续；请求异常保留在对应 REPLY。

main 经官方 `_startMainIsolate` 启动，不等待无活动端口的 Future；独立 host 等待 Timer/端口/IO 空闲后退出，支持 exit/exitCode，嵌入默认禁止 exit。`standalone.c` 只使用公共头，切分 `DART_VM_OPTIONS` 后交给公共 runtime 配置；`ArchiveEmitter` 不合入 C main。Profile 首次 session 前可配置进程内 VM Service，URI 含认证 token，session 关闭后服务保留；Release 不支持。六类 RPC 通过不代表完整 DevTools UI 或非空 CPU 采样。业务 runtime 仍拒绝自动启动配套 DDS/DevTools/DTD，SDK 的显式服务命令单独提供。

根 Pubspec 的 `dart_mobile.libraries` 声明顶层/static 路由，签名从 Kernel 推导；不用 exports.json 或手写 parameters/returns，依赖工程声明不自动合并。标准 `executables` 驱动 exe 多入口。普通 FFI 和同程序业务子 isolate 保留；不支持 mirrors、Native Assets hooks、断点、热重载、动态加载另一个 AOT 程序或任意对象/实例/命名参数 C 调用。Flutter 只参考，字节码后置，不支持 Windows。宿主自行适配平台语言与事件循环，不交付 Kotlin/Swift/JNI/Looper/RunLoop 或 Godot wrapper。详见 [C SDK 设计](C-SDK-DESIGN.md)。

## 测试与后续工作

SDK 维护测试入口在 `dm/test/`，Dart fixtures 和 C/平台宿主分别在 `dm/test/fixtures/`、`dm/native/test/`，无独立示例目录；fixtures 复制到 `--out` 后再执行 Pub/编译。维护测试结果统一进入 `build/`，不随源码导出。默认 tools 已覆盖 Kernel pipeline、选择器/报告、常量混淆、堆栈还原、macOS 子进程路径与各官方命令。Python patches 组包含断点续建、稳定版本查询、宿主预检、资源包与依赖还原回归；版本查询测试使用模拟响应，不访问网络。

`dmr test` 面向用户工程：JIT 调度 package:test/test_core，各套件通过公共 API 编译为独立 AOT 程序，用 loopback TCP 官方协议执行。仅支持 macOS arm64 宿主，assert 关闭、expect 正常。默认 `<工程>/build/dmr-test/`，`current/` 仅保留最新运行信息，`suites/<URI哈希>/` 每个测试文件仅一版；内容/传递依赖/配置/工具链/档位/扩展状态决定缓存，命中仍执行测试。损坏或失效重编译覆盖，删除源测试回收，输出目录锁串行，临时目录执行后清理；不支持 coverage、浏览器、断点或预编译输入。

手动重跑默认验收时，从离线根目录令 `DM_SDK` 指向已发布 SDK，执行 `"$DM_SDK/bin/dart" run build/workspace/test/run.dart --out build/tests/recheck`；Android/iOS 模拟器、应用和 OHOS 设备执行需显式选择。`verify_offline.dart` 检查禁网、空 Pub 缓存与禁止 SDK helper 执行下的自举，`--forbid-read` 可指定外部禁读目录。纯 Python 源码完整性入口为 `python3 -B dm/test/source_integrity.py`。具体操作见 [测试说明](../dm-offline/dm/test/README.md)。

仍待完成：自动上游升级流程、体积分析命令、iOS/16 KiB/OHOS 真机范围验证，以及带版本/大小的原生命令函数指针表。后者计划替代 NativeCommands 的 `DynamicLibrary.process()` / dlsym，减少内部符号导出；业务 FFI 的显式名称导出仍保留。上述项目不能因已有交叉构建或模拟器通过而计为完成。
