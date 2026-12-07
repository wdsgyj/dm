# DM 完整 Dart Embedder API 导出设计

日期：2026-12-07。状态：设计稿 v1，已做源码与设计自审；用户已决定暂缓实施，仅保留设计文档。审查结果见 [Review](DM-EMBEDDER-API-EXPORT-REVIEW.md)。本文中的新文件、宏和接口名是拟定名称，不代表当前 SDK 已提供。

当前执行约定：不实现完整 API 引导入口、函数表、跳转函数、客户端缓存或原名兼容层。已完成的 iOS Flutter 动态库 `Dart_*` 导出隐藏继续保留，原版 DL 保持原机制，dm runtime 静态库保留原 API 定义供直接静态链接。后续 dm SDK 内置 Dart SDK 升级、FM 切换 dm 成品或同步 Dart 源码时均维持此约定，不因版本同步自动启动本文方案。正文描述的是未来方案，须在用户明确恢复该工作后实施。

## 目标与范围

向 native 调用方开放 DM 所集成 Dart VM 的完整公开 Embedder API，保持上游函数原型与函数实现不变。新增的实现文件提供统一后缀的跳转函数，独立函数表使用原始 API 名称作为键。它与原版 API DL 并行，不修改 `dart_api_dl.h`、`dart_api_dl.c`、`NativeApi.initializeApiDLData`、DL 函数表或 DL 版本号。

当前基线是 Dart 3.14.2，提交 `00891b1a251ec6b56a9819c6e2fedad7a9de5372`。本版覆盖三个头文件中直接声明的全部 307 个公开函数：

| 来源 | 数量 |
| --- | ---: |
| `dart_api.h` | 272 |
| `dart_native_api.h` | 8 |
| `dart_tools_api.h` | 27 |
| 合计 | 307 |

包括原版 DL 已覆盖的 41 项；不按插件用途、生命周期危险程度或包体积删减 API。回调 typedef、宏、其他扩展头文件和 VM 私有 C++ 接口不属于这 307 个函数。API 清单和环境限制分别见[完整差集清单](DART-API-NOT-IN-DL.md)与[能力说明](DART-EMBEDDER-API-CAPABILITIES.md)。`dart_tools_api.h` 的不稳定性质仍然存在。

初次落地对接 DM 的移动端 runtime 与 FM Android/iOS arm64 Release，包括已有的 iOS 模拟器 Release。开放接口本身不改变已有 JIT/AOT、Product、动态模块等构建选择，不重新编译第二份 VM。需要其他 runtime 模式时，对同一清单用该模式真实的编译配置构建。

## 已确定的约束

1. 上游公开声明及原 API 实现不改写；新增源码和必要构建接入以离线 patch/维护文件保存。
2. Engine 侧跳转函数统一采用 `_DM` 后缀，表项名称仍是 `Dart_…` 原名。
3. 原函数因构建条件真正没有实现时，表项保留，地址为 `NULL`，不编译对缺失符号的引用。
4. 原函数仍存在而内部返回不支持、固定值或空操作时，保留跳转地址并调用原函数，保持上游行为。
5. 静态表按名称排序，初始化时二分查找并缓存；后续读取缓存、检查空值和调用均为 O(1)。
6. 功能信息只描述构建结果，不用于人为隐藏已有实现。接受代码保留带来的包体积增加。
7. 所有地址最终属于宿主现有的那一份 VM；客户端适配库不携带 VM、snapshot 或 DM runtime。
8. Android、iOS 真机和 iOS 模拟器统一扩展导出策略：Dart Embedder API 的动态访问只通过独立引导入口，Engine 原版 `Dart_*` 和新增 `_DM` 跳转函数均保持内部绑定，不作为动态公共符号。客户端不按平台选择“直接原符号”和“桥接”两条路径。

## Engine 侧结构

```text
Dm_GetEmbedderApiV1（独立公共入口）
    └─ 只读描述符与按原名排序的表
         ├─ "Dart_Invoke" → Dart_Invoke_DM → Dart_Invoke
         ├─ "Dart_LookupLibrary" → Dart_LookupLibrary_DM → Dart_LookupLibrary
         └─ 原函数未编入的 API → NULL
```

