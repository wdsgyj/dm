# Dart C API 的 Engine 环境依赖清单

核对日期：2026-12-07。范围是本工程固定的 Dart 3.14.2（`00891b1a251ec6b56a9819c6e2fedad7a9de5372`）中 `dart_api.h`、`dart_native_api.h`、`dart_tools_api.h` 的公开函数，以及 `_DL` 访问方式。不包含 Flutter 自身的 Embedder API；`dart_tools_api.h` 本身也不承诺稳定接口。升级 Dart 后应重新核对。

这里的“可用”必须分成四层：函数能否被调用方访问、VM 是否编入对应功能、程序是否包含所需代码/资源、当前调用状态是否符合要求。存在函数符号只证明第一层。以下列出影响功能的编译分支及主要的间接依赖；不把仅用于断言、计时的条件分支当成整项功能被禁用。

## 1. 所有 API 都要先检查访问路径

| 调用方式 | 判断依据 | 局限 |
| --- | --- | --- |
| 在 Engine 内部链接 | 最终链接是否保留并解析了目标函数；头文件和 VM 版本是否匹配 | 静态库里有函数不代表插件可以访问 |
| 插件直接链接/查找 `Dart_*` | Android 检查最终 ELF 的动态导出表；iOS 检查最终 Mach-O 导出表及实际加载范围 | `nm`/`dlsym` 找到地址仍不能证明功能启用 |
| `dart_api_dl.c` 的 `Dart_*_DL` | 将当前 VM 的 `NativeApi.initializeApiDLData` 传给 `Dart_InitializeApiDL`，检查返回 0，并检查所需函数指针非空 | 只支持 `dart_api_dl.h` 列出的子集；同一 major 下 minor 不同也可能初始化成功但缺少函数 |
| Engine 提供自定义桥接接口 | 桥接接口版本、函数表与功能位，及其所连接的那一份 VM | 这是宿主自己的接口，需要宿主实现 |

`_DL` 子集主要提供错误、句柄、部分 isolate/scope、端口通信和 null 操作；不提供 `Dart_Invoke`、字符串转换、bytecode 加载、VM 初始化等完整 Embedder 能力。`dart_api_dl.c` 从 VM 给出的表中取函数地址，不是用 `dlsym` 查找所有公开 API。三个公开头文件中未纳入当前 DL 函数表的 266 个函数，见[逐项清单](DART-API-NOT-IN-DL.md)。

本次只读检查当前 FM 最终 Engine 文件的结果：

| 产物 | `Dart_*` 导出情况 |
| --- | --- |
| Android arm64 Release `libflutter.so` | 动态导出表中没有 `Dart_*` 函数 |
| iOS arm64 Release `libFlutter.dylib` | 0027 链接补丁后，动态导出表中没有 `Dart_*` 函数 |
| iOS 模拟器 arm64 Release `libFlutter.dylib` | 与真机一致，动态导出表中没有 `Dart_*` 函数 |

