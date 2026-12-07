# DM 宿主扩展 API 设计

日期：2026-12-07。状态：v1 已实现于 dm_api.h/dm_api.cc，验证范围见文末。

完整 C 声明见 [dm_api.h](../dm-offline/dm/native/runtime/core/include/dm_api.h)，示例见 [宿主示例](proposals/dm_api_usage.c)，自审见 [Review](DM-EXTENSION-API-REVIEW.md)。公共头文件与实现接入离线构建；docs 中的示例用于说明宿主调用。原 dm_runtime.h 已移为 internal/dm_session.h，保留工具的内部会话/RPC 策略，公共嵌入入口改为 dm_api.h。

本文设计的是 Dart 公开 API 之外的宿主支持：进程/IO 初始化、标准库 bootstrap、Native Assets 配套、启动 trampoline、服务和清理。它与此前暂缓的 [完整 Dart API 动态导出方案](DM-EMBEDDER-API-EXPORT-DESIGN.md) 是两件独立的工作。本文不恢复该方案，不改变 Flutter 符号隐藏，不创建第二份 VM。

基线为当前 DM 锁定的 Dart 3.14.2，revision `00891b1a251ec6b56a9819c6e2fedad7a9de5372`。公开接口允许使用 `dart_api.h`、`dart_native_api.h`、`dart_tools_api.h` 的公开类型，不泄漏 `dart::bin`、`dart::embedder`、C++ STL 或 Dart 私有函数名。

## 1. 职责和交付

扩展原则：复用 Dart 已有机制，只增加缺失的能力；不为同一种能力另建 DM 平行机制。

目标调用关系：

```text
自定义 C/C++ embedder / 现有 dm runtime
                 ↓
   dm_api.h + Dart 公开头文件
                 ↓
      DM 宿主支持 + 同一份 Dart VM
                 ↓
         IO / SSL / ICU / 系统支持
```

静态库仍包含与 VM 一致版本和配置的宿主实现。归档中按对象划分扩展层、现有会话层、独立 CLI 宿主，避免引用基础扩展接口就引入独立 main 或会话运行策略。实际打包是否合为一份 archive 可在实现阶段确定，最终映像只链接一份 VM。

公开 Dart API 已能完成的操作继续直接使用：`Dart_SetVMFlags`、`Dart_Initialize`、创建 isolate/group、scope/handle、消息、端口、`Dart_Invoke`、关闭 isolate 和 `Dart_Cleanup`。DM 不给这些函数再套一层等价命名的转发函数。

session、executor、请求路由、取消、超时、异常策略、一个活动业务会话等现有机制属于上层宿主。上层可保留相同行为，但扩展层本身不把这些规则强加给其他 embedder。Release/Profile/JIT 的可用性由实际链接的 VM 构建决定。

## 2. 全局 ABI、字符串和错误约定

### 2.1 命名与结构体

- 函数、类型、常量均以 `DM_` 开头，函数采用 `DM_动词对象`。
- 对外枚举参数使用固定宽度整数 typedef，枚举声明只提供取值常量；不依赖编译器 enum 布局或 `#pragma pack`。
- 除纯输出的 `DM_ApiVersion`、`DM_IsolateCreationResult` 外，选项/信息结构都有 `struct_size`、`api_major` 前缀。调用方先清零，再填写这两个字段。
- v1 要求提供完整 v1 结构；`struct_size` 小于 v1 长度返回 ABI 不匹配错误。同 major 的更大结构只读取/填写已知前缀，不覆盖未知尾部。未来只追加字段，已发布 v1 长度固定。
- 未知选项标志、枚举值、保留字段非零返回参数错误，不能默默忽略。能力查询中的未知位则返回 false。
- `size_t`、`intptr_t` 遵循目标平台 ABI；头文件、静态库、Dart revision/构建配置必须匹配。API major/minor 不承诺跨 Dart 版本的二进制兼容。
- 所有 C 入口不向调用方传播 C++ 异常。上游 fatal/assert、进程退出和 VM 崩溃不能普遍转换成可恢复错误。

统一初始化选项示例：

```c
DM_EmbedderOptions options = {0};
options.struct_size = sizeof(options);
options.api_major = DM_API_VERSION_MAJOR;
```

### 2.2 字符串与所有权

native 字符串为 NUL 结尾 UTF-8。路径为目标 OS 支持的 UTF-8 文件系统路径；带 `%`、`#`、`?` 的路径和 URI 必须区分，不能直接拼接/未经解码互转。

初始化和 context 创建接口同步复制选项结构及其 native 字符串；传入数组也同步复制。回调函数指针及 `user_data` 借用，具体存活期见对应接口。`DM_LibraryHooks` 的 `Dart_Handle` 只在本次调用中借用，写入 Dart 字段后由 Dart 对象图保持引用，不能把 local handle 原值缓存到 native 长期状态。

### 2.3 复用 Dart 的错误约定

DM 是 Dart 公开 API 的能力扩展。Dart 已有的类型、错误句柄、回调和生命周期机制直接复用；仅补足公开 API 缺少的宿主支持。不新增 DM 状态码、错误对象、错误释放函数或线程局部 last-error。

Dart 公开 API 根据执行环境已有不同的返回约定，DM 按同样的边界使用：

| 接口形式 | 成功 | 失败 | 调用方处理 |
| --- | --- | --- | --- |
| `char* DM_...(...)`：native 初始化、配置、清理与辅助操作 | 返回 NULL | 返回 malloc 分配的错误字符串 | 与 `Dart_Initialize`、`Dart_Cleanup`、`Dart_SetVMFlags` 一样用 `free()` 释放 |
| `Dart_Handle DM_...(...)`：要求当前 isolate/scope 的 Dart 操作 | `Dart_Null()` | 返回 Dart error handle | 用 `Dart_IsError` 判断；`Dart_GetError` 取得 scope 内借用文本，不释放 |
| 与上游 callback 匹配的 void/bool/pointer 接口 | 继承对应 callback 契约 | 继承对应 callback 契约 | 不引入额外错误通道，见专节 |