拟新增 `dm_embedder_api_exports.cc`。以下仅为结构示例，实际声明由清单生成：

```cpp
extern "C" Dart_Handle Dart_LookupLibrary_DM(Dart_Handle url) {
  return Dart_LookupLibrary(url);
}

// 表项的 address 类型是通用函数指针，不是对象指针 void*。
{"Dart_LookupLibrary",
 reinterpret_cast<DmApiFunction>(&Dart_LookupLibrary_DM)}
```

跳转函数只转发参数和返回值，不接管 VM 初始化、线程调度、scope、异常或内存所有权。不把原 API 调用重新投递到其他线程。原 API 返回的句柄、错误字符串、buffer、回调和生命周期契约原样继承。优化器可以将跳转实现为尾调用，但设计不依赖这种优化。

原函数的声明、定义不重命名；后缀只用于新增跳转函数。跳转函数可在 Engine 内部保持 hidden，函数表仍能返回其地址。最终映像必须保留这些实现，不能只在中间 archive 中存在。

## 宏与 NULL 的语义

每项清单记录两个不同维度：`symbol_present`（符号实现是否编入）和可选的功能描述。只有 `symbol_present` 控制地址是否为 `NULL`。这里的存在性指实现是否实际链接入 Engine，不是该名称是否在动态导出表中；隐藏动态符号不会把已存在实现的表项变成 NULL。

```cpp
// DM_API_HAS_EXAMPLE 是清单生成的条件名，非现有 Dart 宏。
#if DM_API_HAS_EXAMPLE
// 定义对应 _DM 跳转函数，并将其地址加入表。
#else
// 不生成跳转实现；同名表项的 address = nullptr。
#endif
```

这些条件必须来自真实源码和目标的编译宏，不得以 `#ifdef Dart_函数名` 判断函数是否存在，也不得依靠弱符号、`dlsym` 或链接失败后猜测来判定。生成物要使用与相应 VM 目标一致的编译配置，包括 `globals.h` 推导出的宏。条件必须同时覆盖跳转定义、地址引用和类型断言，避免空地址分支之外仍然引用已删除的原声明/实现。

目前核对的 307 个函数，大部分功能裁剪是在函数体内保留错误/空操作实现，而不是删除入口。特别是关闭 `DART_DYNAMIC_MODULES` 时，两项 bytecode 加载函数仍存在并返回不支持错误，因此这里仍应给出非空跳转地址。

约定：

| 查询结果 | 含义 |
| --- | --- |
| 找到名称，地址非空 | 当前构建存在原 API 入口；不保证某个操作可以成功 |
| 找到名称，地址为空 | 清单认识该 API，但当前构建没有其原始实现 |
| 没找到名称 | 当前清单不包含该名称，或调用方拼写错误 |

后两种情况取得的函数地址均为 `NULL`，同时通过独立查询状态区分原因。`NULL` 不是数组结束标志：表由 `entry_count` 限定长度，二分查找不能在遇到空地址时停止。

## 独立导出协议

不复用上游 `DartApi` 数据布局和版本。新增 `dm_embedder_api.h` 提供仅依赖标准 C 类型的引导声明。建议的 v1 布局如下，正式实现前由 C/C++ 双端编译检查固定布局：

```c
typedef void (*DmApiFunction)(void);

typedef struct {
  const char* name;
  DmApiFunction address;
} DmEmbedderApiEntry;

typedef struct {
  uint32_t struct_size;
  uint32_t abi_major;
  uint32_t abi_minor;
  uint32_t entry_size;
  uint64_t entry_count;
  uint32_t pointer_size;
  uint32_t reserved;
  const char* public_api_abi_id;
  const char* runtime_build_id;
  const char* target_abi;
  uint64_t build_features;
  const DmEmbedderApiEntry* entries;
} DmEmbedderApiTableV1;

/* 返回独立的引导状态码；成功时 *out_table 指向宿主只读数据。 */
int32_t Dm_GetEmbedderApiV1(
    uint32_t requested_major,
    const DmEmbedderApiTableV1** out_table);
```

