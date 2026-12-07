# 编译行为与宿主行为 API 设计

2026-12-07 更新：公共嵌入接口已改为 [dm_api.h](DM-EXTENSION-API-DESIGN.md)，复用 Dart API；下文的旧会话/RPC 接口现为内部实现。归档产物改交付 dm_api.h、Dart 公共头文件及 dm_program.h。

更新：2026-12-02。编译行为与宿主行为分离、公共 Kernel pipeline、工具链自动发现和 Dart 符号包已实现，API/平台回归纳入默认验收。当前基线为 Dart 3.14.2，公共 C 接口为 ABI 8 / protocol 4，旧产物需使用匹配 SDK 重建。对应能力清单见 [EXE-CAPABILITY-AUDIT.md](EXE-CAPABILITY-AUDIT.md)，最新发布及设备验证范围见 [当前上下文](CONTEXT.md#最新发布与验证范围)。

## 接纳原则

2026-12-03 新约定：原工具入口保留锁定上游行为；不再使用“与 dm 设计冲突”作为限制原工具的理由。公共 API 本身仍是 dm 专属业务构建接口。复用编译机制时，原工具兼容策略与 dm 专属策略必须隔离；是否需要扩展该 API 或改用上游命令链尚待 review，见[能力边界](ORIGINAL-TOOL-CONTRACT.md)和[问题列表](ORIGINAL-TOOL-ISSUES.md)。

dm 专属 API/业务 runtime 当前边界仍为：既定平台/架构、每进程固定程序、业务 AOT 与匹配 runtime 绑定、无 assets/mirrors/断点/热重载、业务断言关闭、用户先 pub get，以及既定 dmr 语法。这些边界不得自动套到原工具上。CLI 语法不同不等于底层能力冲突；既有原工具入口虽然没有复用 dmr parser，仍通过 BuildRequest/Project/Compiler 继承了这些限制，属于待修复缺口。ABI/快照与目标匹配等共同校验应保留，确需新增底层能力的项目单独 review。

## 分离三个维度

| 维度 | 决定什么 | 不决定什么 |
|---|---|---|
| 产物类型 | executable、c-archive，未来 c-shared 的生成与链接 | 是否允许退出宿主、如何处理全局错误 |
| Dart 入口行为 | 标准 main 启动或 C 路由服务，生成何种 bootstrap/入口元数据 | clang 参数、签名方式、宿主事件循环 |
| 运行时宿主行为 | exit 权限、错误处理、空闲处理、上下文、生命周期 | 前端入口发现、业务函数类型推导、产物格式 |

`dmr build -buildmode exe` 默认选择“exe 产物 + main 入口 + 独立宿主”；`c-archive` 默认选择“合并静态库 + 路由入口 + 嵌入宿主”。CLI 使用明确组合，但共同实现不再通过同一个 executable 布尔值同时决定三件事。

Profile/Release 是独立的 runtime 配置维度，不是第三种宿主行为。未来 Godot、桌面等宿主使用相同共同 core，不引入平台 wrapper。

## Dart 编译 API

公开入口为 `package:dm/build.dart`。CLI 负责把 ArgResults 转为有类型、不可变的请求；公共构建流程不接收 ArgResults，也不直接查找命令行选项。API 调用方可复用工程解析、CFE、签名分析、AOT 后端、目标工具链和产物记录。

当前接口：

```dart
Future<BuildResult> build(
  BuildRequest request, {
  required BuildBehavior behavior,
  required ArtifactEmitter emitter,
  Resources? resources,
  KernelPipeline? pipeline,
});

abstract interface class BuildBehavior {
  int get programFlags;
  Future<List<ProgramSpec>> resolvePrograms(BuildContext context);
  String probeSource(ProgramSpec program);
  Future<PreparedProgram> prepareProgram(
    BuildContext context,
    ProgramSpec program,
    String kernel,
  );
}

abstract interface class ArtifactEmitter {
  bool get executable;
  Future<BuildArtifact> emit(
    BuildContext context,
    CompiledProgram program,
  );
}
```

类型职责：

- `BuildRequest`：目标、runtime 档位、输出路径、defines/实验选项、混淆/debug info、依赖记录、前后端及链接附加参数。路径基准和生效配置在开始时确定。
- `BuildContext`：已验证配置、固定的编译环境、包解析、工具链、日志及输出位置；提供共同编译服务，不要求扩展者自己启动 gen_snapshot。
- `ProgramSpec`：输入和声明的入口；输入类型可表达源文件或已链接 Kernel。dmr 的 pubspec 约束在其 resolver 执行，不成为整个 API 的硬限制。
- `PreparedProgram`：入口解析结果、生成的桥接代码、协议/运行时需求和依赖；不是已经链接的产物。
- `CompiledProgram`：共同编译链生成的 AOT 对象、descriptor、匹配 runtime 与原生链接输入、符号资料。
- `BuildResult/BuildArtifact`：产物、依赖文件、符号文件、manifest 和各阶段记录，不以 stdout 文本作为机器接口。

`BuildRequest.retainAnalysis` 默认启用，`BuildArtifact.analysisFiles` 返回长期物料相对于输出根目录的路径及 SHA-256。自定义 emitter 从 `CompiledProgram.analysisDirectory` 获得分析目录，可保存最终 link.map 和 strip 前 symbols.txt；共同流水线负责索引和最终产物身份。官方文件输出适配器可关闭长期分析，保持其临时目录清理行为。目录布局与生命周期见 [构建分析物料](BUILD-ANALYSIS.md)。

首批组合：

```dart
await build(request,
  behavior: MainBehavior(),
  emitter: ExecutableEmitter());

await build(request,
  behavior: ExportBehavior(),
  emitter: ArchiveEmitter());
```

共同流水线负责准备输入 → 生成 Kernel → 解析/校验入口 → 生成最终桥接 → AOT → 汇编 → descriptor → emit。某些输入已完成的阶段可以通过明确的输入状态跳过，不让扩展者重新实现一套编译链。behavior 只负责入口相关步骤；emitter 只负责输出和宿主链接。共享编译阶段继续保证两次前端的 defines、目标、Product 配置一致，并负责依赖/诊断记录。

`MainBehavior` 使用 CFE 的导出命名空间和合法 main 规则，不沿用导出路由的基础类型限制；启动不 await main 的返回 Future，由 VM 活动端口决定存活。

`ExportBehavior` 使用 pubspec 路由、Kernel 签名推导和请求协议；返回 Future 仍必须完成后再回复，session 在空闲后仍能接收新调用。两种入口共享数据编码、异常诊断等协议基础，但各自的入口代码独立成模块，不在同一个模板中不断加入 exe 分支。

`ExecutableEmitter` 负责 C main/host、最终链接、原生符号提取、strip/签名与 executable manifest；`ArchiveEmitter` 负责合并归档、公共头文件和宿主链接说明，不链接 standalone host、不提供 main，也不执行最终宿主映像的进程签名步骤。

组合在构建前检查协议、目标和能力要求。例如 ArchiveEmitter 没有最终链接步骤，应继续拒绝显式 ldflags；单 AOT 模式拒绝多 loading unit 输出。自定义 behavior/emitter 可以复用共同链路，但不能跳过 AOT/runtime 匹配、ABI、必需编译配置和资源校验。

## 内存 Kernel 转换管线

`build(..., pipeline: KernelPipeline(...))` 在最终 CFE 编译之后、VM 全局转换/TFA/裁剪和 AOT 后端之前插入有序的内存 IR 转换。每个阶段接收并返回 `Component`，支持同步/异步回调；阶段间不序列化，每步结束验证结构。最初的签名探测不执行转换。

pipeline 与入口行为、产物类型独立，供 `MainBehavior` / `ExportBehavior` 和 `ExecutableEmitter` / `ArchiveEmitter` 共用。启用的内置阶段先执行，再执行显式注册阶段；默认不启用内置扩展。dmr build/test 可通过 `-pipeline` 选择已编入工具的扩展，不能动态加载插件。

完整的命令用法、接口说明、独立 package 编写与驱动接入示例、IR 改写约束、报告目录和生命周期、测试与内置注册步骤，统一见 [编译 pipeline：使用与中间件开发](BUILD-PIPELINE.md)。常量转换参数与语义边界见 [dm_constant_obfuscation](../dm-offline/dm/packages/dm_constant_obfuscation/README.md)。

## 单一 C API 的行为配置

运行时 API 仍通过一个 `dm_runtime.h` 提供。按进程配置、会话上下文、会话策略分层扩展；行为选项使用有类型枚举/结构，不能在 core 中读取 buildmode 字符串。

| 配置层级 | 内容 | 生命周期 |
|---|---|---|
| Runtime 配置 | 与编译配置兼容的 VM 选项、Profile/服务配置、进程级身份 | 首次 VM 初始化前确定；后续冲突配置报错 |
| Session 上下文 | script URI、必要的包解析信息及 session 所属子 isolate 上下文 | 打开时复制；保留到关闭完成 |
| Session 行为 | exit 权限、未处理异常的 session 处理方式、空闲后的 session 处理方式 | 打开时确定；不等同于进程退出权限之外的任意 host 操作 |

当前提供 `DmRuntimeOptions`、`DmServiceOptions`、`DmSessionContext`、`DmSessionBehavior`，接入 session options。提供初始化/预设辅助函数，调用方不必手工填充大量默认字段。现有 VM Service 函数作为兼容入口委托到统一配置，避免两套相互竞争的服务状态。

预设行为：

| 行为 | embedded 默认 | standalone 默认 |
|---|---|---|
| Dart exit() | 禁止终止宿主进程 | 允许，且必须满足编译产物声明的权限 |
| 根未处理异常 | 报告事件，保留 session | 报告事件并终止此次运行；host 映射退出码 |
| 根活动端口空闲 | 报告状态，由宿主管理 session | 完成本次运行，host 关闭 session |
| 业务函数 Future | 完成后返回对应请求结果 | main 不通过等待 Future 决定进程存活 |
| 子 isolate | 共同 core 管理，归属 session | 同一共同实现；运行结束时按 CLI 语义终止剩余子 isolate |
| cwd、环境、信号的进程级修改 | 不隐式修改 | 只在 standalone 适配中按明确的 CLI 规则处理 |

这些预设只组合基础能力。策略导致关闭时必须保证事件与状态转换恰好一次；例如 core 已按策略关闭，host 不能再竞争发起另一条关闭流程。根 idle、session CLOSED 和 VM 最终清理是三个不同阶段。

core 不负责格式化终端错误、解释 shell argv、调用宿主 exit、停止 Looper/RunLoop 或读取 exe 的环境配置。core 负责执行 Dart、落实显式权限、调度/关闭子 isolate、发出诊断和生命周期事件。嵌入宿主可使用事件实现自身行为；不要求注册可重入 C++ 策略对象或复制 runtime 实现。

`DART_VM_OPTIONS` 的解释属于 standalone host；解析后通过统一 Runtime 配置应用。静态嵌入默认不读取该环境变量。与现有禁用功能冲突的设置明确拒绝；兼容设置应承接，而不是因为未列入早期选项表就永久丢弃。业务 argv 始终保持业务参数，不作为 VM flags 消费。

C options 均包含 size/version，初始化后缺省为嵌入语义。公共结构变更须升级 ABI，并明确旧尺寸可接受范围、未知字段/枚举如何拒绝、输入字符串/数组何时复制与释放；不能只添加字段而继续按旧 ABI 解释。入口需求/产物权限先校验，host 配置只能收紧，不能把一个未许可进程退出的嵌入产物任意升级为能退出进程。

共同诊断继续复用 `DmEvent.message/stack_trace`，扩展内部回复协议；不把 stderr 输出当成库调用的唯一错误出口。

## exe 专属代码的切割边界

以下模块可整体移除或替换，而不修改共同 runtime 的实现：

- Dart main 的发现、调用和启动确认代码。
- C main、argv/环境解析、可执行文件路径及退出码映射。
- standalone 内部最终清理入口及其进程级 IO/信号收尾编排。
- 可执行文件的最终链接、符号处理和签名 emitter。

进程 VM 初始化、会话生命周期、错误事件、子 isolate 管理和必要的底层清理原语仍由共同 core 提供。调用这些原语的“独立程序要结束了”流程位于可选模块；session close 不等于全局 VM shutdown。

源文件组织按上述职责拆开，保持同一套 runtime 核心。无需让用户另外链接多份业务/runtime 静态库，也不增加产品平台 wrapper。编译 API 选用的 emitter 决定是否将 standalone host/支持代码链接到最终产物；ArchiveEmitter 不纳入这些对象，不能只依靠最终 dead strip 才消除 exe 行为。

## 直接使用 API

不经过 CLI 解析即可构建标准 main 可执行程序：

```dart
import 'package:dm/build.dart';

final result = await build(
  BuildRequest(
    inputFile: 'app.dart', // 源文件或已链接 Kernel，不要求 pubspec
    outputName: 'app',
    outputDirectory: 'build/app',
    runtimeMode: RuntimeMode.release,
    defines: {'APP_ENV': 'production'},
    depfile: 'build/app/app.d',
  ),
  behavior: MainBehavior(),
  emitter: ExecutableEmitter(),
);
print(result.artifacts.single.path);
```

API 使用者可实现与 `dart compile exe` 相同的 main/事件循环/退出行为，不能只有 dmr CLI 能做。上例生成独立宿主、执行标准 main 启动，不等待无活动端口的 Future，按根端口存活，传递 argv、script/可执行身份、错误与退出码并最终清理 VM。调用方也可组合 `MainBehavior + ArchiveEmitter`，从 C API 自行调度 main；或提供 `ExecutableEmitter(hostSource: ...)` 替换宿主源码。自定义 emitter 可使用 `BuildContext.native` 的工具链、Resources 和 Runner，仍复用同一套 CFE/AOT 编译过程。

`BuildRequest.obfuscate` 未指定时按 runtime 档位决定：Release 为 `true`，Profile 为 `false`；显式传入布尔值可覆盖。此规则同时适用于 exe 和 c-archive，CLI 用 `-obfuscate` / `-no-obfuscate` 覆盖。启用混淆时默认将 Dart DWARF 和映射保存到输出目录的 `symbols/dart/`。

API 的 `BuildRequest` 还提供 `packages`、`experiments`、`verbosity`、`recordedUses`、混淆/debug info，以及三组已拆分参数数组。`inputFile` 不指定时使用工程解析。`BuildArtifact` 返回实际文件路径、manifest 路径和原生符号哈希。`buildMode` 为 CLI/默认编译器选择产物提供缺省值；显式 emitter 决定实际产物、验证规则及最终链接权限；不兼容组合在编译前拒绝。

C 宿主可从 `dm_runtime_options_init()` 配置进程 VM，通过 `dm_session_context_init()` 传入启动字符串列表和 URI，通过 `dm_session_behavior_standalone()` 或 `dm_session_behavior_embedded()` 选择策略。独立宿主的全部执行与清理只调用公共头文件；无需访问 Dart 私有 API。`dm_runtime_shutdown()` 是 CLOSED 后的不可逆可选步骤，不改变普通 session close 后可重开的约定。

`DmServiceOptions` 配置地址、端口、认证、origin 检查、service-info 文件和 deterministic 服务行为；网络与微任务 profiling 由 runtime flags 配置。Release 不支持 Profile 服务。C API 不隐式读取环境；默认独立宿主解析逗号分隔的 `DART_VM_OPTIONS` 后调用这些同一接口。

Dart 的 Platform.script 只识别 file/package/dart/data/http/https 等标准方案。默认嵌入 URI 为 `data:application/vnd.dm,embedded`，不再使用会被解释为本地文件的 static URI。字符串/参数数组在 configure/open 返回前复制。结构尺寸、ABI、flags 严格检查，未知配置报错。

## 验证

`dm/test/verify_build_api.dart` 不经过 dmr 参数解析，覆盖双档 main、转导出与合法参数、子 isolate、未完成 Future、Timer、错误/argv/移动路径、真实 VM Service、源文件移除后的 Kernel、main 静态库及仅使用公共 C API 的独立宿主。`verify_build.dart` 验证 CLI 参数、双档条件编译、错误输出和真实 DWARF 地址还原。二者均进入默认 tools 组；多平台 C 宿主测试覆盖嵌入调用、全局异常、重开、子 isolate 和最终关闭。

官方 CLI 的输出命名、analytics、完整 dartdev 命令集不是本 API 的运行语义。平台、断言、assets、mirrors、动态加载等边界仅描述本 dm 专属 API 当前能力，不作为原版 CLI 的豁免；原工具适配中的策略扩散见问题列表。


独立可执行文件可用 `ExecutableEmitter(outputFile: '/path/to/app')` 指定精确输出文件；`BuildRequest.debugInfoFile` 与 `obfuscationMapFile` 指定单独符号/映射文件。原有 `debugInfo` 仍为目录，两种 debug 路径选一。`reportProgress: false` 允许命令适配层使用自己的输出格式，`verbose` 的阶段日志仍可启用。

公共 C API 的 `DmRuntimeOptions` 拷贝证书、namespace、身份/参数、退出动作和 IO 配置；不隐式读取环境变量。需要原版 runtime 选项解析时调用 `dm_runtime_configure_arguments`；`DM_HELP_REQUESTED/DM_VERSION_REQUESTED` 表示宿主应处理的工具动作，不会初始化 VM 或退出宿主。`dm_runtime_version` 可在 VM 初始化前调用。默认 standalone.c 仅使用这些公开接口。