返回错误字符串的接口以 NULL/非 NULL 为唯一成功判据；不能失败却返回 NULL，也不返回静态文本让调用方误用 free。上游 fatal/assert、无法完成错误报告的不可恢复内存耗尽不承诺可恢复返回。错误文本供诊断，不是稳定错误码，调用方不应解析文本来分支。

返回 Dart_Handle 的接口：DM 自己检测到的可报告参数/阶段错误用 `Dart_NewApiError`；底层 Dart 操作返回的 error handle 原样传回，保留异常及堆栈信息，不先转成字符串重建。没有 current isolate 或 scope 时不能制造可用的 Dart_Handle，因此初始化前、清理后的 native 接口沿用 Dart 的 char* 约定。Dart_Handle 接口缺少前提时仍属于 Dart API 契约违反。

native 边界内部若执行 Dart 后出错，必须在退出内部 scope 前复制 `Dart_GetError` 文本为 malloc 字符串；不能返回失效 handle 或其借用文本。需要持有并处理 Dart 异常对象的宿主应在有效 scope 内使用 Dart_Handle 接口。

输出指针在失败时清零，输出标量置为文中指定值；服务创建的 `callback_data_transferred` 在失败时也可能为 true，URI 容量不足时 `required` 仍有效。参数本身无效到无法写输出时不解引用它。原有会话/RPC 的内部 ABI 8 / protocol 4 保持在 `internal/dm_session.h`；不再作为公共嵌入 API 交付，其历史状态码不扩散到扩展层。

### 2.4 成功、错误与查询结果

不再定义 DM 自有错误分类。参数无效、ABI 不匹配、能力未编入、阶段冲突、资源仍被引用、OS 加载失败等均通过对应接口的 Dart 原有错误返回约定报告，具体条件见各函数。

正常查询结果通过结果参数表达。例如 `DM_HasCapability` 返回能力是否存在；`DM_GetVMServiceUri` 用 `required == 0` 表示尚无监听地址，NULL buffer/零容量只查询长度。不能把“暂时没有结果”变成要求解析诊断文本的新协议。

### 2.5 线程与 scope 标记

后文使用以下约定：

| 标记 | 要求 |
| --- | --- |
| P | 宿主串行控制线程，无 current isolate，不与初始化/退出并发 |
| I | 目标 isolate 在当前线程、已有有效 Dart scope；同一 isolate 不并发进入 |
| G | 新 group 的 isolate 当前有效，尚未执行任何 Dart 代码或 spawn；不要求 scope |
| N | 纯 native 操作，无需 current isolate/scope；同一个可变对象的操作仍需串行 |
| C | 对应上游生命周期 callback 阶段，可能在 VM worker 上调用 |

少了 isolate/scope 的 I 类调用属于违反 Dart API 前提，不能保证返回一个 Dart error。DM 不偷偷 EnterIsolate、不迁移线程、不投递事件。

## 3. 版本与能力

```c
DM_ApiVersion DM_GetApiVersion(void);
char* DM_GetBuildInfo(DM_BuildInfo* out_info);
bool DM_HasCapability(uint64_t capabilities);
```

均为 N，可在任何初始化之前或清理之后调用。

- `DM_GetApiVersion` 返回值中的 `major/minor` 描述 DM 扩展 ABI。
- `DM_GetBuildInfo`：`out_info` 必需且前缀已初始化。填写 Dart 版本/revision、runtime build ID、公开头文件身份、目标 ABI、构建档位及能力位。字符串只读、静态存活，调用方不释放；输出失败不暴露部分 build 字段。
- `public_headers_id` 采用发布 SDK 中三个 Dart 公开头文件与 `dm_api.h` 原始字节的具名 SHA-256 清单，再以固定键顺序 UTF-8 JSON 计算 SHA-256。它用于核验当前交付物，不替代 target/build ID。
- `DM_HasCapability` 仅在参数非零、所有位已知且均已编入时返回 true。它不表示服务正在运行、snapshot 匹配或当前调用阶段合法。

能力位分别描述 AOT、JIT、AOT VM Service、kernel VM Service、kernel service、Native Assets、namespace、网络分析、微任务分析。按实际构建生成；不会因为 JIT 原版工具存在于另一个宿主路径，就把 AOT runtime 的 JIT 位设置为 true。

## 4. 进程环境、VM 配套与退出

```c
char* DM_InitializeEmbedder(const DM_EmbedderOptions* options);
char* DM_SetExitHook(DM_ExitHook hook, void* user_data);
char* DM_ApplyVMDefaults(Dart_InitializeParams* params);
char* DM_InitializeVMHooks(const DM_VMHookOptions* options);
char* DM_CleanupEmbedder(DM_VMDisposition vm_disposition);
```

### 4.1 DM_InitializeEmbedder

P；调用于第一次 `Dart_Initialize` 前。`options == NULL` 采用全零选项的默认语义。成功表示环境和 IO ready，**没有创建 VM，也没有设置任何 VM flags**。重复调用返回阶段冲突错误，即使传入相同配置。

`DM_EmbedderOptions` 的公共前缀之后：