`Dm_GetEmbedderApiV1` 使用 C linkage 和该平台 C 调用约定。它只返回静态数据，不创建/进入 isolate、不初始化 VM、不分配 VM 对象。`out_table` 为空时返回参数错误；其余失败在返回前将 `*out_table` 清空。初始化扩展不等于允许调用尚未初始化 VM 的 API。

协议检查顺序：引导入口 → 返回状态与非空描述符 → 必需结构长度及 entry 布局 → major/minor → target/pointer ABI → public API ABI ID → 表顺序和名称唯一性 → 缓存解析。major 不同拒绝；同 major 只允许尾部追加字段，调用方不得读取 `struct_size` 之外的数据。minor 仅表示该导出协议的兼容增量，不替代 Dart API ABI 校验。

v1 的 `entry_size` 必须等于本地 `sizeof(DmEmbedderApiEntry)`；不能只接受更大 entry 后仍按本地数组步长读取。未来需要不同 entry 布局时升级协议。

`public_api_abi_id` 的 v1 算法固定为：对 ABI manifest 按键排序、以 UTF-8 和无额外空格的 JSON 序列化，再计算 SHA-256。manifest 至少包含 SDK 提交、三个原始公开头文件各自的 SHA-256、相关 ABI 补丁标识、生成协议版本、按 API 名排序的精确签名、公开类型/枚举的目标布局与取值、目标 triple、指针宽度、字节序、调用约定和影响公开 ABI 的编译选项。生成工具及 manifest schema 一并固定。构建路径、时间戳、注释外的绝对源码位置和函数的运行地址不进入 manifest。因为原始头文件哈希也参加计算，头文件即使只改注释也会触发保守的不匹配。

v1 采用严格匹配，不宣称不同 Dart 版本间的完整 Embedder API 二进制兼容，不能只用“都是 3.14.2”代替校验。`runtime_build_id` 用于识别实际运行的成品，与客户端本地 SDK 打包时间无关。功能开关的取值独立记录；开关仅改变实现存在性或功能时不改变 ABI ID，如果同时改变公开签名/类型布局则必须改变 ABI ID。

`build_features` 给出 AOT runtime、AOT precompiler、Product、dynamic modules、timeline、profiler 等已编入的功能位；未知位忽略。它不能证明服务已经启动、入口被 AOT 保留、线程正确或 native assets 齐全。公开这类状态不会自动获得相应能力。

## 获取宿主入口与单 VM 绑定

Android、iOS 真机和 iOS 模拟器采用同一条 Dart API 动态访问规则：公开 `Dm_GetEmbedderApiV1`；原始 `Dart_*` 和后缀跳转函数对最终 Engine 外部隐藏，Engine 内部继续正常链接。Flutter 自身的其他公共符号、Objective-C/Swift 接口、JNI 及其现有平台导出契约不属于这次收敛范围。

| 符号类别 | Android Engine | iOS Engine（含模拟器） |
| --- | --- | --- |
| `Dm_GetEmbedderApiV1` | 公共导出 | 公共导出 |
| 原版 `Dart_*` | 内部绑定、隐藏 | 内部绑定、隐藏 |
| 新增 `Dart_*_DM` | 内部绑定、隐藏 | 内部绑定、隐藏 |
| 原版 DL 函数表 | 保留、独立 | 保留、独立 |

客户端始终使用同一初始化器、二分查找器、缓存布局和调用实现，不增加 `#if iOS` 直接访问原符号的分支。原名客户端兼容 archive 也在两个平台使用相同缓存路径。只有最终链接器语法与宿主如何取得已加载 Engine 模块地址的平台接入部分不同。

这是对当前 iOS FM 的导出兼容性变更：改造前直接链接或 `dlsym` 查询 Engine 原版 `Dart_*` 的外部代码必须迁移到统一接口。上游 DL 通过现有 VM 函数表取地址，不依赖这些名字的动态导出，因此保持逻辑不变，但仍需回归验证。隐藏入口名称不是删除机器码，也不减少 307 项的开放范围。

