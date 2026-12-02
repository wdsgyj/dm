# OHOS ARM64

`ohos-arm64` 使用 Dart 的 Linux ARM64 代码生成和 OHOS Native SDK 的系统 ABI。
它拥有独立的 Profile/Release runtime，业务 AOT、匹配 runtime 和统一 C API 合并成一个静态库。
`Platform.operatingSystem` 返回 `linux`；这不代表普通 Linux/glibc 或 Android/Bionic 的 runtime 可以直接复用。

支持 `dmr build -buildmode c-archive` 和 `dmr build -buildmode exe`（默认）。
exe 从 pubspec 的 executables 生成独立 ARM64 程序；OHOS clang++ 负责最终链接，自动保留 `.sym` 后裁剪执行文件。
没有新增 ArkTS、Kotlin、Swift 或其他平台包装层，宿主负责加载与事件循环适配。

## 构建 SDK

安装 DevEco Studio 的 Native SDK；Xcode、Android NDK 与 OHOS Native SDK 均由构建主机提供。
锁定源码中已经包含需要的 libc++，不额外下载 OHOS 源码或编译器。

```sh
./build.sh
# 已有 build/stages 时增加 --resume。
```

默认构建和发布 OHOS 双档 runtime 与 Linux ARM64 双档后端，默认验收包含 OHOS 交叉链接。
无需传入任何值，自动从环境变量或 DevEco 默认安装目录发现 Native SDK；缺少则在编译前报错并提供安装步骤。
`--ohos-sdk` 只保留为可选路径覆盖。`--reuse-native` 可使用同一源码锁/补丁下有校验记录的 OHOS 缓存，
并重新编译当前 C API 核心；缓存缺失或校验失败时要求先做一次普通源码构建，不会省略 OHOS。

本机 OHOS Native SDK 26 自带 clang 15 与较旧 libc++，缺少 Dart 当前使用的 `std::atomic_ref`。
维护构建使用主机 Android NDK 的较新 LLVM，目标设置为 `aarch64-linux-ohos`，系统头取自 OHOS sysroot，
C++ 标准库取自 Dart 锁定依赖并静态合并，且使用独立 `_d` ABI namespace。
这样不会链接 Android runtime 或 Bionic。构建出的静态库仍由 OHOS clang/clang++ 消费和链接。

上游 GN 的改动集中于 `required/patches/dart-sdk/0005-ohos-linux-arm64-toolchain.patch`，
归入 `dart-runtime` 补丁组件，和 Dart 工具源码的 `dart-sdk` 补丁分开应用。
补丁选择 macOS 宿主工具链、OHOS 目标工具链、PIC 和 musl libc++ 配置；不改写 Dart VM 的执行逻辑。
OHOS 系统头 `CMSG_NXTHDR` 存在符号比较警告，仅在此目标上将该警告从错误降为警告。

## 编译业务工程

用户先自行执行 `dart pub get`。静态库入口继续由 pubspec 的 `dart_mobile.libraries` 声明。

```sh
dmr build -C /path/to/package -target ohos-arm64 -buildmode c-archive \
  -mode release -o ./build/ohos
```

构建时不需要传入鸿蒙 NDK 路径。自动依次检查 `OHOS_NATIVE_HOME`、`OHOS_NDK_HOME` 和
macOS 上 DevEco Studio 的默认 Native SDK 位置；忽略空值，路径无效时继续查找。
全部找不到才报错，列出检查过的路径和安装步骤。环境变量也接受含 `native/` 或
`openharmony/native/` 的上层目录。dmr 命令和公开构建 API 不提供工具链路径参数；自定义安装使用环境变量。

独立程序使用相同的工具链发现与档位选项，入口由标准 `executables` 声明：

```sh
dmr build -C /path/to/package -target ohos-arm64 -buildmode exe \
  -mode release -o ./build/ohos-exe
```

省略 `-buildmode` 仍生成 exe；`-ldflags` 透传给 OHOS clang++，支持 `-v`、
混淆及 Dart debug info，生成的 `symbols/native/<程序>.sym` 保存原生符号并记录在 manifest。长期分析资料位于 `analysis/<程序>/`，与 `logs/` 和成功后删除的 `work/` 分离，见 [构建分析物料](BUILD-ANALYSIS.md)。
公开 API 使用 `BuildRequest(target: 'ohos-arm64')`，配合
`MainBehavior()` 和 `ExecutableEmitter()`。C API 和静态库模式保持一致。
官方 `dart compile exe` / `dart build cli` 的 OS 参数集合保持原样，不把 `linux` 暗中解释为 OHOS；
鸿蒙独立程序通过 `dmr build` 或公开 API 选择。

程序使用系统 musl 加载器；`Platform.operatingSystem` 为 `linux`。
运行权限由宿主系统赋予：普通 hdc shell 中的匿名可执行内存与 socket 限制同样适用于 exe，
因此 FFI 动态回调和 VM Service 等能力需要合适的应用运行上下文。

