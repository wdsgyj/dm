# 测试保障

测试源码、测试数据和最终产物的校验脚本统一在本目录。没有独立的示例目录。
`fixtures/` 是 Dart 用例，`../native/test/` 是 C/平台测试宿主。脚本先把用例复制到指定输出目录，再执行 Pub 和编译；不在 test/ 中生成 package_config、lock、库、程序或日志。

以下命令均从离线工程根目录执行。build.sh 自动完成默认测试并发布到 dist/，成功后删除 build/sdk；如需手动重跑，使用新的测试输出目录。脚本及依赖由 build/workspace/ 提供，维护源码保持干净：

```sh
./build.sh
# 替换为本次构建输出的日期时间目录
export DM_SDK="$PWD/dist/<构建日期时间>/dart-sdk"
export TMPDIR="$PWD/build/tmp/"
"$DM_SDK/bin/dart" run build/workspace/test/run.dart --out build/tests/recheck
```

默认包含 source、patches、smoke、tools、aot、layout、minimal、ohos；aot 组默认交叉构建 macOS/Android/iOS/iOS Simulator 四目标双档，并在 macOS 执行。OHOS 由默认 ohos 组校验，缺少 runtime 或后端时拒绝组装和发布 SDK。
`dmr test` 是面向用户工程的 AOT 测试命令，与本目录用于校验 SDK 的 `test/run.dart` 入口不同。其默认输出 `<工程>/build/dmr-test/` 使用固定 `current/` 与 `suites/` 缓存：每个测试文件只保留一版编译产物，命中后仍执行测试，失效重编译覆盖旧版；具体失效、清理和并发规则见 [命令规范](../../../docs/COMMAND-LINE.md#测试)。

本目录校验脚本的所有结果均写入 build/ 下的 `--out`，属于可删除产物，不随工程复制或归档。测试源码中的预期值是断言，不是历史验收记录。

```sh
# 验证已发布的 SDK（替换实际日期时间目录）
"$DM_SDK/bin/dart" run build/workspace/test/verify_dist.dart \
  --sdk "dist/<构建日期时间>/dart-sdk" --resources build/resources/bootstrap \
  --verification build/tests/default --out build/tests/distribution
# 仅 macOS 回归
"$DM_SDK/bin/dart" run build/workspace/test/run.dart --suite aot --no-cross --out build/tests/macos
# Android/iOS 模拟器运行（应用测试每个平台都检查 Release/Profile）
"$DM_SDK/bin/dart" run build/workspace/test/run.dart --suite aot,android-app,ios-app \
  --android-device emulator-5554 --ios-simulator booted --out build/tests/devices
# 离线自举检查：从工程 build/ 尚未存在的状态开始，或明确使用 --resume
"$DM_SDK/bin/dart" run build/workspace/test/verify_offline.dart --project . --out build/tests/offline --resume
# 完整源码自举慢；仅验证自举链时可明确复用固定原生归档
"$DM_SDK/bin/dart" run build/workspace/test/verify_offline.dart --project . --out build/tests/offline-fast --resume --reuse-native
# 原版 SDK 布局审计为可选项，参考 SDK 由调用者提供
"$DM_SDK/bin/dart" run build/workspace/test/run.dart --suite audit --reference /path/to/official-sdk --out build/tests/audit
```

自举测试可以由任意现有兼容 dm 启动（脚本位于 dm/test/ 时传 --packages=build/workspace/.dart_tool/package_config.json），不要求待测 build/sdk 已存在。`--forbid-read <目录>` 可重复指定要禁止构建读取的额外源码或工具目录；沙箱始终禁止网络、SDK helper 可执行文件并使用空 Pub 缓存。移动整个离线目录后，路径按当前工程解析。

| 入口 | 检查范围 |
| --- | --- |
| `source_integrity.py` | 初始文件/归档哈希、从锁定源码重建依赖内容并核对逐文件哈希、test/ 无产物 |
| `vendor_sources_test.py` | 依赖源码还原、pubspec/许可证保留、损坏/缺失/越界拒绝；随 patches 组执行 |
| `bootstrap_resources_test.py` | 压缩包往返、可复现打包、损坏拒绝、路径越界/符号链接拒绝和旧资源保留；随 patches 组执行 |
| `offline_resume_test.py` | 构建阶段哈希、失败恢复、验收组复用、测试改动隔离、产物损坏、工具链变化、并发锁、SDK 恢复与发布中断；随 patches 组执行 |
| `host_preflight_test.py` | 缺失/旧版工具汇总、Xcode 初始化与 SDK、NDK、超时、复用模式跨平台依赖和缺失 Python 时提前停止；随 patches 组执行 |
| `upstream_patches.py` | 正常应用、错误输入、原树不变、重复构建、离线基线和缓存身份 |
| `smoke.dart` | 多包静态库、完整 AOT 可执行程序及执行结果 |
| `verify.dart` | 四目标双档库/最终链接、C 类型与生命周期、FFI/回调、服务 RPC、混淆、Dart 符号包内容/哈希/产物身份与原生符号、参数/反射拒绝；原宿主示例转换为断言测试 |
| `verify_original_baselines.dart` / `prepare_original_tool_baseline.py` | 随 tools 执行；R15 从锁定归档恢复未打补丁的 Dartdev/formatter，精确对照 analyze/format 的退出码、stdout/stderr、stdin、文件变化及 compile/build 参数；记录来源和共享 VM/服务/资源边界 |
| `verify_tools.dart` | 前后端、同进程 JIT/AOT、Pub/format/analyze、JS/Wasm 多模块、SDK shell 工具 |
| `verify_gen_kernel_batch.dart` | 随 tools 组执行；R05 上游 batch 协议对照、交互响应/失败恢复、stderr 标记、空行/EOF、Kernel 执行与选项隔离、名字表重置及 wrapper/bootstrap 入口 |
| `verify_wasm_sdk_options.dart` | 随 tools 组执行；R06 上游源码及实际 Wasm 编译对照、platform/libraries-spec 默认值与互斥、重复选项/路径/参数边界、标准 compile wasm 及优化/延迟模块回归；可选 Node 执行 |
| `verify_wasm_tool_behavior.dart` | 随 tools 组执行；R08 上游 verbose/dry-run/CFE 崩溃诊断、显式优化器 argv/失败/路径、源码映射、实际多模块并发和内置优化器默认路径；可选 Node 执行 |
| `verify_snapshot_vm_options.dart` | 随 tools 组执行；R07 SDK snapshot 前置 VM/runner 参数、wrapper/原生命令/Dart 入口、真实 VM 副作用/前端 GC、服务诊断及普通用户 AOT 分派边界 |
| `verify_native_assets.dart` | 随 tools 组执行；R04 上游 hooks 图、真实 C 动态库、run/test、CLI bundle 搬移、根包、多入口、安装、stable 数据资产实验门槛及 dm 专属负例 |
| `verify_aot_assertions.dart` | 随 tools 组执行；R03 原版 Product AOT 断言开关、主/子 isolate/异步失败、捕获、源码删除后的 Kernel、CLI bundle/安装默认、public build 产品策略与 Android arm64 交叉编译 |
| `verify_cli_root_package.dart` | 随 tools 组执行；R10 双根包 workspace、根包切换/覆盖、符号链接 bin/lib 与 dev hooks 选择、精确资产清单、真实 @Native/子 isolate 及搬移后运行 |
| `verify_compile_contract.dart` | 随 tools 组执行；R09 复用锁定上游命令的 parser/校验/帮助对照、record-use 默认及实验门槛、Wasm 成功/standalone/dry-run 输出、JIT 训练 depfile 时机/失败/转义/源码依赖及快照执行 |
| `verify_dart_driver.dart` | 随 tools 执行；R13 锁定原 C++ native parser 逐项对照、原 Dartdev 帮助/错误、真实 JIT 参数/环境/PID 与编译参数归属；使用 original_dart_driver.py 离线生成无 VM 基线 |
| `verify_native_targets.dart` | 随 tools 组执行；R12 上游目标默认/重复选项与 sanitizer 诊断对照，真实四后端 AOT snapshot、宿主运行、Android bundle 链接、install 与失败输出保护；缺后端/runtime 的资源预检 |
| `verify_compile_options.dart` | 随 tools 组执行；R02 原版编译参数隔离、CFE Kernel 常量基线、四种产物执行、额外前后端参数与覆盖顺序、错误透传、public build 产品限制 |
| `verify_compile.dart` | 随 tools 组执行；compile 全格式帮助、实际 Kernel/JIT/AOT 执行、训练参数/断言、debug/depfile、默认输出、DDC 及错误退出码 |
| `verify_dartdev.dart` | 随 tools 组执行；六个工程命令、默认 create/pub 的本地 registry、实际修复/迁移、文档、用户 test runner/断言/异步/多套件/筛选/报告/失败/缓存/workspace |
| `verify_build.dart` | 随 tools 组执行；build 双档混淆默认值及显式覆盖、单减号选项、三组 flags 的实际透传及逐阶段日志、路径与错误校验；两档 Product 参数、有效条件导入和实际 DWARF 地址还原 |
| `verify_build_analysis.dart` | 随 tools 组执行；分析索引/最终产物/符号哈希、UUID、目录隔离、work 清理、覆盖旧资料、显式 map、特殊路径和 API 开关；`--cross` 扩展到五目标双档归档及受支持 exe |
| `verify_aot_test.dart` | 随 tools 组执行；dmr test 实际双档 AOT 套件进程、多套件/异步/子 isolate/钩子、名称/标签/报告、产物布局、内容缓存/传递依赖失效/双档替换/损坏恢复/删除回收/旧版迁移/并发锁、失败/编译错误/提前退出和不支持参数拒绝 |
| `verify_build_api.dart` | 随 tools 组执行；直接公开 API 构建、main 签名/存活/子 isolate、argv/上下文、VM Service、源文件移除后的 Kernel、C main 宿主、多入口依赖与使用记录 |
| `verify_kernel_pipeline.dart` | 随 tools 组执行；真实内存 IR 阶段顺序、替换 Component、异步转换、结构/错误诊断、报告目录、源文件与已链接 Kernel；`--cross` 扩展目标 |
| `verify_pipeline_options.dart` | 随 tools 组执行；CLI/API 选择器、开关与拒绝规则、常量转换报告、manifest 文件哈希、关闭后清理和 AOT 测试缓存 |
| `verify_constant_obfuscation.dart` | 随 tools 组执行；字符串/只读与可变字节转换、语义边界、位置与统计报告、明文哨兵、固定 seed；`--cross` 扩展五目标双档 |
| `verify_symbolize.dart` | 随 tools 组执行；真实 Dart AOT 地址堆栈还原、.dmsym 内容/身份/损坏检查、输入输出及原子替换 |
| `verify_sdk_layout.dart` | SDK 搬移/空格路径/符号链接/只读运行、资源重复和 dSYM UUID |
| `verify_dist.dart` | 已发布 SDK 全文件哈希、未通过校验时拒绝发布、发布路径下的 AOT smoke |
| `verify_minimal.dart` | 最小种子独立编译、运行、拒绝不支持目标和保留原生符号 |
| `verify_offline.dart` | 禁网与空缓存自举、SDK 构建、最终产物 smoke；不保留历史验收 |
| `app_check.dart` | Android/iOS Simulator 测试宿主双档构建及可选设备执行 |
| `verify_ohos.dart` / `verify_ohos_app.dart` | OHOS 双档交叉链接与普通 App 内的业务、FFI 回调、Profile VM Service 验收 |
| `verify_ohos_toolchain.dart` | 随 ohos 套件检查环境变量优先级、无效值回退、默认安装发现及全部缺失时的安装提示 |
| `verify_exe_ohos.dart` | 随 ohos 套件检查双档 exe、Pubspec 多入口、公开 API、flags 及配套符号；可选模拟器 shell 检查运行/退出行为 |
| `audit_sdk.dart` | 与显式提供的官方 SDK 比较路径、标准库和公共头 |

Python 源码校验可直接运行 `python3 -B dm/test/source_integrity.py` 和 `TMPDIR="$PWD/build/tmp/" python3 -B -m unittest discover -s dm/test -p '*.py'`。
`stable_version_test.py` 随默认 patches 组执行，模拟官方稳定通道，检查源码版本数字比较、新版提示、离线/超时/无效响应容错、锁定输入不变、跳过查询和仅检查入口；测试不访问网络。
`verify_process_paths.dart` 随 tools 组执行，在 JIT、Release AOT 和 Profile AOT 中检查 macOS `Process.start/run/runSync` 的相对路径与 workingDirectory 解析，以及裸命令名使用父进程 PATH 的行为，覆盖 SDK #64956；脚本、程序和日志都生成到指定 build 输出目录。
维护文件修改后，需同步 `required/offline.json` 中对应文件的 SHA256，再运行 `source_integrity.py` 校验当前工程。构建允许记录维护源码与初始清单的差异，外部依赖仍严格校验。`tool/offline.dart` 导出时也会为维护文件重新记录哈希；仅修改文档不需要重新构建 SDK。

工具回归分别验证 `dm gen_snapshot` 的原版参数/帮助/错误行为，以及 `dmr gen_snapshot` 的五目标、双 runtime 选择和 SDK 脚本路径。


`verify_exe_compatibility.dart` 纳入 tools：使用锁定官方 standalone main 与官方包装源码制作参考可执行文件，差异检查 runtime 行为，另检查原版 compile exe CLI 和纯公共 C 宿主。`exe_runtime_options.json` 覆盖上游 44 项 option 声明并阻止升级遗漏。测试证书通过构建 host 的 `/usr/bin/openssl` 本地生成，无网络依赖。`verify_exe_android.dart` 在提供 Android 模拟器后由 aot 组执行，两档检查事件循环、IO、namespace、参数、异常和退出。所有生成源码、证书、参考二进制及日志均在指定 build/ 输出目录。

`verify_services.dart` 验证 LSP 初始化/真实错误诊断/关闭、DAP 初始化/断开、DTD WebSocket 服务发现、MCP 初始化/工具列表、DevTools 离线 UI 和内置 DTD isolate、常驻前端编译/执行/关闭、DDS 对接 Profile AOT 的 getVM。该专项属于默认 tools 验证组；所有工作副本、服务状态、日志和产物都在指定的 build 子目录中。

`verify_android_toolchain.dart` 归入 tools：检查环境变量优先级、失效路径回退、默认安装、按数字版本选择完整 NDK，以及真实构建命令缺少 NDK 时的安装提示。`verify_build.dart` 同时验证旧工具链路径选项被拒绝。所有模拟工具链和日志位于 build 下。

`verify_cli_bundles.dart` 归入 tools 默认验收：构建和执行 CLI bundle，本地/Git/loopback 托管包安装、升级、名称覆盖、活动状态、卸载，以及 hooks 执行/失败传播、断言开关和现有目标范围；未恢复能力仍按[新约定](../../../docs/ORIGINAL-TOOL-CONTRACT.md)单独 review。测试使用独立 DART_DATA_HOME 与 Pub 缓存，不修改宿主已安装工具。

`verify_run_analyze.dart` 归入 tools：实际运行默认工程/包/可执行入口，验证 argv、defines、assertions、官方缓存失效/跨宿主兼容性、resident 复用及关闭；对 LSP 分析检查三种格式、诊断位置及退出级别；在独立 HOME 检查官方 telemetry 偏好持久化与单次抑制。测试沙箱禁止执行原 SDK 工具名称，所有内部服务必须运行同一个 dm。

`ohos` 为默认套件，SDK 必须含 `ohos-arm64` 双档 runtime 和 Linux ARM64 双档后端，主机 Native SDK 默认从环境变量和 DevEco 安装目录自动发现，找不到时报错。
覆盖 Profile/Release 的跨包调用、FFI 静态合并、OHOS ELF exe/shared 最终链接和符号/ABI 检查。
`--ohos-device <hdc-target>` 才启用设备执行；无设备时报告明确记录 `device_execution: false`。
设备验收会使用主机 DevEco Studio 将四份链接后的共享库打包进独立 Release 测试 App
`org.dartmobile.aot.test`，逐项重启进程运行，最后停止并卸载。测试宿主的 ArkTS/N-API 代码仅在 test/native test 下维护，不属于 SDK 平台包装层。
需安装 DevEco Studio（可用 `--deveco-home <Contents目录>` 或 `DEVECO_HOME` 指定）；
ohpm 仅安装本地类型包，应用构建禁止网络。所有应用源码工作副本、HAP、中间文件和日志都放在所选 build 输出目录中。
本仓库路径含中文，测试项目仅跳过 Hvigor 的两处路径字符检查，不修改主机安装的工具；其余构建检查照常执行。
HAP 未签名，供允许安装该类测试包的模拟器使用；真机签名不包含在此流程中。
hdc shell 域会拒绝 FFI 跳板的 RW→RX 和 VM Service socket，因此 shell 执行不能替代 App 验收。
报告记录模拟器标识、系统版本、SELinux 状态、每项新进程的 PID、结束标记和退出码；要求运行在 normal_hap 应用域，整个过程不改变系统安全策略。

`verify_help.dart` 归入 tools：在无工程、工具链环境无效的目录中验证 `dmr help build/test/gen_snapshot` 与原帮助入口一致、shell 转发一致、错误退出码、无产物生成及 legacy 帮助隔离。

`verify_command_aliases.dart` 归入 tools，仅证明 dm 与自身别名一致及产品工作流，不是上游基线：对比 analyze 的正常/诊断输出及退出码、format 的源码/标准输入/检查模式与非法选项行为；检查 b/t 的错误转发、b 实际构建执行、t 实际 AOT 测试和 g 的全部目标双档后端选择。`verify_help.dart` 覆盖全部简写的 help 主题和帮助选项。

`verify_symbolize.dart` 归入 tools：实际构建并运行 macOS Release/Profile 混淆程序，用同次 DWARF 还原函数、源码行及内联调用帧；其他四目标双档使用原生后端生成真实 AOT 符号，选取源码 PC 验证合成帧（不代表设备执行）。对比文件、stdin、位置参数、文本、stdout/文件各入口，验证重复/CRLF 堆栈、内部帧、错误退出、build ID、覆盖保护和失败清理。在禁止网络、外部符号工具执行及无效目标工具链环境下完成解码。

`verify_symbolize.dart` 同时校验 `.dmsym` 标准 ZIP 兼容性、版本与构建身份、SHA-256、缺件/重复成员/损坏拒绝、原始 DWARF 拒绝及成功构建后的零散符号清理；解码沙箱禁止外部 ZIP/Python 工具。`verify_build_analysis.dart` 覆盖未混淆的仅 DWARF 符号包、公开 API 和全部目标的符号索引。

`verify_kernel_pipeline.dart` 验证公开 Component 输入/输出、替换整个 Component、异步顺序、依赖库改写、新增函数和调用在 TFA 后执行、签名探测不触发、无全局回调泄漏、package/程序输出目录及名称校验、物料成功后保留、已链接 Kernel 输入及失败/结构错误中止；还将使用公共 API 的构建驱动编译成 AOT 并执行其 IR 扩展。该驱动链接的后端归档默认取自 `build/resources/rebuilt`，可用 `--resources` 指定其他维护端资源目录。`--cross` 覆盖五目标双档（macOS执行、其余只交叉构建）。默认 tools 组纳入宿主检查。

`verify_constant_obfuscation.dart` 随 tools 组执行；验证独立 package 的字符串/UTF-16/字节序列改写、const/可变列表及 Uint8List 行为、VM 小列表降级、依赖库、闭包和子 isolate、默认参数/switch/注解等保留上下文、逐值缓存、固定 seed 重现、禁用与库筛选、depfile 中真实依赖，以及最终 exe 中指定 ASCII/UTF-16 明文哨兵消失。还验证默认随机源与库选择，以及 package 在独立 AOT 构建驱动内实际执行；该驱动后端资源的 `--resources` 规则与管线测试相同。`--cross` 覆盖五目标双档，移动平台只交叉构建。

`verify_pipeline_options.dart` 随 tools 组执行；覆盖 build/test 帮助、开关解析/覆盖/错误、公开 API 组合和阶段冲突，实际 Release/Profile 开关前后的 exe 执行与明文扫描、签名探测隔离、摘要/verbose/manifest，以及 c-archive；还校验审计原始源码/依赖行号、保留原因、嵌套位置精度、统计比例、无明文、报告哈希、多程序隔离与关闭/重建清理。`verify_aot_test.dart` 额外覆盖扩展开关触发重建、等价选择命中、报告参与缓存哈希、命中后报告不变、报告丢失触发重建，以及关闭后清除旧报告。

`verify_frontend.dart` 归入默认 tools：R01 回归检查真实 Kernel 的 product/define 常量、platform 与 sdk-root 显式值/分离传值/相对路径/空格/重复选项、SDK snapshot 两条分派路径、mirrors 开关和 resident 多次请求；禁止出站网络。`--flutter-sdk <本地 flutter_patched_sdk>` 可额外验证 dart:ui Release AOT 编译；默认测试不依赖 FM 或参考工程。`verify_run_analyze.dart` 同时验证旧 `dm-product-jit-v1` 缓存失效。

`verify_compile_options.dart --dm <SDK/bin/dm> --out <build/新目录>` 禁网并禁止执行独立 SDK helper；原版 AOT 后端允许启动同一 dm 可执行文件的子进程以使用已链接的原版 CLI。测试读取实际 Kernel 常量、执行编译产物并检查 debug/map 文件及 dm API 负例，不用自身 alias 一致性代替原版源码基线。

`verify_aot_assertions.dart --dm <SDK/bin/dm> --out <build/新目录>` 比较直接原版 CFE/gen_snapshot CLI 流程，实际运行 Product AOT，既验证启用后的失败也验证默认/切回关闭后的行为。Android 部分交叉编译独立 exe 和 CLI bundle；未执行设备时不将其记为设备运行验收。测试同时检查 dm public API 仍拒绝断言 flags，业务 runtime 仍拒绝运行时 `--enable-asserts`。

`verify_native_assets.dart --dm <SDK/bin/dm> --out <build/新目录>` 在禁网沙箱中验证上游 hooks 图及实际 @Native 调用；SDK 的 dart/dartaotruntime 是同一 dm 的 shell 入口。覆盖 JIT/test isolate、AOT bundle 搬移、root-package、多入口、stable 数据资产实验门槛、安装/卸载、原版 compile 限制与无关/仅 link hook，以及 dm API/命令继续拒绝 hooks。上游源码/构建器为对照基线，不声称有独立原版 SDK 二进制对照。

`verify_gen_kernel_batch.dart --dm <SDK/bin/dm> --out <build/新目录>` 在禁网沙箱中与锁定上游 gen_kernel 源码对照 batch 协议。逐项写入命令并等待响应，验证编译错误、用法错误和 parser 异常后继续，检查实际 Kernel 常量及执行结果；额外通过维护库入口观察每批成功/失败后的 AST 名字表重置。SDK wrapper 检查使用目标 SDK 自身的 bin/utils/gen_kernel；bootstrap 检查运行维护入口源码，不代表重新发布 bootstrap 二进制。路径及参数分词保持上游规则，不把输入行当 shell 命令解析。

`verify_wasm_sdk_options.dart --dm <SDK/bin/dm> --out <build/新目录>` 禁网并禁止执行独立 SDK helper，与锁定 dart2wasm 源码对照实际编译和错误退出码。显式 libraries-spec 会从 SDK 源码编译，检查 Wasm 文件头与 JS runtime，验证等号/分离传值、URI/空格路径、重复选项、`--` 和选项值中的伪选项；同时覆盖普通/standalone CLI、进程内优化及延迟模块。默认不要求外部 Wasm runtime；可传 `--node <路径>` 执行 JS-hosted 产物，旧版 Node 可另传 `--node-option=--experimental-wasm-exnref`。standalone 仅检查编译产物，不声称完成 WASI 运行验收。`dart compile wasm` 已按上游显式选择 platform，因此 `-E--libraries-spec=...` 保持互斥错误。

`verify_snapshot_vm_options.dart --dm <SDK/bin/dm> --out <build/新目录>` 禁网并禁止执行独立 SDK helper，通过真实用户 AOT snapshot 建立锁定上游 runner 基线。测试 SDK 中六种服务 snapshot 的参数/诊断、dm dart/dartaotruntime 和两类 wrapper、空格/相对路径、同名外部文件、无效 VM 参数及上游不支持的参数边界；以退出清理、runner depfile 和真实前端编译的 GC 日志验证参数作用于实际服务 VM。SDK 脚本由 shell 执行，最终只分派同一 dm。不能据此宣称 Product VM 的调试/热重载能力已恢复。


`verify_wasm_tool_behavior.dart --dm <SDK/bin/dm> --out <build/新目录>` 在禁网和禁止独立 SDK helper 的沙箱下，直接对照锁定上游 main 的 stdout/stderr/退出码。显式优化器是临时测试脚本，记录 argv、开始/结束时间，再调用同一 dm 的已链接 wasm-opt；检查真实优化产物、source-map/save-unopt、不传优化阶段、失败 stdout/stderr 与退出码、缺失路径不回退，以及多模块在 1/2/无限制时的实际进程重叠。默认优化路径在 PATH 放置不可用 wasm-opt，并禁止该 basename 执行，验证继续使用内置代码。可用 `--node <路径>` 与重复 `--node-option` 实际执行普通 Wasm 产物；默认不要求 Node，延迟模块仅验编译/优化和并发，不冒充浏览器加载验收。`--section diagnostics|optimizer` 用于单独复现修复前两类问题。

`verify_cli_root_package.dart --dm <SDK/bin/dm> --out <build/新目录>` 在禁网沙箱内核对根包依赖图及真实 hooks/动态库；每例清空 hook 缓存，防止缓存或旧 marker 掩盖错误。上游构建器为图基线，独立的符号链接/包外场景验证 bin/lib 边界。

R11：`verify_jit_capabilities.dart --dm <SDK/bin/dm> --out <build/新目录>` 接入默认 tools，验证真实的反射/断言、源码 isolate、JIT snapshot、VM Service、源断点/单步/帧内求值/热重载、CPU/Timeline、DAP 默认 launch/attach 和自动 DDS。禁外网，允许本机回环；DDS 使用同 dm 的 SDK shell 入口。`verify_run_analyze.dart` 同时检查旧 v1/v2 缓存失效；编译契约继续覆盖训练成功/失败、depfile、参数与快照执行。`offline_resume_test.py` 检查 JIT helper/vendor 更改后的原生续建失效，patch 测试检查 0011 的默认空回调与原始源码保持。

R12：`verify_native_targets.dart --dm <SDK/bin/dm> --out <build/新目录>` 全程禁网、禁止执行独立 SDK helper。以锁定上游 Target/原命令 parser 为基线，验证 macOS sanitizer 拒绝来自上游而非 dm 产品策略。Linux snapshot 不需要 target runtime；Linux exe 不得借用 OHOS runtime。跨平台 snapshot 只检查真实生成的 ELF64 AArch64，Android bundle 只验原生链接，均不替代设备执行。

R13：`verify_dart_driver.dart --dm <SDK/bin/dm> --out <build/新目录>` 使用校验后的源码归档生成原 C++ 解析参考，不下载或构建第二份 SDK。运行探针禁止网络与独立 SDK helper。与原 native parser 比较不意味着所有原生宿主状态、命令组合或官方二进制均已全量验收。`run --define value`/`run --packages value` 保留本锁定版本 VM 的拒绝；data URI 的 JIT 正例使用 dartvm，dart CLI 保留其原版未知命令诊断。

R14：`verify_tool_details.dart --dm <SDK/bin/dm> --out <build/新目录>` 接入默认 tools。禁网并禁止独立 SDK helper，以锁定原 dart2js/DDC/DocCommand 和 analysis Driver 源码为参考，验证 raw/compile JS 身份、重复和显式路径、实际 JS 与文档生成、文档失败诊断、DDC SDK 推导/@file/环境/batch，以及分析服务实际使用的 SDK 和服务文件身份。参考使用同一候选的链接 VM，不代表独立官方 SDK 二进制全量对照。


R15 的基线分为三类：`locked-unpatched-source` 是直接上游命令对照，`alias-consistency-and-dm-product` 是自身路由/产品验证，`artifact-execution` 是实际产物及当前资源能力验证。默认 tools 分别聚合，禁止用 alias 报告替代上游源码专项。其他 R01–R14 专项的 baseline 字段进一步说明各自对照范围。现有 x64 后端/Linux glibc runtime 缺失是资源缺口；原工具 AOT 断言、hooks 等正反例遵循对应锁定上游流程，dm 产品负例留在专属/API 用例中。

```sh
"$DM_SDK/bin/dart" run build/workspace/test/verify_original_baselines.dart \
  --dm "$DM_SDK/bin/dm" --out build/tests/original-baselines
```

该专项只从已有离线归档恢复原始 lib 源码，不构建或下载第二份 SDK。分析服务、VM、SDK 数据及其余依赖共用待测环境，因此不能推断独立官方 SDK 二进制的全量兼容。生成的 reference snapshot、源码副本和日志均可在验收后删除。

`verify_runtime_initialization.dart --resources <已准备资源目录> --out <build/新目录>` 已接入默认 tools：Release/Profile 的独立/纯 C 宿主动态 ICU 属性正则、真实关闭管道、宿主信号保留、并行 isolate 身份、存活子 isolate 关闭，以及 Profile 时间线退出刷盘；测试专用临时对象注入 VM 前/后失败，校验清理顺序/次数。还检查回调排空、超时取消与工作线程 join、显式 shutdown 终态，并运行完整 C 会话生命周期测试。没有生产环境故障开关，不能代替移动设备验收。完整流程见仓库 docs/DM-RUNTIME-INITIALIZATION.md。


`verify_runtime_mobile.dart --resources <候选资源目录> --out <build/新目录> --android-device <adb-serial> --ios-simulator <UDID>` 在已启动的 Android/iOS arm64 模拟器上复验 Release/Profile。它构建标准 main 与业务归档，测试独立/嵌入 C 宿主的动态 ICU、信号、身份和子 isolate，运行 CLI/应用沙箱完整 C 会话测试，并在 Profile 验证时间线退出刷盘、VM 前后故障回滚与线程回收。Python 驱动使用已有本机工具链，不联网；结束卸载测试应用、清理设备端文件，成功后删除大归档和裁剪 ELF 调试节，保存 runtime 哈希、设备信息、每步输出和应用日志。此入口要求显式选设备，不随默认 tools 运行；不支持用旧 dist runtime 代替待验证候选。2026-12-07 两平台四组复验通过，详见 docs/DM-RUNTIME-INITIALIZATION.md。


Native 格式检查：`python3 -B dm/native/tool/format_native.py`（本离线根目录执行），加 `--write` 可统一改写；只处理自有 C/C++/Objective-C，不处理上游。生命周期专项同时覆盖 VM cleanup 失败保留 IO、公开会话首次初始化失败后配置冻结/失败缓存和 shutdown 终态；源码结构与线程边界见 `native/README.md`。

`dm_api.h` 的 OHOS 模拟器公开接口回归使用普通 Release HAP，在每个用例前重启应用进程，确保每进程只有一个 VM：

```sh
<候选SDK>/bin/dm dart run --packages=dm-offline/build/workspace/.dart_tool/package_config.json \
  dm-offline/dm/test/verify_ohos.dart --dm <候选SDK>/bin/dm \
  --out dm-offline/build/tests/ohos-runtime --ohos-device <hdc-target>
python3 -B dm-offline/dm/test/verify_extension_api.py \
  --dm <候选SDK>/bin/dm --resources <候选离线资源目录> \
  --out dm-offline/build/tests/ohos-extension --target ohos-arm64 \
  --ohos-device <hdc-target> \
  --packages dm-offline/build/workspace/.dart_tool/package_config.json
```

命令在仓库根目录运行，使用新的输出目录。`--target` 可重复选择平台；`--ohos-device` 启用真实 HAP 安装、运行、卸载，不把交叉链接算作运行。公开接口的 Release/Profile 各运行正常路径、三个 child 初始化失败阶段、CUSTOM 和 HOST_INSTALLED Native Assets，共 12 个独立进程；同时覆盖默认资产、Dart 错误/堆栈、回调数据、ICU、微任务、socket 和最终清理。HAP 构建仅用本地 DevEco 包并禁止联网；不改变 SELinux。OHOS 普通 runtime 套件另外覆盖业务 API/FFI 与 Profile VM Service。测试宿主新增扩展路径，产品 API 和 runtime 无需修改。
