# Dart C SDK runtime

公共嵌入接口位于 `dm/native/runtime/core/include/dm_api.h`，扩展 ABI 1，直接使用 Dart 公开类型与错误约定，详见 [扩展 API](DM-EXTENSION-API-DESIGN.md)。旧会话/RPC ABI 8 / protocol 4 已降为 `internal/dm_session.h` 中的工具内部实现。宿主自行适配事件循环；不维护 Kotlin、Swift、JNI、Looper 或 RunLoop wrapper。共同核心和固定版本的 Dart 私有适配位于 `dm/native/runtime/core/src/`。

2026-12-07 [初始化审查](DM-RUNTIME-INITIALIZATION-AUDIT.md)中的 ICU 数据、平台信号、VM 文件回调、进程身份并发写入和失败回滚已补齐，显式 shutdown 同时负责停止 dm 工作线程。完整顺序、宿主调用约定与失败清理见 [初始化与退出流程](DM-RUNTIME-INITIALIZATION.md)。源码及候选资源更新不代表既有 dist 已替换；Android/iOS arm64 模拟器 Release/Profile 已完成实际运行与应用沙箱验收；iOS 真机及 OHOS 尚未运行。

与官方 `dart compile exe` 的逐项对应见 [能力对照](EXE-CAPABILITY-AUDIT.md)。公开 Dart 构建 API 与 C 宿主 API 均可组合出标准 main 执行行为，也可自行选择嵌入策略，见 [API](BUILD-BEHAVIOR-API.md)。

业务构建入口是 Dart 实现的 `dm-offline`，交付为内置编译前后端和自身 runtime、读取相邻 SDK 数据的 `bin/dm`：

```sh
cd dm-offline
./build.sh
DM_SDK="$PWD/dist/<构建日期时间>/dart-sdk"
TMPDIR="$PWD/build/tmp/" "$DM_SDK/bin/dart" run build/workspace/test/run.dart --suite smoke --out build/tests/smoke
```

进程内工具入口为 `dm gen_snapshot|dartaotruntime|wasm-opt`、`dm dart run / dm dartvm`、`dm dart pub|format|analyze|create|fix|migrate|doc|info|test`、`dm dart compile exe|aot-snapshot|jit-snapshot|kernel|js|wasm`（另有隐藏 js-dev）、`dm dart build cli`、`dm dart install|installed|uninstall`、七组 SDK 开发服务和 `dm gen_kernel`。专属命令为 `dmr build`、`dmr test` 和 `dmr gen_snapshot`（即 `dm run <命令>`）；`dmr test` 复用有效 AOT 缓存，每次执行测试。命令与参数见 [命令规范](COMMAND-LINE.md)；dm 专属 runtime 的产品限制不自动约束原工具，见[能力边界](ORIGINAL-TOOL-CONTRACT.md)和[问题列表](ORIGINAL-TOOL-ISSUES.md)。分发目录提供只调用相邻 dm 的 SDK 路径薄封装。`dm gen_snapshot` 保持原版 macOS arm64 Release CLI 行为；只有 `dmr gen_snapshot`（即 `dm run gen_snapshot`）用 `--target` / `--runtime-mode` 选择后端，默认 macos-arm64/release。离线自举工程见 `dm-offline/` 与 [离线方案](OFFLINE-AND-SDK-TOOLS.md)。

工程先使用匹配 Dart 3.14.2 执行 `pub get`。根 `pubspec.yaml` 中 `dart_mobile.libraries` 声明 C 路由，`executables` 声明独立程序；参数与返回类型从 Kernel 自动推导。`-buildmode c-archive` 输出包含业务 AOT、匹配 runtime、C 核心和必要 C++ 支持的 `lib<package>.a`、公共头文件、签名/构建清单与第三方 notices。