支持普通 FFI、混淆和 Dart DWARF 输出；runtime 静态库保留优化后的原生 DWARF。
平台约束保持一致：关闭 mirrors、Native Assets hooks；不增加业务断点调试或热重载。
`dmr gen_snapshot --target=ohos-arm64 --runtime-mode=release ...` 选择链接的 Linux ARM64 后端；
`dm gen_snapshot ...` 仍保留原版 macOS 后端和参数行为。

## 验证范围

以下命令从 `dm-offline/` 执行，使用已发布的 SDK：

```sh
DM_SDK="$PWD/dist/<构建日期时间>/dart-sdk"
"$DM_SDK/bin/dart" run build/workspace/test/run.dart --sdk "$DM_SDK" --suite ohos \
  --out build/tests/ohos-check
```

`verify_ohos.dart` 构建 Profile/Release 的跨包业务入口和 FFI 用例，并用 OHOS clang++ 最终链接
ARM64 ELF 可执行文件与共享库。检查 ELF 架构、musl 加载器、动态依赖、原生符号信息及错误参数拒绝。
共享库链接用于验证静态库可嵌入宿主，不新增 `c-shared` 构建模式。

同一专项还通过 `verify_exe_ohos.dart` 校验公开构建 API 和 CLI，覆盖默认 exe 模式、
pubspec 多入口、Profile/Release、三组 flags、混淆和分离符号。
提供设备时，在 shell 中运行独立程序，检查参数、退出码、异步事件、子 isolate、文件读写、
文件监听、信号及 `DART_VM_OPTIONS`；socket 与 FFI 动态回调继续由正常应用上下文测试。

增加 `--ohos-device <hdc-target>` 会把四份共享库打包进独立测试 App，在正常应用进程中
执行业务、FFI 和 Profile VM Service 验收。应用打包需要主机 DevEco Studio，
可以通过 `--deveco-home <DevEco-Studio.app/Contents>` 或 `DEVECO_HOME` 指定。
仅安装本地类型依赖，打包禁止网络；工作副本、中间文件、HAP 和日志均位于 build/。
测试结束后停止并卸载专用 App，不修改系统安全策略。

```sh
"$DM_SDK/bin/dart" run build/workspace/test/run.dart --sdk "$DM_SDK" --suite ohos \
  --ohos-device 127.0.0.1:5557 --out build/tests/ohos-simulator
```

不要用 hdc shell 的权限行为代替 App 的行为：本机模拟器的 shell 域允许普通 AOT 调用，
但拒绝 FFI 回调跳板的 RW→RX 权限切换以及 VM Service 的 socket 创建。
相同产物在普通 `normal_hap` 应用域中五项均通过，SELinux 保持 Enforcing。
测试宿主的 ArkTS/N-API 仅负责调用现有 C 测试入口，不作为产品平台包装层发布。
测试项目仅跳过 Hvigor 的两处中文路径字符检查，未修改已安装的 DevEco 工具。

应用 HAP 为 Release、debug=false 的未签名测试包，当前用于允许安装该类包的模拟器；
商店签名和真机安装仍需独立验证。报告明确区分 `device_kind: simulator`、
`device_execution` 和交叉链接结果。TLS、平台生命周期和长时间压力测试也不由本轮结果涵盖。

截至 2026-12-02，最新已发布 SDK 为 `dm-offline/dist/2026-12-02_13-57-47-501/dart-sdk/`，
基于 Dart 3.14.2，dm SHA-256 为 `61be94e757aa82d032dcd573ca813dda8ccb2d4b6f31cc3b6571fc6c745d20ac`。
OHOS 默认随 SDK 交付，八组默认验收均通过；OHOS 覆盖双档 archive/exe/FFI 交叉构建和最终链接，
`device_execution: false`，未重复设备运行。汇总在 `dm-offline/build/tests/default/verification.json`，
明细在其 `ohos/verification.json`、`ohos/executables/verification.json` 与 `ohos/toolchain/verification.json`；
发布时的副本在 `dm-offline/build/metadata/distributions/2026-12-02_13-57-47-501/`。
源码重建和归档复用的范围见 [当前上下文](CONTEXT.md#最新发布与验证范围)。

此前模拟器运行验收于 2026-11-28 在 Pura 90 ARM64 模拟器（HarmonyOS 6.1.1 / API 24，镜像 6.1.0.126）完成
17 组验收：11 项交叉/拒绝检查、exe 专项，以及 Release/Profile 业务、
Release/Profile FFI 回调、Profile VM Service 共五项应用运行检查。
exe 专项包含 53 项构建、执行和清理检查，覆盖两档、多入口和公开 API。
VM Service 实际检查 getVM、getIsolate、getMemoryUsage、getAllocationProfile、getCpuSamples、getVMTimeline。
当时为 `device_execution=true`；该轮临时报告目录现已清理，此处仅说明此前验证范围，不能据此宣称最新 SDK 已通过设备运行。

最新默认 OHOS 验收的工具链自动发现包含 10 项检查，覆盖两种环境变量、空值、无效路径回退、默认安装和全部缺失时的 CLI 报错。
静态库构建还检查清空 OHOS 环境变量、未传路径时的默认安装发现；记录见上述 `ohos/toolchain/verification.json`。
