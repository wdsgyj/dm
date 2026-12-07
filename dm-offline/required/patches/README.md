# 上游补丁

上游代码修改统一集中在此目录；不要在构建脚本中用字符串替换隐藏源码修改。
`manifest.json` 记录组件的固定提交、按应用顺序排列的 patch，以及补丁文件和修改前后源码的 SHA256。

| 组件 | 当前基线 | 源码修改 |
| --- | --- | --- |
| Dart SDK | 3.14.2 / `00891b1a251ec6b56a9819c6e2fedad7a9de5372` | 七份 Dart 工具宿主适配 patch：SDK 定位、LSP 工厂、doc 完成等待、DDS 托管 DTD、CLI bundle、run/resident 构建器、Kernel 内存扩展点、Wasm IO 注入及原版 Kernel 命令的内部进程启动器 |
| Binaryen | 133 / `1c0c9f3836e858e01c4f94ac2e5a936d16a6ba1d` | 一份 patch，将 wasm-opt 两条成功路径的 quick-exit 改为返回 |
| Dart runtime GN | 同一 Dart SDK 提交 | `0005`：OHOS 工具链、Linux ARM64 macOS 交叉宿主选择、PIC 与 musl libc++，以 `dart-runtime` 组件应用；`0007`：bundled libc++ 的 ABI namespace 统一为 Flutter 的 `__fl`，ABI version 保持 1 |
| Dart AOT CLI driver | 同一 Dart SDK 提交 | `0008`：仅在 AOT driver 的 snapshot 装载处增加可选回调（缺省为空），由宿主提供静态链接的服务 snapshot 数据；参数解析、VM 初始化和生命周期仍由原 runner 负责，其他文件继续走原加载器 |
| Dart SDK 其余构建依赖 | `sources.lock.json` | 当前没有发现源码修改；离线归档与工作目录逐文件核对 |

Binaryen 原先在 `build_wasm_opt.py` 中用 `.replace()` 改写生成副本。现在从本目录应用正式 patch。
第一条成功路径已有 `return 0`，删除其前面的 quick-exit；第二条路径改为 `return 0`。
错误、help 等终止进程的行为保持上游语义；它不是可恢复错误的通用优化器 API。

## 应用与检查

在离线工程根目录，只检查补丁适用性：

```sh
python3 required/patches/upstream_patches.py \
  --component binaryen \
  --source build/native/projects/upstream/dart-sdk-stable/third_party/binaryen/src \
  --revision 1c0c9f3836e858e01c4f94ac2e5a936d16a6ba1d --check
```

将 `--check` 换成 `--out build/native/work/binaryen-patched` 可生成仅包含修改文件的稀疏副本。
它不是完整源码树，未修改的头文件仍取自原树。维护构建脚本自动调用同一入口。
脚本先检查提交声明、patch 哈希、完整原文件哈希和所有 hunk，再检查结果哈希；任一不匹配即失败。
不在原始源码树应用、不接受已应用过的输入，也不使用自动三方合并。

本目录位于 `required/patches/`，完整构建将其复制到 `build/native/projects/patches/` 后使用。
`sources.lock.json` 与补丁基线必须一致；`offline.json` 记录初始文件哈希。
`build/metadata/source-build.json` 记录实际原生维护代码和 patch 文件哈希；修改或增删 patch 会使 `--resume` 的命令归档复用失效。
`--reuse-native` 复用锁定上游 VM 机器码并重建 dm core；R07 起额外通过 `rebuild_aot_driver.py` 从离线物料重编 AOT CLI driver，使新服务入口支持也能进入复用构建。其他 VM/工具源码补丁的效果仍须用完整源码构建验证。driver 独立重建会恢复本地 Xcode 的 GN 工具链标记，无需先构建 Apple VM。

## 其他适配位置

以下行为保持在独立维护代码中，不属于上游源码 patch：

