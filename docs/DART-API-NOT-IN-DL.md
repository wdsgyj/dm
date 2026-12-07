# 未纳入 Dart API DL 子集的完整函数清单

核对日期：2026-12-07。依据本工程固定的 Dart 3.14.2（`00891b1a251ec6b56a9819c6e2fedad7a9de5372`）。范围与[Engine 环境依赖清单](DART-EMBEDDER-API-CAPABILITIES.md)一致：`dart_api.h`、`dart_native_api.h`、`dart_tools_api.h` 中通过 `DART_EXPORT` 直接声明的公开函数。不包含回调 typedef、宏、Flutter Embedder API 或其他 Dart 扩展头文件。

从三个头文件提取函数名，与 `dart_api_dl.h` 的 `DART_NATIVE_API_DL_SYMBOLS` 和 `DART_API_DL_SYMBOLS` 做集合差，得到 **266 个未纳入函数**。以下逐个列出，沿用头文件的功能分区。代码块中的 `();` 仅表示函数名，**不是函数原型，也不表示没有参数**。

| 头文件 | 公开函数总数 | 纳入当前 DL 表 | 未纳入 |
| --- | ---: | ---: | ---: |
| `dart_api.h` | 272 | 36 | 236 |
| `dart_native_api.h` | 8 | 5 | 3 |
| `dart_tools_api.h` | 27 | 0 | 27 |
| **合计** | **307** | **41** | **266** |

“未纳入”表示没有对应的受支持 `Dart_函数名_DL` 入口，不能靠 `Dart_InitializeApiDL()` 获得它；不表示原函数实现不存在或功能必然关闭。Engine 内部链接、平台直接导出或宿主桥接可能提供其他访问路径，具体能力仍要检查 VM 构建和调用上下文。

`DART_API_DEPRECATED_DL_SYMBOLS` 还声明了 `Dart_UpdateExternalSize_DL` 和 `Dart_UpdateFinalizableExternalSize_DL`。在这个版本的 `dart_api_dl.c` 中，它们绑定到本地的 deprecated 空操作实现，不从 VM 函数表解析；这两个原始名字也不在上述三个头文件当前声明的 307 个函数内，因此不计入 41 或 266。

## dart_api.h：236 个未纳入函数

### 句柄相关的字符串表示与相等性（2 个）

```c
Dart_ToString();
Dart_IdentityEquals();
```

### 初始化与全局配置（6 个）

```c
Dart_VersionString();
Dart_IsolateFlagsInitialize();
Dart_Initialize();
Dart_Cleanup();
Dart_SetVMFlags();
Dart_IsVMFlagSet();
```

### Isolate、内存通知与性能控制（32 个）

```c
Dart_CreateIsolateGroup();
Dart_CreateIsolateInGroup();
Dart_CreateIsolateGroupFromKernel();
Dart_ShutdownIsolate();
Dart_CurrentIsolateData();
Dart_IsolateData();
Dart_CurrentIsolateGroup();
Dart_CurrentIsolateGroupData();
Dart_CurrentIsolateGroupId();
Dart_IsolateGroupData();
Dart_DebugName();
Dart_DebugNameToCString();
Dart_IsolateServiceId();
Dart_KillIsolate();
Dart_NotifyIdle();
Dart_EnableHeapSampling();
Dart_DisableHeapSampling();
Dart_RegisterHeapSamplingCallback();
Dart_ReportSurvivingAllocations();
Dart_SetHeapSamplingPeriod();
Dart_NotifyDestroyed();
Dart_NotifyLowMemory();
Dart_SetPerformanceMode();
Dart_StartProfiling();
Dart_StopProfiling();
Dart_ThreadDisableProfiling();
Dart_ThreadEnableProfiling();
Dart_AddSymbols();
Dart_CreateSnapshot();
Dart_IsKernel();
Dart_IsBytecode();
Dart_IsolateMakeRunnable();
```

### 消息处理与运行循环（20 个）

```c
Dart_SetMessageNotifyCallback();
Dart_GetMessageNotifyCallback();
Dart_ShouldPauseOnStart();
Dart_SetShouldPauseOnStart();
Dart_IsPausedOnStart();
Dart_SetPausedOnStart();
Dart_ShouldPauseOnExit();
Dart_SetShouldPauseOnExit();
Dart_IsPausedOnExit();
Dart_SetPausedOnExit();
Dart_SetStickyError();
Dart_HasStickyError();
Dart_GetStickyError();
Dart_HandleMessage();
Dart_HandleServiceMessages();
Dart_HasServiceMessages();
Dart_RunLoop();
Dart_RunLoopAsync();
Dart_HasLivePorts();
Dart_SetCurrentThreadOwnsIsolate();
```

### Scope 内存分配（1 个）

```c
Dart_ScopeAllocate();
```

### 内置类型、空字符串与对象种类检查（29 个）

