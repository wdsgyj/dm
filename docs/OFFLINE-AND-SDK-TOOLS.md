# 进程内工具与离线自举

2026-12-03 原工具兼容目标以[能力边界](ORIGINAL-TOOL-CONTRACT.md)为准：dm 专属产品策略不扩散到原工具。以下表格记录当前集成机制，现有缺口见[复核列表](ORIGINAL-TOOL-ISSUES.md)，不是已完成全量兼容的声明。

`dm` 的 Dart 工具函数编进自身 AOT 程序，C++ 工具入口真正静态链接。默认编译时不释放或执行独立的 Dart、gen_snapshot、dartaotruntime、wasm-opt 工具文件。用户显式指定 `--wasm-opt=<路径>`（或标准 compile wasm 的 `-E` 转发）时，按原版语义执行该外部优化器，路径失效会报错；不下载、不释放额外程序。外部仍使用目标平台的编译器、汇编器、归档器和链接器。

## 后端选择

```sh
dmr gen_snapshot --target=android-arm64 --runtime-mode=release \
  --snapshot_kind=app-aot-assembly --assembly=program.S program.dill
```

| 参数 | 取值 | 默认 |
| --- | --- | --- |
| `--target` | `macos-arm64`, `android-arm64`, `ios-arm64`, `ios-simulator-arm64`, `ohos-arm64` | `macos-arm64` |
| `--runtime-mode` | `release`, `profile` | `release` |

只有 `dmr gen_snapshot`（即 `dm run gen_snapshot`）识别这些选择参数，支持 `--target value` 和 `--target=value` 两种写法。其他参数原样交给选中的官方 CLI 入口；不支持的组合或缺少选择值返回 64。`dmr gen_snapshot --help` 同时显示选择参数与官方帮助。

`dm gen_snapshot ...` 采用原版（legacy）行为，直接进入 macOS arm64 Release 官方 CLI，不解析 dm 专属参数，不增加帮助内容。SDK 的 `bin/utils/gen_snapshot` 只转发至此入口。即使传入 `--target` 或 `--runtime-mode`，也完全由原版 CLI 决定其处理方式。

这里选择的是生成代码的配置。所有后端自身均运行于 macOS arm64 宿主；默认有 macOS/Android/iOS/Linux ARM64 × Release/Profile 八套原生模块；Linux 代码生成模块配合独立的 OHOS runtime。无需额外启用 OHOS。iOS Simulator 复用 iOS snapshot 后端，最终汇编、静态库及链接采用独立 Simulator ABI。输入 Kernel 的 platform/product 配置仍需与后端匹配，选择参数不会自动转换已有 Kernel。

上层 `dmr build -target ... -mode ...` 自动保持前端、后端和 runtime 一致，业务工程通常使用这个入口即可。

## 已直接集成的命令

| 命令 | 实现 |
| --- | --- |
| `dmr test` | 调度器使用工程解析的 package:test/JIT，套件编译为独立 AOT 程序；缓存命中仍重新执行测试，重编译覆盖旧版本 |
| `dmr build`、`dm gen_kernel` | 当前 isolate 直接调用官方 `package:vm` 前端；AOT 使用进程内 FFI 调用原生后端 |
| `dm gen_snapshot` | 宿主 VM 启动前直接进入原版 macOS arm64 Release CLI |
| `dmr gen_snapshot` | 宿主 VM 启动前解析专属选择参数，分发至选中的官方 native CLI |
| `dm dartaotruntime` | 官方 driver，复用 dm 宿主 AOT runtime |
| `dm dart run file.dart`、`dm dartvm file.dart` | 前端生成非 AOT Kernel，同进程调用隔离的 JIT VM 入口 |
| `dm dart pub`、`dm dart format`、`dm dart analyze` | 由官方 dartdev 调用 Pub、dart_style 和 LSP analysis-server |
| `dm dart compile exe` | 手写参数适配器复用共享编译器的原版入口，R02 已隔离 flags/define 策略；原版 AOT 后端 CLI 在同一 dm 程序子进程中执行，产物与匹配的 Release runtime 静态链接；其余流程差异待 review |
| `dm dart compile kernel/jit-snapshot/aot-snapshot` | kernel 保留原命令、由同一 dm 子进程执行 CFE；JIT 预编译后由同一 dm 子进程训练并在成功后输出 depfile；AOT 后端使用同一 dm 子进程的原版 native CLI，生成官方格式快照 |
| `dm dart compile js-dev` | 进程内官方 DDC，含原参数解析/worker 模式 |
| `dm dart compile js` | 直接调用官方 dart2js 函数 |
| `dm dart compile wasm` | 官方 dart2wasm 阶段和 IO 协议，优化步骤直接调用链接的 Binaryen |
| `dm wasm-opt` | 原生 Binaryen 工具入口 |
| `dm dart build cli`、`dm dart install` | 官方 CLI/安装流程复用共享编译器的原版内部入口，生成完整静态链接可执行文件；build cli 保留 --enable-asserts，install 使用上游默认关闭 |
| `dm dart installed`、`dm dart uninstall` | 官方安装清单与卸载实现 |