| 字段 | 默认及语义 |
| --- | --- |
| `icu_mode` | `DM_ICU_BUNDLED` 注册 DM 固定数据；`HOST_INITIALIZED` 表示宿主已为同一份 ICU 实现注册兼容数据，DM 不重复注册 |
| `signal_policy` | `EMBEDDED` 保留已有 handler，只处理默认 SIGPIPE 与启动线程 SIGTTOU mask；`HOST_MANAGED` 完全由宿主负责 |
| `flags` | short socket read/write、delayed filewatch、suppress core dump、long SSL evaluation、bypass system roots；默认都关闭 |
| `executable` | `Platform.executable` 的进程身份；NULL 使用解析出的宿主可执行文件路径 |
| `resolved_executable` | 已解析的绝对路径；NULL 用不依赖 Dart scope 的 OS 方式解析 |
| `executable_argument_count/arguments` | 不包含 argv[0]，0 时数组可 NULL；非零时每项必需 |
| `root_certs_file/cache` | 可选绝对文件/目录路径；NULL 沿用上游系统证书行为 |
| `system_temp_directory` | 可选绝对目录；按平台实际支持，不能生效时返回当前构建不支持的错误，不能静默忽略 |
| `max_io_concurrency` | 0 为上游默认；正值显式配置 IOService 并发数 |

只保存初始 cwd，不调用 chdir，不自动读取代理、环境变量或 argv 中的 VM 选项。信号与 ICU 的成功进程设置不会在普通 cleanup 时无条件撤销，以免破坏宿主后续使用；`u_cleanup()` 不属于 DM cleanup。

在可恢复失败时，内部按已取得阶段逆序清理。初始化尝试失败后进入终态，不尝试重新注册/初始化上游子系统；宿主可调用 `DM_CleanupEmbedder` 收尾。不可恢复的上游 fatal 不承诺返回错误。

### 4.2 DM_SetExitHook

P；环境 ready 后、`Dart_Initialize` 前注册。`hook` 为 `void (*)(int64_t exit_code, void* user_data)`，NULL 清除注册。注册期间可替换，调用方负责延长 user_data 生命周期至 embedder cleanup；DM 不 retain/free 它。

只在允许的 Dart 显式 `exit()` 路径调用，在退出线程同步执行，不能 veto、不能重入 Dart，也不能进行 VM cleanup。正常 `Dart_Cleanup` 和 `DM_CleanupEmbedder` 不触发。宿主可在这里执行现有 standalone 的 depfile/临时目录动作；常规退出的对应动作由宿主自行调用相同业务函数。

### 4.3 DM_ApplyVMDefaults

P；`params` 必需，调用方应零初始化它。只允许 version 为 0 或上游当前版本；0 补为当前值，不兼容值报错。验证完成后一次性填写，失败时整个 params 保持不变。

文件四回调全空时填入 `DM_OpenFile/ReadFile/WriteFile/CloseFile`；全非空时原样保留；只填一部分返回参数错误，避免混用不同 stream 类型。entropy 空时填 `DM_GetEntropy`，非空保留。

不触碰 create_group、initialize_isolate、shutdown、cleanup、thread、code_observer、kernel 启动或其他公共字段。宿主负责设置自己的生命周期回调，并在其中调用第 6 节接口。

### 4.4 DM_InitializeVMHooks

P；只在 `Dart_Initialize` 返回 NULL 后调用。options 必需，hooks 的 0 值表示不注册任何项。可选项为 service streams 与 embedder information；embedder_name 为 NULL 时使用静态名称 `dm`，否则复制为进程存活字符串。

选中某个 hook 表示宿主明确使用 DM 的相应 VM callback。遵循 Dart 原有注册规则：service streams 已有注册时返回 Dart 的错误字符串，宿主需先通过 Dart_SetServiceStreamCallbacks(NULL, NULL) 注销旧回调。DM 不自动覆盖或拼接；底层公开 API 没有可靠的通用读取旧回调能力。需要组合逻辑时，宿主使用第 8 节 callback 兼容函数自行注册，hooks 对应位保持关闭。

先验证所有选项/构建能力，再注册。后置 hook 失败时 VM 仍由宿主持有，DM 不自动调用 `Dart_Cleanup`；错误返回不意味着 VM 没有初始化。首次成功注册后配置固定；参数/已有 stream slot 冲突的失败不修改配置，宿主修正前提后可重试。v1 同时选中两项时先注册可返回错误的 service streams，再注册无返回值的 information，减少部分注册窗口。

### 4.5 DM_CleanupEmbedder

P；必须从宿主线程调用，不能在 Dart/DM callback 中同步启动最终 cleanup。停止新建 group，等待所有应用/子/服务 isolate 及其 cleanup/group cleanup 完成，释放所有 DM context 后调用。

`vm_disposition` 是**宿主对自己直接调用 Dart API 的结果声明**：

| 值 | 调用方必须确保 |
| --- | --- |
| `NEVER_INITIALIZED` | 从未成功初始化 VM，也未遗留正在进行的初始化 |
| `INITIALIZATION_FAILED` | `Dart_Initialize` 返回错误，未曾取得一个成功运行的 VM |
| `CLEANUP_SUCCEEDED` | 曾成功初始化 VM，随后 `Dart_Cleanup` 返回 NULL |
| `CLEANUP_FAILED` | `Dart_Cleanup` 返回错误；DM 返回错误字符串，不清理 IO |

这是不能省略的信任边界：DM 不包装 `Dart_Initialize/Cleanup`，无法证明宿主是否真的调用过、是否成功。它只能校验自己记录的资源/阶段和声明是否矛盾，不能保证发现虚假声明。

有 context 未释放时返回资源仍被引用的错误，不销毁资源，释放后可重试。成功时停止 IO/event handler、SSL、进程监视和上游信号监听等已初始化资源，进入 closed；不执行上层 callback/watchdog executor 的 join（它们属于上层）。成功 cleanup 再次调用返回 NULL。记录了 VM cleanup 失败后保留资源并进入 blocked 终态，不能通过第二次改传成功值洗掉失败。

## 5. VM 默认文件和熵源回调

```c
void* DM_OpenFile(const char* name, bool write);
void DM_ReadFile(uint8_t** data, intptr_t* file_length, void* stream);
void DM_WriteFile(const void* data, intptr_t length, void* stream);
void DM_CloseFile(void* stream);
bool DM_GetEntropy(uint8_t* buffer, intptr_t length);
```

