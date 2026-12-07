# DM 完整 API 导出设计 Review

日期：2026-12-07。对象：[设计稿 v1](DM-EMBEDDER-API-EXPORT-DESIGN.md)。方式：基于固定 Dart 3.14.2 源码、现有 DM/FM 构建接入和设计文本的自审；不是另一位审查者的独立 review。完整 API 桥接代码尚未实施，也未运行该桥接方案的端到端测试。后续单独实施的 iOS 动态导出隐藏及原版 DL 验证记录在下节。

结论：独立入口、原名查询键、后缀跳转函数、条件空地址和二分后缓存的核心方案可行。自审发现的链接、ABI、缓存问题已补入设计；原名兼容库的非法调用策略仍为待确认项。本文的“已处理”表示设计层已有明确处理，不表示实现已验证。

后续决定（2026-12-07）：用户要求完整 API 暴露方案暂缓实施，仅保留设计和 review；V01 留待恢复实施时讨论。已实施的 iOS Flutter 动态库导出隐藏继续生效。后续 dm/Dart SDK 同步升级仍保留静态库原符号、隐藏 Flutter 动态库原 API、保持原版 DL 的行为，不自动加入新桥接入口。

## 待确认问题

### V01 / P1：原名直接调用无法自行返回“函数地址为 NULL”

若调用方使用缓存函数指针，可以检查 NULL 后决定是否调用；若调用方坚持使用原版头文件直接写 `Dart_Foo(...)`，则需要客户端同名适配函数。普通函数的签名无法统一表达“此函数不存在”，特别是 `void`、布尔查询与整数返回。

设计稿的提议是：初始化时检查调用方声明的必需 API；可选 API 在调用前通过缓存/本地 API ID 检查。跳过检查仍调用不可用 API，或未初始化就调用原名适配函数时，诊断 API 名后 fail-fast。查询 NULL 本身不终止进程，也不引入“空壳返回成功”。

这项策略尚未获得用户确认，不能当成已经确定的运行行为。它只影响原名兼容 archive；Engine 函数表与显式缓存接口可直接保留空地址语义。实施该兼容 archive 前应确定策略。

## 已补入设计的问题

| ID / 级别 | 问题与影响 | 设计处理 |
| --- | --- | --- |
| V02 / P1 | 仅在表里保存原名，不能让 `Dart_Foo(...)` 的链接引用自动成立 | 明确区分显式类型化缓存调用与原名客户端适配 archive；后者确有额外一次转发 |
| V03 / P1 | 客户端适配函数与 VM 同名，可能重复定义、被抢占或形成递归 | provider 使用后缀；客户端定义 hidden 且本地绑定；VM 与适配函数同映像时不链接兼容 archive；检查最终重定位与多客户端行为 |
| V04 / P1 | 仅标注 default visibility，入口仍可能被 version script 隐藏或 archive/dead stripping 移除 | 分别规定入口对象的保留与最终导出；Android 白名单新增唯一入口，Apple 确认最终导出 |
| V05 / P1 | 把关闭功能宏一律解释为“符号不存在”，会删掉原本仍可调用的错误/空操作 API | 地址仅依据实际符号实现存在性；原函数内部的功能判断继续由上游处理，bytecode 禁用时仍有非空入口 |
| V06 / P1 | 为缺失符号设计通用错误返回，会破坏 `void`/bool/整数等契约，并可能在无 isolate 时错误创建 Dart error | 缺失实现直接表项 NULL，不编译对应跳转；所有引用/类型断言也受同一存在性条件保护 |
| V07 / P1 | 只比较扩展版本或 Dart 版本字符串，不能保证函数指针签名、结构体返回与回调 ABI 一致 | 独立协议版本和严格 public API ABI ID；确定 manifest/hash 算法；按精确原型还原地址；目标布局和编译断言验证 |
| V08 / P1 | 并发初始化直接填全局变量，会让其他线程读到半张表；失败的 once 初始化可能永久无法重试 | 临时构建、完整校验后发布不可变缓存；初始化与调用的同步契约明确；失败不发布并允许显式重试 |
| V09 / P1 | `RTLD_DEFAULT` 或自动搜索任意 provider 可能绑定错误 VM，违反单 VM 要求 | 宿主显式传入引导地址，或只在已确定 Engine 模块句柄查询；拒绝原名兼容缓存重绑；客户端不带 VM |
| V10 / P2 | 表中某项 NULL 被当成结束标志，或生成时排序与比较器不同，可能漏掉其后的 API | 显式 entry_count、ASCII/strcmp 同序、名字唯一；初始化校验；已知缺失与未知名字分别记录 |
| V11 / P2 | 接受更大 entry_size 后仍用本地 sizeof 索引，会在第 2 项开始读错地址 | v1 严格匹配 entry_size；描述符只允许兼容尾部扩展，读取前检查 struct_size |
| V12 / P2 | 缓存地址并不保持动态模块、VM 和对象存活；cleanup 后继续调用仍可能崩溃 | 明确 provider/缓存/VM 的不同寿命；不支持热替换；调用方负责存续与生命周期，取表不启动 VM |
| V13 / P2 | 名称查询 helper 每次仍做字符串查找，会违背后续 O(1) 约定 | 初始化批量二分；后续按类型化字段或本地固定 API ID 取缓存；NULL 也缓存 |
| V14 / P2 | 正则数量检查不足以可靠生成复杂 C 原型 | 用固定 Clang AST/预处理及权威清单生成，C/C++ 签名校验；宏条件对照真实定义，不只看头文件 |
| V15 / P2 | 修改 FM 配置不会改变已经发布的 DM 静态库 | 先将 provider 纳入 DM 离线源码构建并发布，再由 FM 消费新成品；不重新链接另一份 VM |
| V16 / P2 | “API 已开放”等同“任何线程/Release 都可用”会导致错误调用 | 保留原版上下文、entry-point、Product 等契约；功能位仅说明已编入的能力，不代表服务已运行 |
| V17 / P2 | 同名兼容适配容易被描述为完全等价于原函数 | 明确函数地址身份和堆栈帧可能变化；保证正常调用原名/原型，不承诺地址身份相等 |
| V18 / P2 | 本地清单项未找到却直接当成 NULL，可能掩盖清单与 provider 不一致 | 严格 ABI 下缺少已知名称为无效/不完整表，初始化失败；宏裁剪必须保留同名 NULL 项 |
| V19 / P1 | 维持 iOS 原版符号导出而 Android 隐藏，会诱发两套映射/绑定路径，难以统一防递归与兼容规则 | 根据后续要求统一两端仅通过独立引导入口访问完整 Dart API；原版及后缀函数内部绑定，客户端逻辑完全共用。明确现有 iOS 直接访问者需迁移；最终导出隐藏规则和原版 DL 都要验收 |