推荐由宿主将确定属于当前 Engine 的引导函数地址传给 native 客户端。动态宿主也可以在**明确的已加载 Engine 模块句柄**上查找该唯一符号。禁止遍历进程寻找任意 VM provider，也不使用 `RTLD_DEFAULT` 自动猜测归属。静态宿主可以直接引用引导入口。

普通原版 Engine 没有入口时，扩展初始化返回“无扩展入口”；它不影响调用方继续使用上游 DL。扩展不需要也不消费 `NativeApi.initializeApiDLData`。

描述符、名称、字符串、跳转地址在 provider 映像存续期间有效。宿主需保证客户端与正在执行的调用全部结束前不卸载 provider；初始化器不会为任意裸函数指针自动延长模块寿命。VM cleanup 后，函数表可能仍在内存中，但除原版允许的操作外不再调用 VM API。v1 不提供热替换、重绑定或自动重新初始化 VM。

## 二分查找与缓存

表为连续静态数组，按名称的大小写敏感 ASCII 字节顺序排序，排序规则与运行时 `strcmp` 一致，不使用 locale 或哈希表。名称唯一、以 NUL 结尾；地址允许为空。表只含已知清单项，含空地址的表项也计入 307 项。

客户端在显式初始化阶段解析全部本地清单项，而不是把查找放进每次业务调用：

```text
未初始化
  → 在临时存储中校验 provider 和表
  → 对本地每个 API 名称做二分查找
  → 按原型还原函数指针，缓存地址及查询状态（包括 NULL）
  → 校验调用方声明的必需 API
  → 一次性发布完整客户端上下文
  → 后续只读使用
```

N 是客户端清单项数，M 是 provider 表项数：单项查询 O(log M) 次字符串比较，批量解析 O(N log M)，一次表验证 O(M)。严格计入名称长度 L 后，二分字符串比较为 O(L log M)。缓存空间 O(N)。

之后通过本地生成的固定索引或具名字段读取缓存，查询可用性和调用准备都是 O(1)。热路径不做名称比较、二分查找、哈希、分配或加锁，不每次经过统一的字符串查询函数。缺失项缓存为空，不因下一次调用自动重试。地址存在但因临时运行状态失败的结果不缓存为“API 不可用”。

独立状态码至少区分：成功、参数错误、无引导入口、协议不兼容、公开 API ABI 不兼容、表无效、缺少必需 API 和绑定冲突。逐项查询状态区分可用、已知但无实现、名称未知；当前严格 ABI 匹配下，本地 307 项若名称缺失应判定表不完整并拒绝初始化，而不是悄悄降级为宏关闭。宏关闭必须保留同名空地址表项。

所有通用函数指针必须在调用前还原为该项的**精确原型**，包括参数、返回类型、回调类型与调用约定，不能直接以 `void (*)(void)` 调用。v1 目标限定当前支持的原生 C ABI；不借用对象指针大小关系解释任意函数指针。

## 客户端调用方式与原名兼容

### 显式函数表调用

新增的客户端头文件包含原版公开头文件以取得类型定义，并提供具名的类型化缓存字段。它不重新声明同名全局函数指针，因此可与原版函数声明共存。

```c
/* 以下均为设计示例。client 初始化后为只读。 */
const DmEmbedderApiClient* client = /* 初始化取得 */;

if (client->api.Dart_LookupLibrary != NULL) {
  Dart_Handle library = client->api.Dart_LookupLibrary(url);
}
```

这里字段名保留原名，没有 DL 后缀；调用路径是“缓存指针 → Engine 后缀跳转函数 → 原 API”。该方式适用于客户端与 VM 同映像或不同映像的情况，扩展不会改变原版 API 原型。

### 保持 `Dart_Foo(...)` 直接调用