N；环境 ready 至 VM cleanup 结束/IO cleanup 前可用，可由 VM 内部线程调用。同一 stream 的使用和关闭由调用者串行；不同 stream 可并行。精确匹配上游公开 callback typedef，可直接赋值。

| API | 参数与结果 |
| --- | --- |
| `DM_OpenFile` | name 是文件系统路径，不是 URI；write=true 截断写。成功返回 DM stream，失败返回 NULL |
| `DM_ReadFile` | data/file_length/stream 必需；成功分配 malloc buffer，长度可为 0；空文件的 data 可为 NULL；失败 `*data=NULL,*file_length=-1`。调用方/VM 用 free 释放 |
| `DM_WriteFile` | 非负 length，正长度要求 data 非空，stream 必需；精确遵循上游 void callback ABI，没有可恢复写错误返回通道 |
| `DM_CloseFile` | 只接收尚未关闭的 DM stream，消耗 stream，不可再次使用；不是 NULL-safe 的通用 fclose 替代物 |
| `DM_GetEntropy` | 非负 length，正长度要求 buffer 非空；0 长度允许 NULL 并成功；true 表示全部填充，false 时不能使用输出内容 |

不通过“线程局部最后错误”补造写失败语义。当前上游 WriteFile 只在 debug assert 检查写结果，完整实现必须在文档保留这一局限；宿主需要更强 I/O 错误策略时可提供自己的完整四回调。

## 6. group/isolate 上下文、标准库和清理

### 6.1 native context 创建

```c
char* DM_CreateIsolateGroupContext(const DM_IsolateGroupOptions* options,
                                   DM_IsolateGroupContext** out_context);
char* DM_CreateIsolateContext(DM_IsolateGroupContext* group,
                              const DM_IsolateOptions* options,
                              DM_IsolateContext** out_context);
```

N；环境 ready 后可用，尚未创建 VM 也可预分配。out_context 必需，失败为 NULL。options 可 NULL，使用默认。只创建 native 状态，**不创建实际 Dart group/isolate**。

group 选项：script_uri 可 NULL，默认 `data:application/vnd.dm,embedded`；应用 group 有值时必须绝对 URI。另允许上游两个保留服务名 `DART_VM_SERVICE_ISOLATE_NAME`（`vm-service`）、`DART_KERNEL_ISOLATE_NAME`（`kernel-service`），它们并非绝对 URI，不能按普通应用 URI 拒绝。package_config_uri 可 NULL，否则为绝对 file URI。native_assets_base_file 可 NULL，否则为绝对文件系统**文件基址**，如 `/app/bin/program`，相对资产以它所在目录解析。NULL 且 script_uri 为 file URI 时按正确解码规则推导，不回退到不明确的 cwd。

isolate 选项：role 默认为 APPLICATION，也允许 VM_SERVICE/KERNEL_SERVICE；服务角色与 group 的保留服务名必须匹配，APPLICATION 不允许使用保留名。flags 默认全部关闭，包括 exit 权限。flags 包括 ALLOW_EXIT、TRACE_LOADING、NETWORK_PROFILING、MICROTASK_PROFILING。namespace_root 可选绝对路径，在不支持的目标返回当前构建不支持的错误。分析选项受实际构建能力约束；VM 级相关 flag 仍由宿主经 `Dart_SetVMFlags` 设置。

每个 context 只能绑定一个实际 VM 对象；group 可被其多个 isolate context 引用，不表示多个 VM。group 创建后不能跨 group 复用，isolate context 不能跨 isolate 复用。接口不占用 Dart 的两个 user data slot：推荐宿主自己的 `AppGroupData/AppIsolateData` 中保存 DM context 指针。

group 创建/配置须串行；在 group 存活且不与销毁并发的条件下，为不同子 isolate 创建 context 可以并发。复制的配置初始化后不可变，引用计数与 group 绑定内部同步。

### 6.2 DM_SetupNativeAssets

```c
char* DM_SetupNativeAssets(DM_IsolateGroupContext* group,
                           const DM_NativeAssetsOptions* options);
```

G；group/out 关系必须匹配。它将 context 绑定当前 group，并按照 options 配置 `Dart_InitializeNativeAssetsResolver`。**必须早于 `DM_SetupCoreLibraries`，因为后者已经会执行 Dart 初始化代码。** 同组 spawn 不再安装第二次。

| mode | callbacks | 行为 |
| --- | --- | --- |
| DEFAULT（NULL options 默认） | 必须 NULL | 使用上游默认加载逻辑，相对路径按当前 group 的基址解析 |
| CUSTOM | 必需 | 同步复制完整 NativeAssetsApi，不自动合并默认函数 |
| HOST_INSTALLED | 必须 NULL | 宿主刚通过公开 Dart API 安装完成；DM 只记录声明和绑定，不再覆盖 |

CUSTOM 验证上游规定的 asset-id callback 成对关系/available_assets 要求。回调表可在返回后销毁；函数指向的代码及自行捕获的外部资源必须存活至 group 完成清理。DM 不把表中的函数指针当可复制的闭包。

默认相对 resolver 通过 DM 自有 group 注册表获取基址，不从 `Dart_CurrentIsolateGroupData` 强转宿主数据。registry 以同一 VM 的 group 身份/ID 绑定，在 group cleanup 时移除，不能因地址复用串组。

重复安装或在执行 Dart 之后安装属于契约违反；DM 能拒绝自身已知的重复阶段，但不能探测宿主是否已绕过 DM 执行了 Dart。

### 6.3 标准库与 builtin 上下文

```c
Dart_Handle DM_SetupCoreLibraries(DM_IsolateContext* context,
                                  const DM_LibraryHooks* hooks);
Dart_Handle DM_SetupLibraryContext(DM_IsolateContext* context);
Dart_Handle DM_InitializeIsolate(DM_IsolateContext* context,
                                 const DM_LibraryHooks* hooks);
```