```c
Dart_EmptyString();
Dart_TypeDynamic();
Dart_TypeVoid();
Dart_TypeNever();
Dart_TypeString();
Dart_TypeDouble();
Dart_TypeInt();
Dart_TypeBoolean();
Dart_TypeObject();
Dart_ObjectEquals();
Dart_ObjectIsType();
Dart_IsInstance();
Dart_IsNumber();
Dart_IsInteger();
Dart_IsDouble();
Dart_IsBoolean();
Dart_IsString();
Dart_IsStringLatin1();
Dart_IsList();
Dart_IsMap();
Dart_IsLibrary();
Dart_IsType();
Dart_IsFunction();
Dart_IsVariable();
Dart_IsTypeVariable();
Dart_IsClosure();
Dart_IsTypedData();
Dart_IsByteBuffer();
Dart_IsFuture();
```

### 对象检查、类型与元数据（8 个）

```c
Dart_InstanceGetType();
Dart_ClassName();
Dart_FunctionName();
Dart_FunctionOwner();
Dart_FunctionIsStatic();
Dart_IsTearOff();
Dart_ClosureFunction();
Dart_ClassLibrary();
```

### 整数与浮点数（11 个）

```c
Dart_IntegerFitsIntoInt64();
Dart_IntegerFitsIntoUint64();
Dart_NewInteger();
Dart_NewIntegerFromUint64();
Dart_NewIntegerFromHexCString();
Dart_IntegerToInt64();
Dart_IntegerToUint64();
Dart_IntegerToHexCString();
Dart_NewDouble();
Dart_DoubleValue();
Dart_GetStaticMethodClosure();
```

### 布尔值（4 个）

```c
Dart_True();
Dart_False();
Dart_NewBoolean();
Dart_BooleanValue();
```

### 字符串（13 个）

```c
Dart_StringLength();
Dart_StringUTF8Length();
Dart_NewStringFromCString();
Dart_NewStringFromUTF8();
Dart_NewStringFromUTF16();
Dart_NewStringFromUTF32();
Dart_StringToCString();
Dart_StringToUTF8();
Dart_CopyUTF8EncodingOfString();
Dart_StringToLatin1();
Dart_StringToUTF16();
Dart_StringStorageSize();
Dart_StringGetProperties();
```

### List（9 个）

```c
Dart_NewList();
Dart_NewListOfType();
Dart_NewListOfTypeFilled();
Dart_ListLength();
Dart_ListGetAt();
Dart_ListGetRange();
Dart_ListSetAt();
Dart_ListGetAsBytes();
Dart_ListSetAsBytes();
```

### Map（4 个）

```c
Dart_MapGetAt();
Dart_MapContainsKey();
Dart_MapKeys();
Dart_NewMap();
```

### TypedData 与 ByteBuffer（10 个）

```c
Dart_GetTypeOfTypedData();
Dart_GetTypeOfExternalTypedData();
Dart_NewTypedData();
Dart_NewExternalTypedData();
Dart_NewExternalTypedDataWithFinalizer();
Dart_NewUnmodifiableExternalTypedDataWithFinalizer();
Dart_NewByteBuffer();
Dart_TypedDataAcquireData();
Dart_TypedDataReleaseData();
Dart_GetDataFromByteBuffer();
```

### 构造、分配、调用及字段访问（8 个）

```c
Dart_New();
Dart_Allocate();
Dart_AllocateWithNativeFields();
Dart_Invoke();
Dart_InvokeClosure();
Dart_InvokeConstructor();
Dart_GetField();
Dart_SetField();
```

### 异常抛出（2 个）

```c
Dart_ThrowException();
Dart_ReThrowException();
```

### Native 字段、参数、返回值和 resolver（18 个）

```c
Dart_GetNativeInstanceFieldCount();
Dart_GetNativeInstanceField();
Dart_SetNativeInstanceField();
Dart_GetNativeIsolateGroupData();
Dart_GetNativeArguments();
Dart_GetNativeArgument();
Dart_GetNativeArgumentCount();
Dart_GetNativeFieldsOfArgument();
Dart_GetNativeReceiver();
Dart_GetNativeStringArgument();
Dart_GetNativeIntegerArgument();
Dart_GetNativeBooleanArgument();
Dart_GetNativeDoubleArgument();
Dart_SetReturnValue();
Dart_SetWeakHandleReturnValue();
Dart_SetBooleanReturnValue();
Dart_SetIntegerReturnValue();
Dart_SetDoubleReturnValue();
```

### 环境与 Native Assets（6 个）

```c
Dart_SetEnvironmentCallback();
Dart_SetNativeResolver();
Dart_GetNativeResolver();
Dart_GetNativeSymbol();
Dart_SetFfiNativeResolver();
Dart_InitializeNativeAssetsResolver();
```

### 脚本、库、类型与 deferred loading（26 个）