如果需要已有 native 源码的普通函数调用点完全不变，额外交付仅包含转发函数的客户端兼容 archive。它实现原名、原签名函数，但不修改上游原型或 VM 原函数源码：

```text
客户端 Dart_LookupLibrary（本地适配函数）
    → 已发布的缓存字段
    → Engine Dart_LookupLibrary_DM
    → Engine 原版 Dart_LookupLibrary
```

函数表中的原名只是查询键，不会自行变成调用方的链接符号；因此这一层不能被“按原名查表”代替。它不在 Engine provider 中链接。

兼容 archive 的所有 `Dart_*` 定义必须对客户端映像内部绑定并隐藏，不能通过客户端动态导出，也不能被 Engine 引用。每个最终客户端映像只链接一份适配实现。若同一映像已经包含 VM 原 API 定义或其他同名适配实现，则不链接兼容 archive；使用原 VM 直接调用或显式表方式，避免重复定义。

该模式保证正常函数调用的原名与原型，不保证函数地址身份相同：客户端 `&Dart_Foo` 是客户端适配函数地址，不是原始 VM 函数地址。也不保证堆栈中没有新增适配帧。不得据此宣称二进制符号身份或所有可观察行为完全等同于直接链接。

兼容模式只能在初始化并成功检查所需 API 后使用。新增的 O(1) `DmEmbedderApiHas(client, local_api_id)` 可辅助检查，但字符串形式的动态查询不作为热路径。生成的 local API ID 只用于本地缓存索引，不作为跨版本的 provider 表索引。

不可用 API 的缓存仍为 `NULL`。原名适配函数若被误调用且缓存为空，视为调用方违反前置条件：通过独立的 fail-fast 诊断报告 API 名称并终止，不伪造返回值、不返回成功、不重新查表。正常的不可用处理在查询/必需 API 检查阶段完成。这样才能在不改变任意原型（特别是 `void`）的前提下保留明确行为。

fail-fast 是兼容适配库对非法调用的拟定策略，需要在实施前确认；显式表方式没有这一额外策略，直接向调用方提供可检查的 `NULL`。

## 并发与符号绑定

显式客户端上下文在私有临时存储中构建，失败时不发布部分结果；成功后字段不可变。调用方通过互斥量、release/acquire 或线程启动等标准同步手段发布上下文。不同客户端可以各自初始化，但每个上下文固定绑定一个 provider。

原名兼容模式每个客户端映像只允许绑定一次。使用一次性同步发布完整上下文；同 provider 的重复初始化可返回成功，另一 provider 返回冲突。失败必须允许后续显式重试，不能把“暂时未加载 Engine”永久记录为初始化完成。不能在持有初始化锁时调用 Dart API 或执行用户回调。发布成功后的调用不加锁。

初始化过程在调用方完成发布前不允许调用原名适配函数；违反此前置条件与缺失地址一样进入 fail-fast。缓存不需要在热路径做引用计数，但宿主必须保证其寿命和 provider 寿命。v1 不支持释放后继续调用，也不提供并发 shutdown/rebind。

需要区分两个防递归边界：

1. 表项地址明确取 Engine 的 `_DM` 跳转函数，不通过进程全局名称查找填表。
2. `_DM` 跳转函数对原 `Dart_*` 的引用绑定 Engine 内同一份 VM，不能被客户端原名适配函数截获。

Android 使用当前 Engine 的本地符号绑定与 version script；iOS 最终链接也将原版 `Dart_*` 与后缀跳转函数收敛为内部符号，并使用正常 two-level namespace 和同映像定义绑定。两端客户端兼容定义均隐藏并验证内部绑定；不以 `-undefined dynamic_lookup` 或 flat namespace 查找 VM 原函数。不为了此功能对所有系统符号粗放应用符号重绑定。

实现验收要检查最终 ELF/Mach-O 的导出、重定位/调用绑定，以及多个客户端映像并存的行为，不能只看“源码写了后缀”或“中间 archive 有符号”。性能上的两次转发不等于两份 VM。

## 生成、构建与交付