| 类型 | 位置 | 升级检查重点 |
| --- | --- | --- |
| SDK 构建配置、工具链链接、包映射 | `dm/native/runtime/tools/prepare_upstream.py`、`build_apple_runtime.py`、`build_android_runtime.py` | DEPS、GN 参数、Xcode/NDK 接口；生成 gclient_args/package_config/编译器戳文件 |
| 可选独立 snapshot 工具的链接参数 | Apple/Android 脚本的 `--gen-snapshot` 分支 | 只修改生成的 Ninja，将静态 libc++ 链接形式换为宿主系统 libc++，移除宿主链接器不支持的 ICF 参数 |
| 原生命令 GN 扩展、C++ bridge | `dm/native/commands/` | 在生成 SDK 树新增独立 `runtime/dm_host`、`dm_jit`、`dm_driver` 目标；AOT driver 编译期间应用 `0008`，finally 恢复源码，其他模块不接收此 patch；依赖私有 C++ 接口，需要随版本检查 |
| Mach-O 对象符号隔离、main 重命名 | `dm/native/commands/macho.py` 和各模块构建脚本 | 操作生成对象，不修改源码 |
| 进程内 Wasm IO 适配 | `dm/lib/src/web_compilers.dart` | 通过继承并覆盖 runWasmOpt 调用链接函数；需检查上游 IO 协议变化 |
| Dart VM 私有接口适配 | `dm/native/runtime/core/src/dart_adapter.cc` | 独立 dm 实现，需检查私有 API/ABI 变化 |
| 离线 Dart 包元数据 | `dm/tool/offline.dart` | 原样复制 lib/bin；pubspec 删除 workspace/resolution/dev_dependencies/overrides，根工程生成 path overrides；Dart 实现修改统一由本目录正式 patch 应用；开发服务依赖闭包与 DevTools Web 资源也随离线归档锁定 |

本次核对的是当前工作目录、锁定源码归档和依赖来源清单，不把修订标记文件当作源码未修改的证明。
可重复校验入口为 `dm/test/upstream_patches.py` 和 `dm/test/source_integrity.py`；不保留历史验收文件。

## 更新上游版本

1. 更新 `required/metadata/upstream.json`、依赖锁和源码归档，保留未经修改的上游输入。
2. 对照上述适配清单检查 API/GN/链接行为；先尝试在新源码副本运行 `git apply --check`。
3. 逐份审查并重新生成必要 patch；更新 manifest 的 revision、patch 哈希和修改前后完整文件哈希。不要只改哈希跳过差异审查。
4. 执行 `upstream_patches.py --check`。重新导出离线工程，确认源码锁与补丁基线匹配。
5. 默认从源码构建，重新执行工具/AOT/FFI/跨平台验收；更新 bootstrap 归档和种子后再分发。版本切换不要用 `--reuse-native` 验证新源码。
6. 保留 Dart API 链接约定：dm runtime 静态库继续提供已编入的原版 `Dart_*` 定义，直接静态链接可按原名调用；不要在静态库层删除或重命名这些符号。FM 消费新 dm SDK 时，继续在 iOS 真机/模拟器 Flutter 动态库的最终链接阶段应用 `fm-offline/required/patches/0027-ios-hide-dart-api-exports.patch` 的隐藏规则，并验证全部 `Dart_*` 动态导出为零、公共 Flutter 入口保留、单 VM 和原版 DL 可用。该规则覆盖新版本新增的同前缀 API，不以旧版本函数数量为准。完整 API 暴露方案仅[保留设计文档](../../../docs/DM-EMBEDDER-API-EXPORT-DESIGN.md)，已按用户要求暂缓实施，升级本身不触发实现新桥接接口。


## Dart 工具宿主适配

`dart-sdk/0001-embedded-dartdev-host.patch` 修改两个 Dart 文件：

- dart2native/sdk.dart 允许宿主显式提供 SDK 目录，dm SDK 中的 Dart 进程入口定位到 bin/dart。
- dartdev/src/lsp_analysis_server.dart 提供默认进程工厂注入；显式传入的实例工厂仍优先，标准 SDK 保持原默认行为。
R14 已移除 doc 的自写等待/错误处理 patch，直接保留锁定 DocCommand 与 Dartdoc.executeGuarded，包括进度、性能统计、print zone、stderr 和退出码。

vendor_sources.py 先校验全部原始源文件哈希，再由 upstream_patches.py 对临时副本应用正式 patch。
原始归档与 vendor.json 的原始源文件哈希不改成 patched 内容。输出只写入 build/vendor，未修改文件仍按原内容恢复。

`dart-sdk/0002-linked-tooling-services.patch` 为 DDS 的 DTD 启动增加可注入的 isolate factory。默认路径与官方 SDK 一致；dm 注入已静态编译的 DTD 入口，使 DevTools/DDS 可在 AOT host 内启动服务而无需 `Isolate.spawnUri` 加载外置 snapshot。

`dart-sdk/0003-linked-cli-bundles.patch` 在官方 BuildCliSubcommand 注入可选构建器与目标检查入口，使 build cli 与 install 共用 dm 的静态 AOT/runtime 输出。未注入时保留上游流程；不修改原归档，不开启 Native Assets hooks。