`dm dart run|pub|format|analyze|create|fix|migrate|doc|info|test|compile|build|install|installed|uninstall` 可作为对应 Dart 命令的别名。全局参数与 run/analyze 已接入官方 dartdev 流程；`dart compile` 已覆盖六种公开格式及隐藏 js-dev；当前仍有策略扩散和宿主能力缺口，按问题列表修复/review，不能把这些限制当成原工具的产品约定。`dart compile wasm` 使用标准 `-o <输出> <输入>` 参数；底层 `dm dart2wasm` 保留两个位置参数形式。指定 `--phases=cfe,tfa,codegen,opt` 可包含进程内优化。CLI help/致命错误保留部分上游终止进程的语义，不作为任意可恢复的多调用库 API。

分发采用标准 SDK 目录：bin/ 工具入口、lib/ 标准库与 Kernel 数据、include/ 公共头、version/revision。`bin/dmr`、`bin/dart`、`bin/dartvm`、`bin/dartaotruntime`、`bin/utils/gen_snapshot`、`bin/utils/gen_kernel`、`bin/utils/wasm-opt` 是只 exec 相邻 dm 的 shell 薄封装。它们由打包过程创建，dm 不会运行时释放这些脚本或工具可执行文件。

## 宿主工具与目标 runtime

工具运行使用已链接进 dm 的宿主 AOT runtime；源文件运行使用独立构建并静态链接的优化非 Product 宿主 JIT 模块，嵌入原版 Kernel service，并在 VM 启动前分派或通过 execv 切换。生成业务 exe/静态库时再选目标 `libdm_runtime.a`。目标仅提供 Profile/Release，不表示宿主不能 JIT 或启用 Dart assert；JIT 断言与原版 AOT --enable-asserts 均已实测有效。AOT 断言由前端/后端编译进产物，不要求放开 dm C API 对 enable_asserts 的运行时配置限制。R11 已验证宿主的反射、运行时源码 isolate、VM Service、断点/单步/求值/热重载及 DAP/DDS；不因此增加目标 Debug runtime。

## 原生隔离与资源

每套配置先合成可重定位对象，再本地化除唯一 C 入口之外的已定义符号。这同时覆盖 C++、extern C 和 VM 全局变量，避免不同配置和宿主 VM 冲突。Mach-O public entry 还要清除 N_PEXT，保证 `DynamicLibrary.process()` 能查到。

`-link-tools` 只静态链接命令模块，用于 SDK 产品；`-bundle-sdk` 在静态链接模块的基础上另外携带自举资料，仅用于 bootstrap。Bootstrap 携带的资源是 SDK 源文件、platform Kernel、公共头文件、许可证和后续自举所需的 runtime/命令静态链接输入。这些构建数据会解包；其中不含供执行的工具程序。运行中的机器码来自 dm 的链接段，后续自举的归档则交给系统链接器生成下一代 dm。

### 可执行文件裁剪

dm 自身和 `-buildmode exe` 生成的可执行文件均可裁剪符号。macOS 可使用以下方式，保留按名称供 FFI 查找的全局入口，并在修改 Mach-O 后重新签名：

```sh
xcrun dsymutil path/to/program -o path/to/program.dSYM
xcrun strip -S -x path/to/program
codesign --force --sign - path/to/program
```

保留原生 crash 诊断信息时，应在 strip 之前生成最终映像的符号文件。符号版 runtime 静态归档保留优化代码和原生 DWARF；`-buildmode exe` 自动在输出根目录的 `symbols/native/` 保存 macOS `.dSYM` 或 Android/OHOS `.sym`，记录哈希，再裁剪运行文件。静态库消费者则由宿主构建流程生成最终 App/动态库/可执行文件的匹配符号，详见 [BOOTSTRAP-SDK.md](BOOTSTRAP-SDK.md)。

符号版 runtime 的 `-buildmode exe` 和 `-bundle-sdk` 路径会自动完成符号导出及裁剪，因此再次 strip 通常不会明显缩小。Dart AOT 编译阶段也已使用 `gen_snapshot --strip`；可选的独立 Dart DWARF/混淆映射不受上述命令影响。Android 最终 ELF 使用目标 NDK 的 `llvm-strip --strip-unneeded`，保留动态符号及运行所需段。

工具 Dart 代码的 `NativeCommands` 用 `DynamicLibrary.process()` 查找已链接的 C 入口；生成的 Dart 通信代码则通过 C runtime 传入的函数指针回复结果和报告异常。按名称查找的入口需要保留在动态导出中。静态归档仍需供后续链接解析符号，不能对 `.a` 套用可执行文件的全部裁剪规则。