均为 I，context 必需。group 必须完成第 6.2 节。root、同组 child 都必须各自初始化，不能只初始化 root。

- `DM_SetupCoreLibraries` 是阶段 1：配置 core/async/isolate/IO/builtin/CLI 的 resolver 和 hook；处理 role、trace、分析、exit 权限、namespace。第一次成功将 context 绑定当前 isolate 并进入 core_ready。
- `DM_SetupLibraryContext` 是阶段 2：要求 core_ready，根据 group 配置完成包映射、script URI、初始 cwd 与 builtin 初始化，成功进入 ready。
- `DM_InitializeIsolate` 是组合入口：要求 fresh，依次调用上述两阶段，不能在手工完成阶段 1 后再调用组合入口。需要分阶段时自行调用两个 primitive。
- 返回均为 Dart_Null 或 Dart error handle。参数验证失败且未触及 VM 时保持原阶段；一旦开始修改标准库后失败，context 进入 failed，不能原地重试，必须关闭该 isolate。错误 handle 的作用域由宿主控制。

hooks 可 NULL；`http_connection_hook` 需要 `void Function(Uri)`，`locale_name_callback` 需要 `String Function()`。native NULL 或 Dart_Null 表示上游默认。处理 hook 时不能保存 borrowed local handle。配置不匹配返回 Dart error，不吞掉上游异常。

### 6.4 shutdown 与 cleanup

```c
void DM_OnIsolateShutdown(DM_IsolateContext* context);
void DM_OnIsolateCleanup(DM_IsolateContext* context);
char* DM_OnIsolateGroupCleanup(DM_IsolateGroupContext* group);
void DM_AbortIsolateInitialization(DM_IsolateContext* context);
```

| API | 阶段、参数和结果 |
| --- | --- |
| `DM_OnIsolateShutdown` | C；host shutdown callback 中，匹配的 isolate 当前有效；函数内部建立临时 scope，释放 DM persistent handles；不执行 Dart_ShutdownIsolate，不释放 context。存活 context 的重复通知无操作 |
| `DM_OnIsolateCleanup` | C；VM 已停止该 isolate，无需/不得依赖 current isolate；不调用任何 Dart API，释放 context 并减少 group 引用。消耗指针，不能重复调用 |
| `DM_OnIsolateGroupCleanup` | C 或未转移 context 的 N 失败路径；group 的所有 isolate context 已释放后移除 registry 并释放 group。成功消耗指针；仍有引用返回资源仍被引用的错误，不释放 |
| `DM_AbortIsolateInitialization` | C；仅用于 initialize_isolate callback 返回失败前，DM context 尚未作为 child callback data 交给 VM。匹配 isolate 仍是 current，内部建立临时 scope，释放 persistent handles 及 native context，消耗指针；不执行 Dart_ShutdownIsolate。NULL 无操作 |

OnIsolateShutdown 对从未绑定的 context 可无操作；OnIsolateCleanup 允许释放“VM 创建失败、从未转移所有权”的 context。绑定/开始初始化后必须先走 shutdown 再 cleanup，不能靠 cleanup 在没有 isolate 的线程上补删 Dart handles。

一个 context 的 cleanup 消耗指针后，任何再次调用都属于 use-after-free，不承诺幂等。宿主 callback 应立即清空自己的指针。不能让宿主手动释放和 VM callback 同时释放同一份数据。

Abort 专门补齐“实际 child isolate 已存在，但其新 callback data 尚未交付”这一状态：普通 OnIsolateCleanup 的后置条件尚不成立，VM 后续 cleanup 又取不到新 context。Abort 在失败 callback 返回前清掉扩展资源，host 同时释放自己尚未交付的 AppIsolateData，并保持 `*child_isolate_data=NULL`。真实 isolate 的 shutdown owner 必须另按当前 VM 入口处理，不能因此重复 shutdown。成功创建 root 的数据已经被 VM 接管，禁止使用 Abort；它必须走正式 callback 链。成功返回 true 的 child 同样禁止使用 Abort。

应用对子 isolate 的登记、kill、等待计数和关闭策略仍由宿主维护。DM cleanup 不自动 kill 应用 isolate，也不等待或调度应用消息循环。

## 7. main、微任务和退出码

```c
Dart_Handle DM_StartMain(DM_IsolateContext* context, Dart_Handle arguments);
Dart_Handle DM_DrainMicrotasks(DM_IsolateContext* context);
char* DM_GetExitCode(int64_t* out_code);
```

- `DM_StartMain`：I，ready 的 APPLICATION context；arguments 必须是 Dart 的 `List<String>`，空参数也传空列表，不能传 native NULL。使用 root library 的 main 与上游 main-start trampoline，覆盖上游接受的 main 签名。成功返回 Dart_Null，错误原样返回。一次 context 只允许成功安排一次 main，重复调用返回 Dart error。启动成功不等于异步 main 已完成。
- `DM_DrainMicrotasks`：I，ready context；隐藏 `_runPendingImmediateCallback` 名称和必要的持久 handle 缓存。无 pending callback 时成功无操作；异常原样返回，不自动重试/恢复，不吞掉 fatal，不自动调用 Dart_HandleMessage。保留上游 trampoline 的执行语义，不能承诺一次调用清空所有未来异步任务；无限微任务可能永不返回。
- `DM_GetExitCode`：N，IO ready 时可用；out_code 必需，失败置 0。读取上游 Process 维护的退出码，不自动退出进程，不表示某个 session 的独立退出状态。初始化前和 IO cleanup 后返回阶段未就绪的错误，不访问已销毁的 mutex。

消息通知、IsolateMakeRunnable、Dart_HandleMessage、Dart_HasLivePorts 和是否继续 pump 均由宿主使用公开 API 决定。dm 的 unhandled error port、取消与超时属于上层 Dart bootstrap/会话实现。

## 8. 服务 isolate 与诊断

