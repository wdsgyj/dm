# Pubspec 驱动的 AOT 构建调整清单

2026-12-07 更新：公共嵌入接口已改为 [dm_api.h](DM-EXTENSION-API-DESIGN.md)，复用 Dart API；下文的旧会话/RPC 接口现为内部实现。归档产物改交付 dm_api.h、Dart 公共头文件及 dm_program.h。

更新：2026-12-02。本文记录已实现的 Pubspec 驱动构建与后续边界；当前基线为 Dart 3.14.2，ABI 8 / protocol 4，已实现 Pubspec 配置、Kernel 签名推导、单一合并静态库、默认五目标（含 OHOS）的 Profile/Release runtime、Dart 自举和 Profile VM Service 基础 RPC 验证。最新发布与验证范围见 [当前上下文](CONTEXT.md#最新发布与验证范围)和[平台状态](CROSS-PLATFORM-STATUS.md)。本文优先于旧文档中的 exports.json、分离业务/runtime 产物及 main/main_args 配置方案。

## 用户目标

1. 删除 exports.json 和公开 --config 入口，统一从项目 pubspec.yaml 读取配置。
2. 使用 -buildmode c-archive 输出一份目标平台静态库，包含业务及可达 Dart 依赖的 AOT、统一 C 核心、VM runtime 和必要的私有 C++ 支持；宿主只链接该库并使用 dm_runtime.h。
3. 默认采用 -buildmode exe，从标准 executables 节点读取所有可执行入口，生成各自完整的 AOT 原生可执行文件。可执行目标为 macOS/Android/OHOS arm64；静态库还支持 iOS 真机与 Simulator arm64。

## 本期平台与架构范围

支持 Android、iOS、macOS 和 OHOS 的 arm64；不支持 Windows 或其他架构。默认五个目标配置如下；iOS真机与模拟器属于同一平台的不同ABI/SDK变体，必须分别生成与链接，不能混用静态库。

| 目标配置 | 平台/架构 | 最终静态库 | -buildmode exe可执行文件 |
| --- | --- | --- | --- |
| android-arm64 | Android arm64 | 支持 | 支持 |
| ios-arm64 | iOS真机 arm64 | 支持 | 不提供 |
| ios-simulator-arm64 | iOS模拟器 arm64 | 支持 | 不提供 |
| macos-arm64 | macOS arm64 | 支持 | 支持 |
| ohos-arm64 | OHOS arm64 | 支持 | 支持 |

dm工具本身当前只以macOS arm64作为运行/自举宿主，交叉构建上述目标；支持Android/iOS产物不意味着把dm作为编译工具移植到移动设备。内部只链接这些目标所需的编译能力，Profile/Release构建资源位于SDK目录，可共享的实现经验证后复用，不为未来平台预先纳入其他后端。

## 工具实现与分发

自研构建工具统一用 Dart 实现，业务构建与使用 SDK 不依赖 Python。Pubspec/YAML 解析、包映射定位、Kernel 签名提取、bootstrap/C 描述符生成、工具链发现、编译/链接编排、打包及校验均可在 Dart 中完成。业务构建与自举已全部使用 Dart；Python 仅保留上游 C++/GN 和原生链接模块的维护脚本。

最终工具必须由自身的通用 `-buildmode exe` 构建链生成原生命令 `dm`，业务AOT与匹配的Release runtime静态链接；官方 `dart compile exe` 仅可用于生成最初的种子版本。**对外交付标准SDK目录**：dm静态链接Dart构建逻辑、编译前端、原生AOT编译后端和自身macOS arm64 Release runtime；platform Kernel、目标runtime归档及公共头等构建输入从相邻SDK目录直接读取，不重复内嵌。仅bootstrap dm允许自携这些资料。不要求用户另行安装gen_snapshot、Python或其他Dart工具可执行文件，也不依赖首次联网下载组件。

编译前端直接调用编进 dm 的 Dart 函数；默认八套原生 AOT 后端（含 OHOS 使用的两套 Linux ARM64 后端）以隔离符号的静态模块链接到 dm，并在当前进程调用。禁止内嵌工具可执行文件后释放/启动。仅bootstrap允许携带并解包platform Kernel、SDK源文件、静态链接输入；SDK产品直接读取目录内资料。系统编译器/链接器仍作为外部进程使用。

用户仍自行使用匹配 Dart SDK 执行 pub get，准备业务项目依赖；已经准备好依赖的工程，其编译过程不要求另装Dart SDK。工具按目标调用Xcode/NDK原生编译、汇编、归档和链接工具及平台SDK，使用目标系统库；这些是保留的外部构建依赖。用Dart实现工具不表示重写官方原生编译后端或VM/C核心。

SDK 制作环境另有从源码重建官方 VM 的流程，上游 GN 配置与构建辅助脚本可能仍需 Python。这是 SDK 维护端依赖，不带入用户将 Dart 工程编译成静态库/可执行文件的构建链。当前构建命令使用 `dmr build`，即 `dm run build`；完整用法见 [命令规范](COMMAND-LINE.md)。

### 自举要求（已实现）

工具自身是普通 Dart 工程，以 pubspec 的 `executables: {dm: dm}` 声明 `bin/dm.dart`。自举指构建工具用自己提供的流程构建自身，不需要运行时反射（introspection）。本期在当前支持的 macOS arm64 工具宿主上验收，不据此承诺 Android 设备上运行编译器/工具链。

1. Stage 0：用匹配官方 SDK 执行 `dart compile exe` 生成种子 `dm0`。此步骤只用于从零建立可信的启动版本。
2. Stage 1：`dm0 run build -C <工具源码> -target macos-arm64 -mode release -o <stage1>` 生成 `dm1`；必须走普通工程相同的 Pubspec、依赖解析结果、AOT、runtime及独立执行器链，不能为工具自身绕过而再次调用 `dart compile exe`。
3. Stage 2：用 `dm1` 对同一源码与固定输入执行相同构建，生成 `dm2`。用 `dm2` 完成实际静态库和 `-buildmode exe` 工程构建，验收正常/失败退出码及跨目标构建。正式分发经过验收的自举版本，后续由上一版本或种子构建新版本。

自举所需 Pubspec/YAML、包映射、Kernel 操作、代码生成与构建编排必须能在自身 AOT 执行环境中运行；支持 `dart:io` 的进程/文件操作、参数与退出行为，且不依赖 mirrors、Python 或 Dart 源码 JIT 执行。构建期 Dart 辅助服务若需进程隔离，启动同一个 dm 的内部入口，不释放外部工具可执行文件。

资源定位必须在源码目录外也成立：以下单文件要求仅适用于通过 `-bundle-sdk` 携带资源的 bootstrap Stage1/Stage2；SDK 产品 dm 必须与相邻 SDK 数据目录一起移动。stage1/stage2均包含完整内部构建资源。将新生成的dm单独复制到空目录，在不提供配套工具/runtime目录、不查找PATH中的Dart/gen_snapshot/Python、不联网下载编译组件的环境中，仍须完成自举及准备好依赖的真实工程编译。不得依赖源码仓库绝对路径或当前工作目录。目标平台Xcode/NDK及平台SDK不嵌入程序。

验收记录各阶段源码/依赖锁/工具链/runtime版本与产物哈希，确认阶段间功能及固定配置下的AOT输出一致性；原生签名、路径等非确定性因素分别核对，不预先承诺最终可执行文件逐字节一致。失败阶段保留诊断，通过后清理种子副本和中间产物，只保留必要最终工具与证据。

## 配置形态

```yaml
name: example_app
environment:
  sdk: ^3.14.0

dependencies:
  calculator:
    path: ../calculator

dart_mobile:
  libraries:
    - library: lib/api.dart
      exports:
        app.start:
          function: start
    - library: package:calculator/calculator.dart
      exports:
        math.add:
          function: add
        math.multiply:
          class: Calculator
          function: multiply

executables:
  example: cli
  maintenance:
```

- libraries 允许项目相对路径和 package: URI，多个库统一生成一个程序、一个快照和一份静态库；导出路由全局唯一。
- 配置只选择函数和路由。参数、可空性、可选尾参、返回类型从未优化 Kernel 提取，不再填写 parameters/returns。保留当前支持类型/顶层与static方法限制；不支持签名在构建期明确报错。
- 依赖语义：用户先执行 `dart pub get`，可使用本 SDK 的 `bin/dart` 或匹配版本的官方 Dart。工具消费已解析依赖，再由 Dart 编译器纳入可达实现，按常规裁剪未使用代码。依赖自己的 dart_mobile/ executables 不自动合并到根项目；需要导出依赖函数时由根项目显式选择 package: URI。避免意外新增宿主路由或生成依赖工具。
- executables 使用 Dart 标准映射：example: cli 对应 bin/cli.dart，maintenance:（空值）对应 bin/maintenance.dart。-buildmode exe 模式不要求 dart_mobile 节点，也不需要业务方法的导出配置。
- 不扫描所有依赖并生成独立快照，不把所有依赖的源码无条件保留。用户 vm:entry-point 按官方规则生效，但仅作用于已纳入编译的库。

## 当前实现状态

| 范围 | 实现与验证 |
| --- | --- |
| 配置 | 完整 YAML / Pubspec；不提供 exports.json 输入；重复路由/未知键拒绝 |
| 多库与签名 | 项目路径/package URI；Kernel 自动推导签名；path 与传递依赖已验证 |
| c-archive 产物 | 合并业务 AOT/runtime/C 核心/C++ 为一份静态库；输出头文件、签名、manifest、notices |
| 可执行 | 读取标准 executables；多入口；宏观相同流程；macOS 与 Android/OHOS arm64 模拟器双档已实际执行 |
| 生命周期 | 独立模式 exit/exitCode、argv、异步 main、Timer 和异常退出已验证；嵌入模式禁用 exit |
| 自举 | Dart prepare/bootstrap/verify/package；Stage 0→1→2 及单文件移走验收通过 |
| Profile | 带认证的 VM Service；macOS/Android/iOS Simulator 六类 RPC 通过；完整 DevTools UI 尚待验证 |
| 设备 | Android/iOS 模拟器双档应用沙箱通过；iOS 真机离线，后续补真机部署 |

## c-archive 静态库

构建命令：

```sh
dmr build -C . -target ios-arm64 -o out/ios -buildmode c-archive
```

对外产物：lib<package>.a、dm_runtime.h 和构建/链接清单（可含自动生成的 bindings.json，供宿主查看签名；不是输入配置）。lib<package>.a 必须同时包含业务AOT与匹配的runtime，不提供可独立交付的业务AOT静态库。runtime预构建库供工具按模式选择；业务快照与对象文件仅作为内部中间产物，不要求用户手动配对或链接两份库。

复用现有 archive 合并代码，合并对象成员而非把 .a 嵌套到 .a。产物继续依赖目标系统 libc/framework 等，并由清单给出链接参数。将多份含完整VM与固定dm_program_get符号的库放入同一宿主仍不受支持；多个Dart包应合成一个程序。

## -buildmode exe 模式

```sh
dmr build -C . -target macos-arm64 -o out/bin -buildmode exe
```

上例输出 example 与 maintenance 两个原生可执行文件。每个可执行文件包含自己的 AOT 与 runtime，按自己的入口分析依赖；不会共用一个假定只有main的业务快照。两个名称指向同一个脚本时，仍分别生成所有声明的命令名。

按标准校验 main 并自动适配 argv/异步完成，无需 main_args。-buildmode exe 缺少或没有 executables、脚本缺失、目标为iOS时应明确报错。可执行文件运行不依赖外部 Dart SDK或VM动态库；目标系统库仍正常动态链接。

## 验收与顺序

1. Pubspec解析、消费用户pub get后的包映射（含workspace）、多库/package URI签名自动提取。
2. c-archive 输出单一合并静态库；同一C宿主只链接该库，在macOS/Android/iOS模拟器运行并交叉链接iOS真机目标。
3. -buildmode exe多入口和标准映射、参数与异步main、退出码/exit、未处理异常；macOS/Android/OHOS执行。
4. 用包含真实path依赖及传递依赖的项目验证；没有额外配置文件，-buildmode exe项目没有dart_mobile节点；SDK移出源码目录仍能构建运行。同步更新错误负例、归档符号检查、文件清单和清理策略。
5. 通过 bootstrap 种子完成 Stage1→Stage2→SDK 产品自举。携带构建资源的 bootstrap 验证单文件移走运行；产品验证整个 SDK 搬移、只读和符号链接调用。两者都不依赖外部 Python、Dart SDK 或 gen_snapshot；平台工具链与工程已解析依赖仍由宿主提供。离线构建步骤见 [BOOTSTRAP-SDK.md](BOOTSTRAP-SDK.md)。

包装和配置变更本身不要求重做当前DmSession/DmExecutor/类型化调用/全局异常出口。独立运行模式的退出控制如需扩展启动描述符或选项，再按真实ABI变化决定版本，不为配置文件改名单独升级C ABI。

## 原生工具链发现

用户确认自行执行 pub get。工具仍需按目标定位原生工具链：Android使用NDK（clang/llvm-ar/链接器与sysroot）；macOS使用Xcode Command Line Tools或完整Xcode及macOS SDK；iOS真机/模拟器使用完整Xcode和对应SDK；OHOS 使用 Native SDK，自动发现规则见 [OHOS.md](OHOS.md)。按选定目标检查，不要求安装其他平台工具链。

现有代码统一通过 ANDROID_NDK_HOME/ANDROID_NDK_ROOT、ANDROID_HOME/ANDROID_SDK_ROOT 和默认安装位置自动定位完整 NDK，不提供工具链路径参数，通过xcrun按sdk查找Apple SDK及clang/clang++/libtool/nm，遵循DEVELOPER_DIR/xcode-select选定的Xcode；记录工具版本并提前报告缺失目标。已有AOT/runtime静态库仍需原生工具链完成汇编/归档；-buildmode exe另需最终链接。Android静态库/原生可执行构建本身不要求Java、Gradle或adb；这些属于App打包/设备验收。iOS App部署签名由宿主工程处理。

## Profile / Release runtime、业务AOT与符号（已实现，扩展验证中）

用户确定只分发Profile与Release两份VM runtime静态库，不分发Debug runtime。业务统一采用优化后的发布AOT编译策略，仅独立选择是否混淆和是否输出Dart符号/调试信息。所有业务关闭Dart assert，不支持断点调试或热重载。Native Assets hooks 明确拒绝，普通 FFI 保留。

Profile runtime为优化的非Product预编译VM，保留性能分析与VM Service所需能力；Release runtime为优化的Product预编译VM，不提供在线服务。不得把Profile做成开启所有VM内部DEBUG检查的低优化构建。

两档 runtime 静态库均保留原生 DWARF，以诊断 C/C++ crash；不在归档阶段执行 strip -S。符号信息不改变运行时优化和功能档位。宿主最终链接后生成匹配的 Apple dSYM 或 Android ELF 调试文件，再裁剪发布映像。`-buildmode exe` 自动生成 `.dSYM`/`.sym` 并在 manifest 记录哈希。

“业务统一release”指统一优化策略。工具选定runtime后自动匹配gen_snapshot、platform Kernel、core及业务快照，并将业务AOT与该runtime绑定合并为最终静态库；manifest/build ID包含runtime模式。官方快照features及dart.vm.product等模式差异由构建工具内部处理，不提供业务AOT跨runtime复用或让用户手动匹配的流程，对外不增加业务debug档。

已提供 -mode profile|release、-obfuscate/-no-obfuscate、-debug-info <目录>；默认runtime为release，Release默认混淆、Profile默认不混淆，均可显式覆盖。官方gen_snapshot已有--obfuscate、--save-obfuscation-map、--save-debugging-info、--strip，Dart 工具已接入。混淆时保存名称映射；业务 Dart AOT 的原始 DWARF与离线调试产物分离，不破坏静态链接必需的符号/重定位与FFI接口。

Dart AOT调试信息、混淆映射和VM/C原生调试信息分别产出，按target/runtime-mode/program ID及各可执行入口配对并记录哈希。Apple最终dSYM属于宿主最终链接阶段；Android保留匹配的未剥离ELF/对象或原生调试文件。离线堆栈符号化不等于运行时断点调试，指定 `-debug-info` 或启用混淆会同时开启 `--dwarf-stack-traces`；manifest 记录 `dart_stack_traces: dwarf`，需保留同次构建的 Dart DWARF 还原地址堆栈。关闭混淆且未指定 Dart DWARF 输出时保留 symbolic 堆栈。

### DevTools连接

DartPad是浏览器代码试验环境，不能attach本地嵌入VM；用户可能指Dart DevTools。Profile 已纳入 AOT VM Service isolate、服务创建回调、loopback HTTP/WebSocket 端点和 C API 服务 URI；C API 仅承载配置/URI，不引入平台 wrapper。macOS Profile 已验证带认证 token 的 URI 与 `getVM` RPC。Release 返回不支持。

目标为 CPU 采样、内存/GC、Timeline 等 Dart 通用分析，六类 RPC（getVM/getIsolate/getMemoryUsage/getAllocationProfile/getCpuSamples/getVMTimeline）已在 macOS、Android/iOS 模拟器及 OHOS 应用上下文验证，完整 DevTools UI 兼容性和非空 CPU 采样仍未承诺；不提供 Flutter Inspector/Flutter 帧面板（无 Flutter Engine）、断点或热重载。VM Service 提供观测能力不等于启用全部调试功能。

## Dart FFI 边界与验证

保留官方dart:ffi，业务通过FFI调用原生代码不受C消息ABI支持类型的限制；宿主通过dm_session_send传值仍遵守当前类型表。当前bootstrap自身已使用函数指针FFI，证明基础FFI路径可用，不代表所有业务FFI与原生资源打包场景已验收。

- 支持目标：函数指针调用、Pointer/Struct等、符合官方线程/生命周期约束的原生回调；增加业务级跨平台验收。
- DynamicLibrary.open：原生动态库需要随应用提供，遵守OS加载/签名/沙箱规则。Dart依赖被编进AOT，不等于其外部.so/.framework自动打入单一静态库。
- process/executable及静态链接FFI：最终链接必须保留目标对象、导出需查找的C符号。工具提供 -native-library 与 -export-symbol，并记录原生链接/导出清单；macOS 双档已验证进程查找、@Native 和 isolateLocal 回调。VM内部符号仍尽量收敛，只对目标FFI接口放行。
- Native Assets build/link hooks：当前明确拒绝，依赖图包含 hook/build.dart 或 hook/link.dart 时在执行 hook 前报错。普通 @Native 的静态符号查找可以通过上述链接/导出配置使用；这不表示支持 code_assets 自动构建和打包。
- 混淆保持配置路由字符串与显式原生symbol名；用户vm:entry-point按官方规则生效。不得依赖会被混淆的Dart名称做原生查找。

验收扩充：四目标Profile/Release runtime与优化AOT配对，业务断言一律关闭，混淆后C路由调用及FFI调用，独立Dart调试信息和映射输出并验证堆栈还原；动态库/静态库FFI按支持范围分别验证。