新增权威清单记录每个函数的来源位置、精确签名、原函数名、后缀函数名、符号存在条件和功能说明。初次用固定版本 Clang AST/预处理信息提取函数与类型；仅用正则统计数量不足以生成完整 ABI 声明。条件存在性仍需对照实际定义审查，不能只读公开头文件。

同一清单生成后缀声明/实现、已排序的 Engine 表、客户端类型化字段及解析代码、可选原名兼容函数、API ID、ABI 校验资料及清单报告。无手写维护两套函数签名。Engine 侧用函数指针类型静态断言核对新增跳转与原声明；客户端用 C 和 C++ 编译检查原型、回调及结构体返回。

生成工具必须固定版本、可离线运行且输出确定；只写变化的文件，不复制整套 SDK，不额外保存依赖库。SDK 升级时清单差异、签名和条件变化必须可审查；增删 API 应让一致性检查明确报告变化。

拟增加 `dm_enable_embedder_api` 构建开关。在本功能支持的 DM runtime 成品中默认启用；关闭只关闭该扩展，不改变原版 DL。provider 源码必须加入真实 VM/runtime 目标，使用其宏；只把文件放进 SDK include 目录不会生效。

DM 离线维护构建输出包含 provider 的 runtime、三个原版头文件、独立 bootstrap/client 头文件、轻量客户端 archive、可选兼容 archive、ABI/功能元数据；清单与 SDK 成品 hash 关联。显式客户端上下文不依赖 DM 业务 `dm_runtime.h` 的 ABI 8，也不改变该业务接口的既有契约。

FM 继续只消费 `dm-offline/dist` 中新发布的 SDK；只改 FM 自身 GN 参数不能给旧预构建 archive 补上 provider。FM 校验成品扩展版本与 ABI 信息后链接现有 DM runtime，不能再链接 Flutter 的第二份 VM。

最终链接还需要两个动作，分别解决不同问题：

- 保留：以实际引用或精确的 linker keep/undefined 指定保留 `Dm_GetEmbedderApiV1`，使 archive 中的 provider 对象被抽取且不被 dead stripping；其函数表引用继续保留跳转与原 API。避免为此粗放 whole-archive 所有依赖。
- 导出：Android `android_exports.lst` 明确增加该唯一符号，保留其余 `Dart_*` 的 local 规则。Apple 最终映像保留该引导入口，并通过 linker unexported symbols 规则（对象符号拼写如 `_Dart_*`）隐藏原 API 与后缀跳转；需检查现有 exported symbols 配置是否存在冲突并合并到正确的最终链接目标。`visibility(default)` 不能覆盖 Android 的 `local: *`，也不能代替静态 archive 的保留规则。不得为隐藏 Dart API 误删 Flutter 的其他现有公共导出。

新增维护文件放在 `dm-offline/dm/native/runtime/` 下的独立目录；上游 GN 接入保存到 `dm-offline/required/patches/`，FM 最终链接/导出接入保存到 `fm-offline/required/patches/`。沿用现有 manifest 中固定提交、补丁与输入/输出哈希。原版 API 的函数体/原型不需要改动，必要构建文件接入仍须记录为 patch。不能通过编辑 ignored 的 build 工作树作为最终交付。

## 验证与验收计划