### 8.1 服务创建原型

```c
char* DM_CreateVMServiceIsolate(const DM_IsolateCreationData* creation,
                                const DM_VMServiceOptions* options,
                                const uint8_t* snapshot_data,
                                const uint8_t* snapshot_instructions,
                                DM_IsolateCreationResult* out_result);
char* DM_CreateVMServiceIsolateFromKernel(
    const DM_IsolateCreationData* creation, const DM_VMServiceOptions* options,
    const uint8_t* kernel, intptr_t kernel_size,
    DM_IsolateCreationResult* out_result);
char* DM_CreateKernelServiceIsolate(const DM_IsolateCreationData* creation,
                                    const uint8_t* kernel, intptr_t kernel_size,
                                    DM_IsolateCreationResult* out_result);
```

无 current isolate/scope，通常从 host `create_group` callback 调用。环境必须 ready；**允许在 Dart_Initialize 内部的服务创建 callback 期间使用，不依赖它已返回，也不依赖 DM_InitializeVMHooks。** 服务 hook 注册可以后置。

creation 必需，字段如下：

| 字段 | 契约 |
| --- | --- |
| `context` | fresh 且 role 匹配的 DM isolate context；其 group 也须 fresh |
| `script_uri` | VM 服务必须为 DART_VM_SERVICE_ISOLATE_NAME；kernel 服务为 DART_KERNEL_ISOLATE_NAME；必须与 DM group context 配置一致 |
| `debug_name` | 可 NULL，上游诊断名；调用期间借用 |
| `flags` | 必需，上游已初始化 Dart_IsolateFlags；DM 本地复制后设置服务所需位，不修改调用方版本 |
| `isolate_group_data/isolate_data` | 不解释、不覆盖，原样传给 VM；是否包含 DM context 由宿主结构决定 |

宿主必须在 Dart_InitializeParams 中安装完整的应用 callback adapter，能够在服务和业务 isolate 清理时找到并释放自己的数据及 DM context。服务 helper 不偷偷替换这些全局 callback。

AOT 两个 snapshot 指针必需，指向与 VM 精确匹配的只读数据/可执行指令区域，保活至整个 VM cleanup 完成。没有长度参数的 AOT snapshot API 无法普遍校验任意错误指针的边界，调用者不能把它当不可信字节解析器。

kernel 必需、kernel_size > 0；缓冲区只读且固定，v1 保守要求保活至 VM cleanup。kernel 版是否可用取决于实际 VM 能力，当前 AOT runtime 不自动获得 JIT。

VM service options 可 NULL，默认 address `127.0.0.1`、port=0、认证开启、origin check 开启，无信息文件。port 允许 -1（创建但不自动启动 HTTP）、0（空闲端口）、1..65535。flags 为禁认证、禁 origin check、端口回退、确定性；info_file 可选绝对路径。字符串同步复制，回调执行不依赖原选项存储。

### 8.2 创建结果与失败所有权

out_result 必需，每次调用先置 `{NULL,false}`。成功返回 `{isolate,true}`，isolate 已完成服务专用标准库/入口准备，返回时无 current isolate/scope。host 按上游 create_group callback 契约交回 VM/处理 runnable；不能把普通业务 root 的手工启动序列重复套在服务上。

| 结果 | 所有权 |
| --- | --- |
| 创建实际 VM group 前失败，transferred=false | 调用方仍拥有 callback data 与 DM contexts，调用 native cleanup 释放 |
| 创建成功，transferred=true | VM callback 链拥有 callback data 的最终释放责任，宿主不能自行再释放 |
| 创建成功后标准库/服务初始化失败，返回非 NULL 错误字符串、isolate=NULL、transferred=true | helper 关闭已创建 isolate；cleanup/group cleanup 可能已发生或稍后发生，仍仅由 callback 链释放 |

这比只返回 Dart_Isolate + char** 多一个必要结果位，避免“返回 NULL 就认为 context 从未交给 VM”的双重释放。helper 内部进入/退出自己的 scope，Dart error 转为 malloc 错误字符串，异常不会跨 C ABI。

v1 允许每个 VM 一个由 DM helper 管理的 VM Service；并发第二个返回阶段冲突错误。普通多个 application group 不受此限制。服务 helper 内部使用默认 Native Assets；若服务 snapshot 需要定制 resolver，v1 需要扩展 creation options 后再实现，不能自行绕过注册时序。

### 8.3 URI、标准流和信息回调

```c
char* DM_GetVMServiceUri(char* buffer, size_t capacity, size_t* required);
char* DM_SetCaptureStdout(bool enabled);
char* DM_SetCaptureStderr(bool enabled);
bool DM_ServiceStreamListen(const char* stream_id);
void DM_ServiceStreamCancel(const char* stream_id);
void DM_GetIOEmbedderInformation(Dart_EmbedderInformation* info);
```

均不要求 current isolate/scope。URI 查询为线程安全复制，required 必需，有地址时包含 NUL；buffer=NULL 仅在 capacity=0 时合法，这种长度查询成功返回 NULL，不报容量不足。尚未监听或已关闭是正常查询结果：成功、required=0，有缓冲区时写入空字符串；构建不支持服务则返回错误字符串。非查询调用容量不足时返回错误字符串，required 填写所需容量，并在 capacity>0 时置 buffer[0]=0；足够则复制一个完整 URI，不截断认证 token。两次调用间地址和长度可能变化，调用方必须检查第二次结果并按需重新分配。查询结果与关闭并发时只是瞬时快照，不保证连接成功。服务创建/销毁时清空旧 URI，不能返回上一代地址。

SetCaptureStdout/Stderr 要求 IO ready；enabled 表示设置上游捕获开关，不重定向 fd、不替代 stdout/stderr、不承诺服务已启动。清理期间由 host 停止新调用并等待在途 callback，不对已销毁 IO 进行访问。