## 源码证据与核对边界

- `runtime/lib/ffi.cc` 的原版 DL 使用静态数组和独立静态描述符，可验证函数表导出模式成立；本设计不会修改这张表。
- `runtime/include/dart_api_dl.c` 初始化期间解析函数地址，日常调用走指针；本设计只借鉴生命周期，查找算法独立改为二分。
- `runtime/vm/dart_api_impl.cc` 中 bytecode、Kernel、服务等 API 的裁剪通常发生在函数体内部；不能从功能宏直接推断链接符号消失。
- 当前 Android `android_exports.lst` 明确 `local: *`；新增入口必须进入白名单，单改 C 声明不足以对外开放。
- 当前 FM runtime patch 消费 DM 的预构建 archive；provider 必须进入真实 DM 成品，不能只存在于 FM Dart 源码工作树。
- 重新核对三个头文件的声明数量和 DL 集合关系：307 = 41 + 266。这只是覆盖范围证据，尚不是对 307 个签名或所有宏组合的编译证明。

旧 iOS 产物的 310 个 `Dart_*` 动态导出包含上述全部 307 项，另有 `Dart_ClearCurrentThreadOwnsIsolate_ForTesting`、`Dart_IsolateRunnableHeapSizeMetric`、`Dart_IsolateRunnableLatencyMetric`。三者在 `runtime/vm/dart_api_impl.cc` 中直接定义或通过 `ISOLATE_METRIC_LIST` 生成，并非这三个公开头文件中的声明。隐藏导出规则覆盖全部 310 项；拟议完整 API 扩展表仍以公开声明的 307 项为范围，不自动纳入内部测试/指标函数。

## iOS 当前调用依赖补充核对

后续对“iOS 哪些代码使用原 API”的只读核对结果如下。这里区分 Engine 内部直接链接与 Engine 外部依赖动态导出，前者不会因为隐藏动态符号而需要迁移到扩展表。

| 位置 | 使用情况 | 是否需要 Engine 动态导出原 API |
| --- | --- | --- |
| Engine `runtime/dart_vm_initializer.cc`、`dart_vm.cc` | VM 初始化/清理、flags 与服务回调，例如 `Dart_Initialize`、`Dart_Cleanup`、`Dart_SetVMFlags` | 不需要，同 Engine 内部链接 |
| Engine `runtime/dart_isolate.cc` | isolate 创建、root/library 查询、入口启动、Native Assets resolver | 不需要，同 Engine 内部链接 |
| Engine `lib/ui/dart_runtime_hooks.cc`、`dart_ui.cc`、`plugins/callback_cache.cc` | `dart:ui` 初始化、运行时钩子和回调库查询，使用 `Dart_LookupLibrary`、`Dart_Invoke` 等 | 不需要，同 Engine 内部链接 |
| Engine `third_party/tonic/` | C++/Dart 转换、消息处理、scope 与持久句柄 | 不需要，同 Engine 内部链接 |
| Engine `shell/platform/darwin/ios/` 的 C/C++/Objective-C/Swift 源码 | 未发现直接引用 `Dart_*`；通过 Flutter 公共 runtime 层工作 | 未发现此类外部需求 |
| DM 自身 `runtime/core/src/dart_adapter.cc`、`dm_runtime.cc` | 独立 DM 宿主使用初始化、库查询、调用、句柄和端口 API；不表示 Flutter 使用了 DM 业务 session 层 | 既有独立宿主直接链接其 VM，无须依赖 Flutter 的动态导出 |
| FM iOS Probe/端到端 Runner 测试工程 | 所查 native 源码未发现直接访问原 API；App.framework 是 AOT 程序产物 | 所查二进制未发现原 API 动态导入 |
| FM `tools/engine_artifacts.py`、`build_sdk.py` | 检查 VM API 定义数量，不执行 API | 读取完整定义符号信息，不是要求动态导出；实施隐藏后须保持该验收语义 |