后续优化计划：由 C 启动层传入带版本的原生命令函数指针表，替代工具内部的名称查找，使内部入口无需导出符号名。主要目标是降低 strip 难度并减少内部实现名称的暴露，包体积和性能不作为主要指标。该优化尚未实施；用户工程自身的 FFI 名称查找仍需保留其配置的符号。

## 离线工程

```sh
cd dm-offline
./build.sh 
# 完全离线，不查询上游稳定源码版本
./build.sh --skip-version-check
```

默认在构建前查询官方 Dart SDK 源码稳定版本，与工程锁定版本比较；发现新版只提示版本和提交号，不切换源码。查询失败或超时不影响离线构建。仅检查可运行 `./build.sh --check-version`，不需要构建工具链。详见[离线工程说明](../dm-offline/dm/README.md)。

工程包含可编辑的 dm/bin、dm/lib、锁定归档中的完整传递 Dart 包源码（构建时还原到 build/vendor/）、最小 macOS AOT 种子、原生依赖源码归档和完整dm/test/。最小种子当前约 94.5 MiB，无需先运行 Pub。默认执行 Stage1、全量原生源码构建、Stage2，再由 Stage2 构建不内嵌资源的 SDK 产品，中间产品位于 `build/sdk`。全部默认校验通过后，最终 SDK 发布到 `dist/<构建日期时间>/dart-sdk/`，直接使用其中的 bin/dm，并删除中间产品 build/sdk；失败时保留中间产品。详细校验记录留在 build/metadata/distributions。SDK 产品直接读取相邻资料；只有 bootstrap dm 携带自举资源。中断后可用 `--resume` 按输入/产物哈希复用已完成的编译阶段和验收组；对象缓存延后到 SDK 验收并发布成功后清除。详见[断点续建](BUILD-RESUME.md)；开始全新构建时移走 build。

完整源码构建使用宿主 Xcode、Android NDK、OHOS Native SDK、Python >=3.10、Ninja >=1.12 和 CMake >=3.16.3；GN 随工程固定。所有必需的下载源码均锁定提交和归档 SHA256，构建不下载。`--reuse-native` 复用已校验的上游归档并重编当前 C API 核心，跳过 GN/Ninja/CMake 和维护用 LLVM 检查；默认跨平台验收仍需要完整 Xcode、Android NDK 和 OHOS Native SDK。策略、来源和完整构建顺序见 [BOOTSTRAP-SDK.md](BOOTSTRAP-SDK.md)。

验收由 `dm/test/verify_tools.dart` 和 `dm/test/verify_offline.dart` 执行：前者禁止网络与 SDK 工具路径执行，检查同 PID JIT/AOT、前后端、JS/Wasm、多模块优化和薄封装；后者使用空 Pub 缓存，并可通过 --forbid-read 禁止读取指定外部目录，完成最小种子启动、原生源码重建、自举与业务运行。每次执行的结果写入指定输出目录；不保留历史验收。


工程工具的 Analysis Server 和 frontend_server 也直接编入 dm，需要隔离 stdio/生命周期时启动同一个 dm 的内部入口。
SDK 额外携带 dartdoc 静态资源，以及兼容现有 frontend_server_client 路径检查的前端服务 shell 转发文件。
上游适配集中在 required/patches/dart-sdk/，先校验原始离线归档，再在生成的 vendor 副本应用。
离线包包含开发服务的依赖闭包及匹配版本的 DevTools Web 资源。language-server、debug-adapter、devtools、development-service、tooling-daemon、mcp-server、compilation-server start/shutdown 已集成，参数和服务协议沿用官方实现；MCP 版本固定内置以支持离线启动。test 包源码用于离线测试 fixture，实际 `dart test` 与 `dmr test` 都使用用户工程解析的版本。前者保留官方 JIT 流程，后者的 AOT 缓存默认位于 `<工程>/build/dmr-test/`，仅保留最近运行信息与每个测试文件的一版编译产物。详见 [命令规范](COMMAND-LINE.md) 的测试与 SDK 开发服务说明。

CLI bundle 和全局安装复用官方 build/install/installed/uninstall 流程；0003 patch 注入 dm 的统一可执行文件构建器，替代上游外部编译器启动与 runtime 拼接。原上游行为在未注入时保留。R04 已恢复原版 run/test/build/install 的 Native Assets hooks 流程，CLI bundle 使用上游构建/链接/资产打包器，资产 Kernel 通过已链接 CFE 生成；不新增独立 VM/编译器。dm 专属 API 仍拒绝 hooks，原版 compile 则保留上游逐命令限制。

run 的官方 package snapshot 编译与 resident compiler 都启动同一个 dm 的 internal frontend-server，使用 Product 平台并禁止反射；0004 patch 提供可注入的启动器和 resident 编译配置，默认上游流程不变。全局 analytics 生命周期直接复用 DartdevRunner，不复制一套配置逻辑。