ServiceStreamListen/Cancel 精确匹配 Dart 的 listen/cancel typedef；只处理 `Stdout`、`Stderr`，Listen 对未知流或不可用状态返回 false，Cancel 对未知流无操作。组合宿主可在自己的 callback 中先处理应用流，再委托 DM。

GetIOEmbedderInformation 精确匹配 Dart_EmbedderInformationCallback；info 必需，在 live IO 阶段填写 version、稳定 name、current/max RSS。name 是进程存活文本，无需 host scope。注册和修改策略由 host 控制；不能与 embedder cleanup 并发。这个函数不借用堆栈字符串。

## 9. Native Library 独立加载辅助

```c
char* DM_OpenNativeLibrary(const DM_NativeLibraryOptions* options,
                           DM_NativeLibrary** out_library);
char* DM_LookupNativeSymbol(DM_NativeLibrary* library, const char* symbol,
                            void** out_address);
char* DM_CloseNativeLibrary(DM_NativeLibrary* library);
```

N；这些是 OS 加载器辅助，不要求已初始化 Dart/IO，也不创建 VM。同一 library 的操作和 close 需由 host 串行；不同 library 可以并发。使用显式 DM wrapper 表达句柄所有权，不把平台可能合法的 NULL process handle 当失败。

Open 的 options/out_library 必需。kind：ABSOLUTE 要求绝对 path；RELATIVE 要求相对 path 和绝对 base_file_path（文件基址）；SYSTEM 要求非空库名；EXECUTABLE/PROCESS 要求 path/base 均 NULL。除 RELATIVE 外 base 必须 NULL。目标平台不支持某种查询时返回当前构建不支持的错误。成功 out_library 必须非 NULL，失败为 NULL。

Lookup 要求 live library、非空 symbol、out_address 必需。失败 out_address=NULL；成功地址可能为 NULL，以错误返回值是否为 NULL 判定。返回地址沿用目标 dlsym/FFI ABI，DM 不校验函数签名，不把对象指针强行承诺为 ISO C 通用函数指针。

Close 成功消耗 wrapper，失败保留 wrapper。PROCESS 只释放 wrapper，不卸载进程内模块；EXECUTABLE 仅释放实际取得的加载器引用，不执行“卸载主程序”。不得关闭 VM Native Assets 缓存仍在使用的库；DM 不跟踪宿主复制出去的函数地址。

这组三个 API 的 DM wrapper 与 NativeAssetsApi 原始 callback handle 不是同一种表示。不能将 wrapper 与上游默认 dlsym/dlclose 混用；如自定义回调使用 wrapper，open/lookup/close 必须整套配对。

## 10. 调用顺序与回滚

```text
DM_InitializeEmbedder
  → 可选 DM_SetExitHook
  → DM_ApplyVMDefaults + host 安装生命周期 callback
  → host Dart_SetVMFlags
  → host Dart_Initialize
  → 可选 DM_InitializeVMHooks
  → 创建 group/isolate native context
  → host Dart_CreateIsolateGroup / ...FromKernel
  → DM_SetupNativeAssets（首次任何 Dart 执行之前）
  → scope 内 DM_InitializeIsolate
  → DM_StartMain 或 host Dart_Invoke 业务入口
  → host make runnable / message notify / pump
  → host Dart_ShutdownIsolate
      → host callback 调用 DM_OnIsolateShutdown
      → host callback 调用 DM_OnIsolateCleanup
      → host group callback 调用 DM_OnIsolateGroupCleanup
  → host Dart_Cleanup（service isolate 也在这里收尾）
  → 成功才 DM_CleanupEmbedder(CLEANUP_SUCCEEDED)
```

context 也可在创建实际 VM 前预分配。与服务自动创建有关的 context 由 create_group callback 临时创建。root 创建成功时 VM 已接管 callback data，随后 DM 初始化失败必须通过 isolate shutdown/callback 链收尾，不能手动释放相同数据。

同组 child callback 在当前 child isolate 中创建独立 DM_IsolateContext，进入 scope，调用 DM_InitializeIsolate；无需重复 group resolver 注册。成功返回 true 才交付新的 child_isolate_data；失败前调用 Abort 释放尚未交付的 DM/native 数据。真实 isolate shutdown owner 按当前 VM 入口核对，不能凭公开说明或是否设置输出 data 猜测。实现前的专项见 Review。

| 失败点 | 后续动作 |
| --- | --- |
| 环境初始化失败 | 不调用 Dart_Cleanup；按记录阶段清理环境 |
| VM flags 失败 / 从未尝试 VM | 清理未转移 native contexts，CleanupEmbedder(NEVER_INITIALIZED) |
| Dart_Initialize 返回错误 | 确认初始化过程中已产生的服务 contexts 已经回收，然后 CleanupEmbedder(INITIALIZATION_FAILED) |
| VM 后置 hook 失败 | VM 仍存在，host Dart_Cleanup 成功后才能清 IO |
| group 实际创建前失败 | host 释放自己仍拥有的 contexts 和 app data |
| root/core/builtin 初始化失败 | shutdown isolate，通过 VM callbacks 回收，不能原地重试 |
| Dart_Cleanup 失败 | CleanupEmbedder(CLEANUP_FAILED) 记录失败，保留 IO，不自动重试 VM cleanup |

普通会话关闭只处理相应 isolate，VM/IO 保持；同一程序 reopen 由上层决定。不能在 VM worker 或 DM 上层 callback 上调用最终 Dart_Cleanup/等待自身线程 join。

## 11. 现有 runtime 的完整覆盖