`dart-sdk/0004-linked-run-compiler.patch` 为 ExecutableCompiler 提供 frontend 进程启动器、缓存旁路和宿主兼容标记，为 generate_kernel 提供 resident 服务启动器，为 ResidentFrontendServer 提供可选 SDK 根目录定位。dm 的包执行和常驻服务均调用同一个 dm 的链接入口；R07 起通过 dartaotruntime 保留完整 runner argv；2026-12-04 R01 修复已移除最终参数注入，platform、mirrors、defines 由原版流程和调用者决定。缺省 SDK 定位只适应静态集成/可移动目录，不追加 dm 产品策略；未注入时保留标准 SDK 定位规则。

OHOS 的 `dart-runtime` 组件只修改生成的 native 源码树中的三个 GN 文件。
`prepare_upstream.py` 校验补丁输入/输出哈希后应用，锁定源码归档与 Dart vendor 副本保持独立。

`dart-sdk/0006-kernel-pipeline.patch` 为 VM 前端增加逐次调用传入的 `Component → Future<Component>` 可选回调，在 CFE 之后、全局转换/TFA之前运行；不使用全局可变 hook。支持替换 Component，按URI重建已加载库过滤集合，并废弃转换前的类型/继承缓存。未传回调时保留上游行为。只修改 `pkg/vm/lib/kernel_front_end.dart`，原始vendor哈希/归档保持不变。

## libc++ ABI 配置

用户已确认 bundled libc++ 统一采用 Flutter 的 `std::__fl`。`dart-sdk/0007-flutter-libcxx-abi-namespace.patch` 仅修改 `_LIBCPP_ABI_NAMESPACE`，其他 config 宏不变；原始 Dart/依赖归档不改写。正常源码构建由 prepare_upstream.py 应用，运行时、集成后端及其 C++ 支持使用同一生成源码。prepare.dart 将 namespace、version 和配置哈希写入 SDK 的 bundled_cxx_abi，FM 据此拒绝旧 `_d` 成品。

`--reuse-native` 也应用相同头文件 patch，并要求 bootstrap 与 OHOS 缓存的 bundled_cxx_abi 完全匹配；旧归档不能通过改元数据冒充新 ABI，必须先执行默认源码构建。FM 构建自身仍只消费 dist 成品，不自动触发 dm 构建。


## Wasm 工具入口与优化器

`dart-sdk/0009-linked-wasm-io.patch` 为 `generateWasm` 增加逐次调用的可选 IO manager，为 `CompilerPhaseInputOutputManager` 增加可选 process runner。缺省仍创建原 IO manager、调用原 Process.run；没有全局替换。dm 直接使用锁定上游 generateWasm，保留 verbose、dry-run 诊断和 CFE 崩溃返回策略，并复用原 IO 的 optimizer argv、source-map、save-unopt、输出捕获和 Pool 并发控制。

未提供 `--wasm-opt` 时注入已链接的 Binaryen 函数；显式提供时保留原 Process.run，按用户路径执行，不下载或解包优化器。`dart compile wasm -E--wasm-opt=<路径>` 同样支持。默认离线流程仍使用内置优化器，外部优化器仅由调用者显式选择。补丁通过 vendor_sources.py 应用于 build/vendor 副本，原始归档及 vendor 原始哈希不变。

`0010-linked-kernel-compiler.patch` 仅为 dart2native 的 generateKernelHelper 增加可选 process runner，默认 null 仍调用原 Process.run。dm 在 dartdev 生命周期内用同一 dm 的 gen_kernel 子进程承接调用，并在 finally 清除该回调；上游 compile kernel 命令、参数生成、输出捕获和错误处理完整保留，不增加独立 SDK helper。

`dart-sdk/0011-linked-jit-host.patch`：JIT snapshot 保留完整上游命令，仅新增默认 null 的训练进程 runner；DAP 的默认空 argv 前缀在静态宿主中选择 dart 命名空间，显式 customTool 不受影响。仅适配工具宿主入口，不修改 VM 或目标 runtime。before/after 与补丁校验值记录于 manifest，原始源码归档保持不变。

R14：`dart-sdk/0012-linked-ddc-sdk-location.patch` 为 DDC 的 getSdkPath 提供默认 null 的 SDK 根目录 fallback。显式 `resolvedExecutable` 环境变量仍优先；默认 summary/libraries 与显式 summary 的推导、compile-sdk、@file、batch/worker 参数合并保持原流程。dm 不再把默认路径伪装成显式命令行选项。