这是本工程实际构建产物的结果，不是 Flutter 各版本的统一保证。Android 使用 NDK `llvm-nm -D --defined-only`，iOS 使用 `nm -gU` 检查。0027 前的两种 iOS 库各有 310 个 `Dart_*` 导出；隐藏后原函数定义仍全部保留在库内部，原版 DL 已通过模拟器实际调用验证。独立完整 API 取表入口尚未实施，不能将隐藏导出等同于已提供新入口；证据见[Review](DM-EMBEDDER-API-EXPORT-REVIEW.md#已实施的-ios-动态导出隐藏)。

## 2. Kernel 加载、JIT 与内置前端

判断 VM 执行模式可以调用 `Dart_IsPrecompiledRuntime()`：`true` 表示 AOT runtime。它不表示是否启用了 bytecode，也不能反向证明内置前端服务或 AOT 编译器存在。

| API（完整名称） | 功能成立的必要条件 | 条件不满足时 |
| --- | --- | --- |
| `Dart_LoadScriptFromKernel`、`Dart_LoadLibraryFromKernel`、`Dart_LoadLibrary` | 非 `DART_PRECOMPILED_RUNTIME`；输入是兼容 Kernel；满足 root library 等加载状态要求 | AOT 返回错误 `Cannot compile on an AOT runtime` |
| `Dart_CreateIsolateGroupFromKernel` | 非 AOT runtime；兼容 Kernel 和初始化资源 | AOT 不支持；内部初始化路径存在 `UNREACHABLE()`，不能用试调用探测 |
| `Dart_LoadModuleSnapshot` | 非 AOT runtime；兼容的 JIT module snapshot | AOT 返回不支持 module snapshot 的错误 |
| `Dart_CreateSnapshot` | 非 AOT runtime；满足生成 snapshot 的状态要求 | AOT 返回错误 |
| `Dart_CreateAppJITSnapshotAsBlobs` | 非 AOT runtime，且非 IA32 | 返回错误；支持时也会终止辅助 isolates，不能作为无副作用探针 |
| `Dart_CompileAll`、`Dart_SortClasses` | 非 AOT runtime | AOT 返回错误 |
| `Dart_FinalizeAllClasses` | 非 AOT runtime | AOT 返回“所有类已完成 finalization”的错误；不意味着 AOT 不能创建普通对象 |
| `Dart_CompileToKernel`、`Dart_KernelListDependencies` | 非 AOT runtime；宿主还须提供可启动的 Kernel isolate、前端快照/资源和对应回调 | AOT 返回 `status=Unknown` 及 unsupported 错误；JIT 缺服务资源也不能完成操作 |
| `Dart_IsKernelIsolate` | 非 AOT runtime 才可能为真；传入的 isolate 确实为 Kernel isolate | AOT 固定 `false` |
| `Dart_KernelIsolateIsRunning` | 非 AOT runtime，且 Kernel isolate 已启动 | AOT 固定 `false`；JIT 下 `false` 也可能只是尚未启动 |
| `Dart_KernelPort` | 非 AOT runtime，且 Kernel 服务有可用端口 | AOT 返回 0，不是可用端口 |

`Dart_LoadModuleSnapshot`、AOT deferred loading 和 bytecode dynamic module 是三条不同路径。已经在外部生成 Kernel 后，加载 Kernel 本身不要求 VM 内部再运行 CFE；`Dart_CompileToKernel` 才依赖内置前端服务。

## 3. Bytecode 解释执行

| API | 功能成立的必要条件 | 条件不满足时 |
| --- | --- | --- |
| `Dart_LoadScriptFromBytecode` | `DART_DYNAMIC_MODULES`；兼容 bytecode；尚未加载 root library；符合线程、scope 等约束 | 没编入动态模块时返回 `Cannot load bytecode as dynamic modules are disabled` |
| `Dart_LoadLibraryFromBytecode` | `DART_DYNAMIC_MODULES`；兼容 bytecode，以及模块所依赖的宿主接口/定义 | 同上 |

`DART_DYNAMIC_MODULES` 来自构建参数 `dart_dynamic_modules`。这与是否为 AOT runtime 是不同维度：启用该功能的 AOT runtime 可以解释 bytecode，不需要再放入第二份 VM。

没有公开的 `Dart_SupportsBytecode()` 查询。应以实际链接 VM 的编译配置或宿主提供的能力信息判断。`Dart_IsBytecode()` 只检查四字节 magic，既不证明 VM 支持解释执行，也不是完整文件校验。

即使功能已编入，也需要匹配 bytecode 格式版本、宿主动态接口、所保留的代码与加载时状态。不要将 `Dart_LoadScriptFromBytecode` 用作给已有 Flutter root library 添加库的入口。

## 4. AOT 编译器能力

以下属于 **AOT 编译器进程** 的能力，通常由 `gen_snapshot` 使用。普通 JIT VM 和手机上的 AOT runtime 都不能因此获得这些功能。

| API | 功能成立的必要条件 | 条件不满足时 |
| --- | --- | --- |
| `Dart_Precompile` | 定义 `DART_PRECOMPILER`，非 IA32，并启用 `--precompilation`；满足编译生命周期 | 返回不支持 AOT 编译或未设置 flag 的错误 |
| `Dart_CreateAppAOTSnapshotAsAssembly`、`Dart_CreateAppAOTSnapshotAsAssemblies` | `DART_PRECOMPILER`、非 IA32；正确完成预编译并提供写入回调 | 返回错误 |
| `Dart_CreateAppAOTSnapshotAsElf`、`Dart_CreateAppAOTSnapshotAsElfs` | 同上 | 返回错误 |
| `Dart_CreateAppAOTSnapshotAsBinary` | 同上；PE/COFF object 还限定 Windows x64 目标 | 返回错误 |
| `Dart_CreateAppAOTSnapshotAndRelocatableObject` | 同上；目前只支持 `Dart_AotBinaryFormat_MachO_Dylib` | 返回错误 |
| `Dart_WriteCallbackStub` | `DART_PRECOMPILER`、非 IA32；正确的编译状态和写入回调 | 返回错误 |
| `Dart_LoadingUnitLibraryUris` | `DART_PRECOMPILER`、非 IA32；存在对应 loading unit 的编译元数据 | 返回错误；这是编译期查询，不是运行时加载接口 |
| `Dart_GetObfuscationMap` | `DART_PRECOMPILER` 且非 AOT runtime；实际生成混淆映射 | 不支持时返回错误；支持但未混淆时可以返回空映射 |

不能以 `Dart_IsPrecompiledRuntime() == false` 判断上述 API 可用，也不能在正在运行的 Flutter Engine 内试做一次预编译来探测。

## 5. VM Service、调试暂停与热重载

| API | 功能成立的必要条件 | Product/AOT 中的行为 |
| --- | --- | --- |
| `Dart_InvokeVMServiceMethod` | 非 `PRODUCT`；VM Service 及其资源、回调已经可用；满足调用线程要求 | Product 返回 `false` 和不支持 VM Service 的错误 |
| `Dart_RegisterIsolateServiceRequestCallback`、`Dart_RegisterRootServiceRequestCallback` | 非 Product；VM Service 实际使用注册项 | Product 空操作 |
| `Dart_SetEmbedderInformationCallback`、`Dart_SetDartLibrarySourcesKernel` | 非 Product；有相应服务消费者 | Product 空操作 |
| `Dart_SetServiceStreamCallbacks`、`Dart_ServiceSendDataEvent` | 非 Product；服务/订阅流有效 | Product 返回 `nullptr`，但没有完成注册/发送，不能把它当成能力证明 |
| `Dart_HandleServiceMessages` | 非 Product；存在相应服务消息处理环境 | Product 固定 `true`，不证明服务可用 |
| `Dart_HasServiceMessages` | 非 Product；确实有待处理服务消息 | Product 固定 `false` |
| `Dart_ShouldPauseOnStart`、`Dart_IsPausedOnStart`、`Dart_ShouldPauseOnExit`、`Dart_IsPausedOnExit` | 非 Product；查询当前 isolate 状态 | Product 固定 `false` |
| `Dart_SetShouldPauseOnStart`、`Dart_SetPausedOnStart`、`Dart_SetShouldPauseOnExit`、`Dart_SetPausedOnExit` | 非 Product；满足 isolate 生命周期要求 | Product 传 `true` 会 **FATAL 终止进程**，传 `false` 为空操作 |
| `Dart_SetFileModifiedCallback` | 非 Product 且非 AOT runtime | 其他情况返回 `nullptr`，不注册回调 |
| `Dart_IsReloading` | 非 Product 且非 AOT runtime；当前 group 正处于 reload | Product 或 AOT 固定 `false` |

完整 hot reload 还依赖源程序/Kernel、前端与 Engine 的服务集成。Profile 即使不是 Product，只要运行 AOT，也不能获得 JIT hot reload。以上头文件没有单独的公开 `Dart_Reload()` 函数。`Dart_IsServiceIsolate()` 只是身份查询。

## 6. Timeline、CPU profiler、堆分析

| API | 功能成立的必要条件 | 未编入时 |
| --- | --- | --- |
| `Dart_SetEnabledTimelineCategory` | `SUPPORT_TIMELINE`，且类别配置有效 | 返回 `false` |
| `Dart_RecordTimelineEvent` | `SUPPORT_TIMELINE`；VM 活跃、对应 stream 开启且 recorder 接受事件 | 空操作 |
| `Dart_SetTimelineRecorderCallback` | `SUPPORT_TIMELINE`；接收事件还要求 `timeline_recorder=callback` 和对应 stream 开启 | 空操作 |
| `Dart_StartProfiling`、`Dart_StopProfiling`、`Dart_ThreadDisableProfiling`、`Dart_ThreadEnableProfiling` | `DART_INCLUDE_PROFILER`；线程等状态满足各自契约 | 空操作 |
| `Dart_DumpNativeStackTrace` | `DART_INCLUDE_PROFILER`；平台和传入 context 满足要求 | 空操作 |
| `Dart_WriteProfileToTimeline` | 非 Product；profiler 正在运行；相应 VM Service RPC 可用 | Product 固定 `false`；其他前提不满足也会失败 |
| `Dart_EnableHeapSampling`、`Dart_DisableHeapSampling`、`Dart_RegisterHeapSamplingCallback`、`Dart_ReportSurvivingAllocations`、`Dart_SetHeapSamplingPeriod` | 非 Product，或显式定义 `FORCE_INCLUDE_SAMPLING_HEAP_PROFILER`；报告还需要有效 isolate 等状态 | 空操作 |
| `Dart_WriteHeapSnapshot` | `DART_ENABLE_HEAP_SNAPSHOT_WRITER`；有效当前 isolate group 和写入回调 | 返回错误字符串 `VM is built without the heap snapshot writer.`；调用方负责释放 |

宏的判断依据在 `runtime/vm/globals.h`：

- 未定义 `DART_DISABLE_TIMELINE` 时，定义 `SUPPORT_TIMELINE`。**Release 不等于关闭 Timeline。**
- 非 Product，或同时具有 `SUPPORT_TIMELINE` 与 `SUPPORT_PERFETTO` 时，定义 `DART_INCLUDE_PROFILER`。
- 非 Product 默认启用 heap snapshot writer；Product 可以显式编入。
- 是否编入 profiler 与是否已启动采样也要分别判断。

下列接口不应因为 Product 或 Timeline 关闭而被误判：

- `Dart_TimelineGetMicros`、`Dart_TimelineGetTicks`、`Dart_TimelineGetTicksFrequency` 直接读取系统单调时钟。
- `Dart_IsolateGroupHeapOldUsedMetric`、`Dart_IsolateGroupHeapOldCapacityMetric`、`Dart_IsolateGroupHeapOldExternalMetric`、`Dart_IsolateGroupHeapNewUsedMetric`、`Dart_IsolateGroupHeapNewCapacityMetric`、`Dart_IsolateGroupHeapNewExternalMetric` 在 Product 中仍读取实际指标；需要有效 group。
- UserTag 的公开操作也不等于必须启用 CPU profiler。

`Dart_FunctionOwner`、`Dart_SetWeakHandleReturnValue` 的实现中也有 `DEBUG` 分支，但它们只增加内部校验，不构成功能开关；`Dart_New` 等接口的部分 Debug 分支同理。

## 7. API 本身存在，但依赖 AOT 保留的代码和元数据

| API | 额外判断依据 |
| --- | --- |
| `Dart_GetClass`、`Dart_GetType`、`Dart_GetNullableType`、`Dart_GetNonNullableType` | 目标库、类、类型信息仍存在，名称可解析；符合 entry-point 验证 |
| `Dart_New`、`Dart_Allocate`、`Dart_AllocateWithNativeFields` | 类允许从 native 分配，所需 allocation stub 已保留；构造调用还需要保留构造函数 |
| `Dart_InvokeConstructor`、`Dart_Invoke` | 目标函数/构造函数存在，允许 native 调用，参数匹配；相关调用入口已保留 |
| `Dart_GetField`、`Dart_SetField` | 所需字段/getter/setter 及其 native 访问入口已保留；对象和操作本身合法 |
| `Dart_GetStaticMethodClosure` | 静态函数存在，允许获取 closure，且编译时保留了对应 tear-off |
| `Dart_LookupLibrary`、`Dart_RootLibrary` | 目标库已经加载且未因裁剪消失；root library 已建立 |
| `Dart_InvokeClosure` | 输入确实是有效且可调用的 closure，参数匹配；它本身不需要重新按名称查找函数 |

从 native 按名访问的入口应按官方规范使用 `@pragma('vm:entry-point')` 或适当的 `get`/`set`/`call` 形式，并保留所需类、构造函数与名称。`FLAG_verify_entry_points` 控制 API 入口检查，JIT 也可能做该检查；关闭验证不能恢复已经被 tree shaking 删除的代码，也不能补出缺失的 AOT 入口。

这类限制作用于具体程序/目标，不表示 `Dart_Invoke` 等 C API 在 Release 中整体不可用。Bytecode 的 `dyn-module:entry-point` 是另一种 pragma，不能与 `vm:entry-point` 混用。

## 8. 宿主资源、平台链接和 deferred loading

| API | 判断依据 |
| --- | --- |
| `Dart_SetNativeResolver`、`Dart_GetNativeResolver`、`Dart_GetNativeSymbol` | 库句柄有效；宿主已提供匹配的 native resolver/symbol 回调；目标实现被链接保留 |
| `Dart_SetFfiNativeResolver`、`Dart_InitializeNativeAssetsResolver` | 宿主 resolver、native assets 映射/加载回调、实际二进制资源和平台符号解析路径完整；目标 ABI 匹配 |
| `Dart_SetLibraryTagHandler` | 对应加载路径确实使用 handler，宿主能提供所需资源；注册它不会使 AOT 获得 Kernel/JIT 能力 |
| `Dart_SetEnvironmentCallback` | 宿主所设置的回调与相应编译流程匹配；不能用它修改 AOT 中已经常量求值的环境结果 |
| `Dart_SetDeferredLoadHandler`、`Dart_DeferredLoadComplete`、`Dart_DeferredLoadCompleteError` | 程序预先生成了对应 loading units；ID、program hash、snapshot 格式/架构与主程序匹配；宿主完成实际加载并遵守缓冲区寿命约束 |
| `Dart_CreateIsolateGroup` | 输入 snapshot 的模式、版本、特性、架构等与当前 VM 匹配；AOT 不能使用 JIT snapshot，JIT 也不能使用 AOT snapshot |
| `Dart_FinalizeLoading` | 有符合要求的加载状态；在 AOT/Product 仍有有效工作，只是跳过不适用的编译/调试步骤 |

Deferred loading 用于加载同一 AOT 程序预先划分的部分，不是任意新 Dart 模块的加载接口。普通 native/FFI resolver 注册函数没有上述 bytecode/JIT 编译开关，但注册成功不证明某个外部符号能够解析。

## 9. 生命周期与线程约束

这些通常不是“Engine 编译时删掉了 API”，而是只有 VM/Engine 的所有者才能在正确时机使用：

| API/操作 | 判断依据 |
| --- | --- |
| `Dart_SetVMFlags`、`Dart_Initialize`、`Dart_Cleanup` | 进程级 VM 生命周期由谁管理；设置 flags 应在初始化之前。Flutter 插件不能对已初始化的 VM 再初始化或自行清理 |
| `Dart_CreateIsolateGroup`、`Dart_CreateIsolateGroupFromKernel`、`Dart_CreateIsolateInGroup`、`Dart_IsolateMakeRunnable`、`Dart_ShutdownIsolate` | 对应 API 要求的当前 isolate 状态、group/member 状态、创建/清理回调及 Engine 调度所有权 |
| `Dart_EnterIsolate`、`Dart_ExitIsolate`、`Dart_EnterScope`、`Dart_ExitScope` | 正确线程、isolate 未被其他线程占用、scope 成对；不得抢占 Engine 正在使用的 isolate |
| `Dart_RunLoop`、`Dart_RunLoopAsync`、`Dart_HandleMessage` 等消息处理接口 | 与宿主 event loop 和任务线程的分工一致 |
| `Dart_GetNativeArgument` 等 native 参数读取、`Dart_SetReturnValue` 等返回值接口 | 只能操作当前 native 调用提供的有效 `Dart_NativeArguments` |
| 普通对象/字符串/集合/typed data/句柄 API | 遵守各自的当前 isolate、scope、对象类型、内存所有权与 GC 约束；有些操作还会执行 Dart 代码 |
| `Dart_ExecuteInternalCommand` | 头文件明确仅供内部测试；command 及参数依赖内部实现，不提供稳定能力探测契约，未知 command 进入 `UNREACHABLE()` |

`Dart_CurrentIsolate()` 可以辅助检查当前上下文，但不能证明线程允许执行任何指定操作。错误调用有时会触发断言或 FATAL，而不是返回可捕获的 Dart 错误。

## 10. 当前 FM Release 的具体结论

当前 FM 使用发布的 DM SDK `2026-12-04_18-09-26-322` 中的移动端 AOT runtime，仍然只有一份 VM。实际 DM 构建元数据和 FM 配置显示：

| 配置/能力 | 当前结果 |
| --- | --- |
| VM 执行模式 | AOT runtime（`runtime/engine:dart_engine_aot_static` → `libdart_aotruntime`） |
| `is_product` / `dart_runtime_mode` | `true` / `release` |
| `dart_dynamic_modules` | `false`：两项 bytecode 加载 API 当前不能加载 |
| `exclude_kernel_service` | `true`；同时 AOT runtime 本身不支持 Kernel 编译/JIT |
| VM Service、调试暂停、hot reload | Product/AOT 限制，不能使用上述对应能力 |
| AOT 编译器 API | 手机 runtime 不含 `DART_PRECOMPILER`；应由外部 `dm` 内集成的 `gen_snapshot` 执行 |
| `dart_support_perfetto` | `false`；按当前 Product 的宏条件不包含 CPU profiler |
| Timeline | 不能因 Release 推断禁用；Android/iOS 在所核对 GN 规则中不因 Release 自动加 `DART_DISABLE_TIMELINE`，是否输出仍取决于 stream/recorder |
| 堆采样、heap snapshot writer | Product 默认不含；若以后显式加入相关宏，需更新能力结论 |
| 普通对象、字符串、句柄及调用 API | VM 内部具备对应能力；外部调用还受平台导出、上下文和目标 entry-point 限制 |

实际链接 VM 的配置比只看 Flutter 的 GN 参数更有证明力，因为当前 Engine 消费 DM 预构建的 runtime。

没有一个公开查询能完整回答所有 API 的可用性。可靠判断顺序是：最终产物的访问路径 → 实际 VM 构建功能 → 程序和宿主资源 → 当前线程/生命周期。`Dart_IsVMFlagSet()` 只回答指定布尔 flag 是否被设置为 true，不能通用地查询编译功能；`Dart_IsPrecompiledRuntime()` 也只回答 AOT runtime 身份。

若以后需要统一对外查询，可以让持有这份 VM 的宿主提供带版本的函数表和能力位，区分“未暴露”“未编入”“当前未启用”“状态不允许”。后续讨论形成了[独立完整 API 导出设计](DM-EMBEDDER-API-EXPORT-DESIGN.md)与[设计 Review](DM-EMBEDDER-API-EXPORT-REVIEW.md)，完整桥接仍处于设计阶段；单独的 iOS 导出隐藏已通过链接配置实施并验证，没有修改 dm runtime。插件也不应为了补符号而再链接第二份 DM VM。

## 核对来源

- [固定 Dart 版本](../dm-offline/required/metadata/upstream.json)。
- [dart_api.h](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/include/dart_api.h)、[dart_native_api.h](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/include/dart_native_api.h)、[dart_tools_api.h](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/include/dart_tools_api.h)。
- [dart_api_impl.cc](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/vm/dart_api_impl.cc)、[native_api_impl.cc](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/vm/native_api_impl.cc)、[dart.cc](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/vm/dart.cc)。
- [功能宏 globals.h](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/vm/globals.h)、[runtime/BUILD.gn](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/BUILD.gn)。
- [_DL 函数表](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/include/dart_api_dl.h)、[_DL 初始化实现](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/include/dart_api_dl.c)。
- [AOT native entry-point 规范](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/docs/compiler/aot/entry_point_pragma.md)。
- 本机核对的实际构建元数据：`dm-offline/build/metadata/distributions/2026-12-04_18-09-26-322/upstream/android-arm64/release/runtime-result.json`、`ios-arm64/release/build.json`、`ios-simulator-arm64/release/build.json`；FM 的 `build/metadata/gn-configurations.json` 与 `engine-build-*.json`。这些是可清理的构建记录，本表保存的是本次核对结论。