| 当前实现 | 新接口/上层责任 |
| --- | --- |
| 信号、ICU、process identity、InitOnce | InitializeEmbedder |
| entropy / VM file callbacks | ApplyVMDefaults 与五个 callback 实现 |
| VM flags 与 Dart_Initialize | 上层直接调用公开 Dart API |
| Profile streams / RSS | InitializeVMHooks 或单独组合 callback |
| NewGroup / child data | DM contexts 保存扩展层数据；上层仍管理业务 session 与 children |
| CreateRoot | 上层直接调用公开创建 API，再 SetupNativeAssets |
| SetupCoreLibraries / SetupPackageConfig / builtin _Init | 两个 primitive 或 InitializeIsolate |
| main / 私有 immediate callback | StartMain / DrainMicrotasks |
| 原生资产相对加载 | group 默认 resolver 和基址 |
| Profile service | 三个服务 helper、URI 与 stream/information callback |
| standalone exit depfile / 临时目录 | SetExitHook 调用上层动作；常规 cleanup 后上层执行相应动作 |
| 进程退出码 | GetExitCode |
| root/child close 与等待 | 上层 Dart_ShutdownIsolate / Dart_KillIsolate 和 children 协调；DM 的三阶段清理 |
| VM cleanup / IO cleanup | 上层 Dart_Cleanup → CleanupEmbedder |
| callback/watchdog threads、RPC、异常端口、取消、超时 | 现有上层实现，使用公开 Dart API 与标准 OS/C++ 功能 |

验收边界：现有 dm runtime 与 standalone 上层不得 include SDK 私有头文件，不得直接调用 private Dart hook；唯一允许这些依赖的是 DM 扩展实现。功能应保持，但不要求保留当前内部类/文件组织。

## 12. 实施前需要共同 review 的选择

1. **组合与细粒度**：当前提供完整进程初始化、两阶段 isolate primitive 及组合入口；不单独开放每个 SSL/EventHandler 内部启动函数，避免要求使用者掌握上游资源顺序。未来需要时按清晰资源边界增加模块接口。
2. **显式 native contexts**：增加两个创建函数和三个生命周期通知，让 host 能控制 Dart callback data；代价是比全自动 runtime 多一些调用。这是保留直接 Dart API 编程能力的选择。
3. **VM cleanup 结果声明**：显式传 disposition，承认 DM 无法观察所有直接 Dart 调用；避免产生“DM 自动证明 VM 已退出”的假保证。
4. **JIT/服务范围**：原型保留 kernel 路径。实现先完整迁移当前 AOT 行为，kernel 实现必须单独完成 VM 配置和行为验收；不能把未实现函数包装成已支持。
5. **宿主类型**：静态独立 embedder 是本稿直接目标。Flutter 已有自己的 ICU/IO/VM owner，不能在活跃 Flutter Engine 旁再次调用本稿的完整 InitializeEmbedder；复用局部能力需要单独设计接管/模块契约。

## 13. 验证计划与当前证据

实现位于 `dm-offline/dm/native/runtime/core/src/dm_api.cc`。`dart_adapter.cc` 与 `dm_runtime.cc` 仅保留工具/会话策略，借助 DM_* 与 Dart 公开 API 完成初始化、子 isolate、服务和退出。构建交付 dm_api.h、Dart 原版公共头文件；c-archive 额外生成 dm_program.h，提供静态快照 data/instructions 声明，不再复制 dm_runtime.h。

当前静态产物是 AOT Release/Profile。kernel 服务两个入口返回 native 错误且能力位关闭；它们没有 JIT 实现。原版 dm JIT 工具仍使用原上游宿主，与本扩展层独立。

真实验证由 `dm/test/verify_extension_api.py` 和现有初始化/构建 API 回归完成：五平台双档编译链接；macOS、Android arm64 模拟器、iOS arm64 模拟器运行；单 VM 符号核对；宿主 callback data 保持；Dart 异常/堆栈；三阶段 child 初始化失败收尾；Native Assets 默认、自定义与 host 已安装路径；标准库/微任务/IO/ICU；终态 cleanup 与错误回滚。公开 API 120 项（含远端清理）、原初始化 49 项、移动端 203 项、构建 API 35 项及禁网候选 SDK CLI 6 项均通过。静态分析无问题，native 格式检查 33 文件通过。候选 SDK 位于 `dm-offline/build/tests/extension-api-implementation/sdk/`，不替换既有 dist；本次未重跑完整 clean bootstrap/发布验收。汇总证据位于 `dm-offline/build/tests/extension-api-implementation/verification.json`。iOS 真机仅交叉编译链接，未实机运行。OHOS 已补充 arm64 模拟器普通应用沙箱验证，Release/Profile 的 12 个公开 API 用例通过，设备版本 emulator 6.1.0.126、SELinux Enforcing。

后续升级继续回归：默认参数/ABI 错误、文件 callback quartet、调用顺序/重复初始化、所有失败阶段回滚、Native Assets-before-Dart、用户 data 保持、root/child/service 所有权、创建后失败转移位、cleanup 后不可访问 IO、VM cleanup 失败保留资源、标准 main 与异步错误、微任务、各构建 capability、Android/iOS 模拟器 Release/Profile，以及现有 dm runtime 全量功能回归。服务创建成功返回的 runnable 状态要逐个对照上游 helper 和 VM callback 实际路径验证。

OHOS 补充验收（2026-12-07）：本次候选 SDK 在 HarmonyOS 6.1.1 / emulator 6.1.0.126 arm64 模拟器中通过公开扩展 API 的 12 个独立应用进程用例（Release/Profile 各 6 个），21 项编译/链接/应用驱动检查，以及原 runtime 的 18 项检查（含 4 个业务/FFI App 用例和 Profile VM Service RPC）与 53 项可执行文件检查（另有 1 条设备清理记录）。应用处于 normal_hap、SELinux Enforcing，不修改安全策略。产品代码/runtime 不需额外修改；新增回归使用 `verify_extension_api.py --target ohos-arm64 --ohos-device ...` 和 `verify_ohos_app.dart --extension-api`。报告位于 `dm-offline/build/tests/extension-api-implementation/ohos/`，应用已卸载，中间归档已清理；不代表 OHOS 真机验收。