目标为 `macos-arm64`、`android-arm64`、`ios-arm64`、`ios-simulator-arm64`、`ohos-arm64`（默认全部交付）；`-buildmode exe` 支持 macOS/Android/OHOS arm64。`-mode profile|release` 选择优化非 Product 或 Product runtime；dm 专属业务构建始终优化 AOT、关闭 assert；这不等于宿主 JIT 不能启用 Dart 断言，也不作为原版 compile 的禁令。支持 `-obfuscate`、`-debug-info`、`-native-library` 和 `-export-symbol`。混淆不更改 C 路由。FFI 保留；带 Native Assets hooks 的依赖当前明确报不支持。

静态库宿主最终链接时，应同时采用构建清单的 `system_link_flags` 和 `ffi_link_flags`。`-native-library` 的归档已合入业务库；`-export-symbol` 生成保留和导出参数，确保 `@Native` 与 `DynamicLibrary.process()` 能查到符号。`-buildmode exe` 自动应用这些参数。macOS、Android 模拟器及 iOS Simulator 已验证双档 FFI 和原生回调。

以下会话函数属于内部工具策略。`dm/native/runtime/tools/standalone.c` 是独立程序的内部 C 宿主；运行至端口/Timer/IO 空闲后退出，传播 `exitCode`，允许 `exit()`。默认嵌入策略禁用 Dart 退出宿主。main 启动不 await 返回 Future；同程序子 isolate 由 VM 线程调度，并在 session 关闭时清理。可用 dm_runtime_configure、DmSessionContext/Behavior 显式选择运行配置；独立 host 在 CLOSED 后调用 dm_runtime_shutdown。`dm/native/test/checks.c` 是共同类型、异步、全局异常和生命周期检查；`dm/native/test/typed_calls.c` 断言宿主循环和类型化返回。`dm-offline/dm/test/verify.dart` 使用交付工具运行构建、链接和执行验收，日志和命令摘要写入指定目录：

```sh
cd dm-offline
DM_SDK="$PWD/dist/<构建日期时间>/dart-sdk"
"$DM_SDK/bin/dart" run build/workspace/test/verify.dart --dm "$DM_SDK/bin/dm" --out build/tests/checks
```

Profile 在首次创建 session 前调用 `dm_service_configure(port)` 可启用带认证 token 的 loopback VM Service；`port=0` 自动选端口，`dm_service_uri` 返回复制的 HTTP URI。未启用时不开 HTTP 端口。Release 返回 `DM_NOT_SUPPORTED`。没有 Flutter UI、热重载或断点调试支持。六类 RPC 已在 macOS、Android 模拟器与 iOS Simulator Profile 验证；完整 DevTools UI 能力按验证矩阵记录。

上游维护构建使用 `dm/native/runtime/tools/bootstrap_toolchain.py`、`prepare_upstream.py`、`build_apple_runtime.py`、`build_android_runtime.py`；这类 GN/Python 依赖仅属于 runtime 资源制作，交付 `dm` 不依赖它们。构建脚本保留官方 SDK hash 校验，`dm-offline/dm/tool/prepare.dart` 组合资源与统一 C 核心。

架构与平台证据见 [C API 设计](C-SDK-DESIGN.md)、[构建方案](PUBSPEC-BUILD-PLAN.md)、[平台状态](CROSS-PLATFORM-STATUS.md)。


R04 的原版 CLI 资产兼容：dm embedder 在业务 isolate group 创建成功后、执行 Dart 代码前注册锁定上游的 NativeAssetsApi 回调。相对资产路径使用该 group 的文件 URI 解码路径；standalone 传入规范可执行文件 URI，使 CLI bundle 可搬移并可在其他工作目录执行。build/link hooks 的执行和策略属于编译入口，dm 专属 build/API 的 hooks 禁令继续保留。此变更不修改 VM、公开 C ABI 或 runtime 档位；prepare 与原生缓存复用均重编 dm core 和上游 native_assets_api_impl.cc。维护候选的原生回归与限制见问题列表 R04。