本节是完整 API 扩展实施后的验证要求，桥接、缓存和原名兼容层尚未实现，因此尚未执行其构建或运行测试。单独的 iOS 原 API 导出隐藏、内部定义保留及原版 DL 模拟器运行已验证，记录见 [Review](DM-EMBEDDER-API-EXPORT-REVIEW.md#已实施的-ios-动态导出隐藏)。

| 验证层 | 必须证明的结果 |
| --- | --- |
| 清单与生成 | 307 项覆盖、名字唯一、字节序有序、签名一致；生成结果可复现 |
| 查询与缓存 | 首项、中间、末项、未知名称、已知 NULL 均正确；缺失项不截断表；后续调用不会增加查询计数 |
| ABI 协议 | 错 major、错误 public ABI ID、目标不符、截断 descriptor、错误 entry 大小、乱序/重复名称被拒绝；不发布部分缓存 |
| 条件编译 | 生产目标所有宏组合的真实声明/定义匹配；使用独立 fixture 实际删除某函数定义，证明 NULL 分支无 undefined reference |
| 特性语义 | 分别验证“存在但不支持”的 bytecode/JIT API 与“原符号不存在”；不能只把 `dart_dynamic_modules=false` 当成符号消失测试 |
| 并发 | 多线程初始化/读缓存无数据竞争；失败可重试；不同 provider 重绑拒绝；无初始化回调重入 |
| 链接/递归 | Android 与 Apple 最终入口存在，Engine 原版/后缀 `Dart_*` 和客户端兼容库原名符号均不动态外泄；实际调用到同一 Engine VM；不同客户端不会互相截获 |
| 平台统一 | 相同客户端源码和调用路径覆盖 Android/iOS；原名动态查询两端均失败而统一取表均成功；隐藏符号后原版 DL、Flutter 初始化和插件加载仍正常 |
| 原型/转发 | C/C++、整数/浮点/指针/结构体返回、回调与输出参数准确转发；void 与错误返回不被包装层改写 |
| 原版 DL | 原 41 项初始化和代表性通信/句柄操作仍正常；旧客户端在带扩展 Engine 上正常；普通 Engine 上仅扩展发现失败 |
| 生命周期 | 取表本身不启动 VM；VM 未初始化/cleanup 后不误调用；不销毁 Flutter 所有的 VM/isolate |
| 端到端 | Android arm64 与 iOS 模拟器 arm64 Release，在正确的 isolate/scope 内完成库查询、已保留入口调用和对象往返 |
| iOS 真机 | 首先完成交叉编译/最终链接；实际签名部署与运行需要可用设备，单独记录，不能用模拟器结果代替 |
| 体积 | 记录扩展前后最终产物增量，只作为成本报告，不因此删减 API |

端到端测试只调用生命周期合法的代表性 API，不能为了覆盖率随机调用全部 307 项。不可用地址在调用之前检查；对 Product 暂停等已知 FATAL API 不在验收进程中试调用。AOT 入口测试显式保留所需类/函数，不把 tree shaking 后的缺失误归因于导出桥接。

## Review 后待确认与落地顺序

当前不进入落地阶段。以下顺序仅供未来恢复实施时参考；SDK 版本同步不视为恢复实施授权。

核心机制已确定。未来实施前仍需确认原名兼容库对“未初始化/未检查 NULL 就调用”的 fail-fast 策略；该问题暂时保留，不阻塞维持现有导出策略。

建议顺序：清单/协议/生成检查 → provider 与客户端缓存 → 可选原名兼容库及绑定验证 → DM 离线源码构建并发布成品 → FM 消费、最终入口导出与端到端验收。每一步的产物和测试结果可独立审查，不把未构建的设计宣称为可用 SDK。

## 源码依据

- 上游静态 DL 数组与取表位置：`runtime/lib/ffi.cc` 的 `dart_api_entries`、`DartApiDLInitializeData`。
- 上游客户端线性解析：`runtime/include/dart_api_dl.c` 的 `FindFunctionPointer` 和 `Dart_InitializeApiDL`；本扩展采用独立二分解析器。
- 宏与功能限制：`runtime/vm/globals.h`、`runtime/vm/dart_api_impl.cc`、`runtime/vm/native_api_impl.cc`。
- 当前 Android 导出白名单：`flutter/shell/platform/android/android_exports.lst`，存在 `local: *`。
- 当前 FM 替换 VM 链接入口：`fm-offline/required/patches/0006-dm-runtime-and-integrated-snapshot-tools.patch`。
- 当前 DM 成品与源码 patch 规则：`dm-offline/required/patches/README.md`、`upstream_patches.py` 和 Apple/Android runtime 构建脚本。

上述上游路径相对于本工程固定的 Dart/Flutter 源码树；API 定义的固定提交链接见[能力说明](DART-EMBEDDER-API-CAPABILITIES.md#核对来源)。