```c
Dart_SetLibraryTagHandler();
Dart_SetDeferredLoadHandler();
Dart_DeferredLoadComplete();
Dart_DeferredLoadCompleteError();
Dart_LoadScriptFromKernel();
Dart_LoadScriptFromBytecode();
Dart_LoadModuleSnapshot();
Dart_RootLibrary();
Dart_SetRootLibrary();
Dart_GetType();
Dart_GetNullableType();
Dart_GetNonNullableType();
Dart_TypeToNullableType();
Dart_TypeToNonNullableType();
Dart_IsNullableType();
Dart_IsNonNullableType();
Dart_GetClass();
Dart_LibraryUrl();
Dart_LibraryResolvedUrl();
Dart_GetLoadedLibraries();
Dart_LookupLibrary();
Dart_LibraryHandleError();
Dart_LoadLibraryFromKernel();
Dart_LoadLibrary();
Dart_LoadLibraryFromBytecode();
Dart_FinalizeLoading();
```

### 对象关联的 native peer（2 个）

```c
Dart_GetPeer();
Dart_SetPeer();
```

### Kernel 前端（7 个）

```c
Dart_IsKernelIsolate();
Dart_KernelIsolateIsRunning();
Dart_KernelPort();
Dart_CompileToKernel();
Dart_KernelListDependencies();
Dart_SetDartLibrarySourcesKernel();
Dart_DetectNullSafety();
```

### Service（2 个）

```c
Dart_IsServiceIsolate();
Dart_WriteProfileToTimeline();
```

### 预编译、snapshot 与诊断（16 个）

```c
Dart_Precompile();
Dart_LoadingUnitLibraryUris();
Dart_CreateAppAOTSnapshotAsAssembly();
Dart_CreateAppAOTSnapshotAsAssemblies();
Dart_CreateAppAOTSnapshotAsElf();
Dart_CreateAppAOTSnapshotAsElfs();
Dart_CreateAppAOTSnapshotAsBinary();
Dart_CreateAppAOTSnapshotAndRelocatableObject();
Dart_WriteCallbackStub();
Dart_SortClasses();
Dart_CreateAppJITSnapshotAsBlobs();
Dart_GetObfuscationMap();
Dart_IsPrecompiledRuntime();
Dart_DumpNativeStackTrace();
Dart_PrepareToAbort();
Dart_SetDwarfStackTraceFootnoteCallback();
```

## dart_native_api.h：3 个未纳入函数

### 验证与内部命令（3 个）

```c
Dart_CompileAll();
Dart_FinalizeAllClasses();
Dart_ExecuteInternalCommand();
```

## dart_tools_api.h：27 个未纳入函数

### Service（4 个）

```c
Dart_RegisterIsolateServiceRequestCallback();
Dart_RegisterRootServiceRequestCallback();
Dart_SetEmbedderInformationCallback();
Dart_InvokeVMServiceMethod();
```

### 服务事件流（2 个）

```c
Dart_SetServiceStreamCallbacks();
Dart_ServiceSendDataEvent();
```

### Reload（2 个）

```c
Dart_SetFileModifiedCallback();
Dart_IsReloading();
```

### Timeline 与线程名（7 个）

```c
Dart_SetEnabledTimelineCategory();
Dart_TimelineGetMicros();
Dart_TimelineGetTicks();
Dart_TimelineGetTicksFrequency();
Dart_RecordTimelineEvent();
Dart_SetThreadName();
Dart_SetTimelineRecorderCallback();
```

### 堆指标（6 个）

```c
Dart_IsolateGroupHeapOldUsedMetric();
Dart_IsolateGroupHeapOldCapacityMetric();
Dart_IsolateGroupHeapOldExternalMetric();
Dart_IsolateGroupHeapNewUsedMetric();
Dart_IsolateGroupHeapNewCapacityMetric();
Dart_IsolateGroupHeapNewExternalMetric();
```

### UserTag（5 个）

```c
Dart_GetCurrentUserTag();
Dart_GetDefaultUserTag();
Dart_NewUserTag();
Dart_SetCurrentUserTag();
Dart_GetUserTagLabel();
```

### Heap snapshot（1 个）

```c
Dart_WriteHeapSnapshot();
```

## 判断与使用

- 对一个函数，先在当前 SDK 的 `dart_api_dl.h` 查它是否属于 `DART_API_ALL_DL_SYMBOLS` 展开的列表。头文件包含了 `dart_api.h`，不代表其全部函数自动获得 `_DL` 版本。
- 如果属于 DL 子集，调用 `Dart_InitializeApiDL()` 后检查结果和所需函数指针；minor 版本不匹配时，初始化可能成功但部分指针为空。
- 如果属于本清单，单纯编入 `dart_api_dl.c` 无法补出该函数。应使用 Engine 已提供的访问入口或宿主桥接，再检查功能是否编入和上下文是否正确。
- 当前 Android FM 未动态导出 `Dart_*`，但仍可经 `_DL` 使用那 41 项覆盖的能力；本清单中的函数不能由 `_DL` 补足。不要为了补函数而在插件中再链接第二份 VM。

## 核对来源

- [dart_api.h](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/include/dart_api.h)
- [dart_native_api.h](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/include/dart_native_api.h)
- [dart_tools_api.h](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/include/dart_tools_api.h)
- [dart_api_dl.h](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/include/dart_api_dl.h)
- [dart_api_dl.c](https://github.com/dart-lang/sdk/blob/00891b1a251ec6b56a9819c6e2fedad7a9de5372/runtime/include/dart_api_dl.c)