实际检查了 `ios-simulator-release/Probe.app` 和 `ios-simulator-end-to-end/.../iphonesimulator/Runner.app` 各自的主程序、`App.framework/App`、`Flutter.framework/Flutter`，共六个 Mach-O 文件：`nm -u` 均未发现 `_Dart_*` 导入。它说明这些保留测试产物没有按原名动态导入 VM API，不替代隐藏导出之后的重新构建/运行验证，也不能排除任意第三方通过运行时名称构造做动态查询。

原先设计中“已有 iOS 直接访问者需迁移”是兼容边界说明，并不是已经识别出本仓库存在这样的 App/插件。当前已检查工程未发现这类外部依赖；仓库外插件不在本次核对范围。

## 后续实施的放行证据

1. 清单、生成物和 ABI manifest 一致，C/C++ 编译与真实符号缺失 fixture 通过。
2. Android/Apple 最终链接和入口导出正确，原版及后缀符号均隐藏；同一客户端走相同缓存路径，原名兼容模式不递归、不抢占、不引入第二份 VM。
3. 二分/缓存/并发与失败重试通过，调用路径不重新查名字。
4. 原版 DL 回归和移动端合法上下文内的代表性端到端调用通过；真机运行与模拟器结果分别记录。

完整 API 扩展目前完成的是设计文档与自审，不把上述计划整体标记为已通过。新增 C SDK 之外的原始 Embedder API 导出也不自动改变 DM 业务编译策略或 Flutter 的生命周期所有权。

## 已实施的 iOS 动态导出隐藏

离线补丁 `fm-offline/required/patches/0027-ios-hide-dart-api-exports.patch` 仅调整 iOS Engine 最终 dylib 链接：使用 `_Dart_*` unexported symbols 规则，真机/模拟器共用，不修改原 API 源码或 dm runtime 静态库。静态库原有符号仍供 Engine 内部直接链接；本次未加入新的 `Dm_GetEmbedderApiV1` 入口。

实际重建 Android、iOS 真机及 iOS 模拟器 arm64 Release Engine 后，验证结果如下：

- 两种 iOS 动态库均从 2,378 个导出减为 2,068 个，恰好移除全部 310 个 `Dart_*`；其余导出集合逐项一致。
- 原 310 个 Dart 函数的定义全部保留在库内部；三项关键 VM API 各定义一次。Android 原 API 导出仍为零。
- 两份 iOS dm runtime archive 的 SHA-256 均与既有发布包一致，没有重建或修改 dm。
- Release 模拟器原生探针启动、首帧和原生通道通过；运行时原名 `dlsym` 查不到 `Dart_Initialize`、`Dart_PostInteger`，但 `Dart_InitializeApiDL` 成功填充全部 41 个当前 DL 函数指针，`Dart_CurrentIsolate_DL` 和 `Dart_PostInteger_DL` 的消息往返通过。
- Python 回归 27 项、Flutter Tools 兼容回归 138 项通过。iOS 真机目前验证构建/链接和产物，不代表真机运行验收。

导出集合和静态库证据位于 `fm-offline/build/metadata/ios-dart-exports-verification.json`，DL/模拟器运行证据位于 `fm-offline/build/tests/ios-simulator-release/result.json`、`application.log`、`unified.log`。`tools/engine_artifacts.py` 已将原 API 导出为零和必要公共 Flutter 入口保留纳入每次产物验收；`tools/verify_ios_simulator_engine.py` 保留上述真实 DL 回归。

完整 SDK 已重新生成到 `fm-offline/dist/2026-12-07_14-07-05-850332/fm-sdk`。独立发布目录在禁网且禁止读取 FM 构建输入和整个 dm-offline 的条件下，通过 CLI、dm/dmr、集成后端、离线创建/Pub/analyze 和标准 iOS 模拟器 Release App 构建；发布证据在 `fm-offline/build/metadata/sdk-distribution.json`。另外 8 项真实字体子集集成测试通过。Android/iOS/主机的编译对象缓存及被替换的临时主机产物均已清理。
