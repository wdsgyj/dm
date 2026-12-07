# dm 启动初始化审查

日期：2026-12-07。状态：原始审查和复现完成，用户随后授权修复初始化并核对退出。修复说明见下节；“范围与基线”及之后的复现描述保留原始审查时的状态。

原始审查确认三处遗漏：ICU 数据注册、平台信号初始化、VM 文件回调，另有进程身份信息的并发写入与失败回滚风险。`dart:io`、微任务、计时器和同程序子 isolate 的基本初始化已经接入，没有发现需要照搬整套 Flutter 初始化的理由。

## 修复记录

| 项目 | 修复 |
| --- | --- |
| INIT-01 | 正常准备/复用路径均校验并嵌入 DM 固定的 ICU 数据；首次 VM 启动前注册；不新增离线依赖副本 |
| INIT-02 | VM/IO 启动前忽略默认 SIGPIPE，保留宿主自定义 handler，阻塞启动线程 SIGTTOU；不安装 crash handler |
| INIT-03 | 注册上游 open/read/write/close 四个 VM 文件回调 |
| W01 | 进程身份/argv 迁到进程级初始化；默认路径通过不依赖 Dart scope 的 API 解析，不再由子 isolate 重写 |
| W02 | 跟踪 VM/IO 成功阶段，VM 后置注册失败先 cleanup VM 再清 IO；回滚后重复清理不再读取已销毁的 Process 锁 |
| EXIT-01 | 显式 shutdown 取消超时任务、排空回调并 join dm 线程；普通会话 close 继续允许同程序重新打开 |
| EXIT-02 | 未启动 VM 也遵守 shutdown 终态；阻止从回调线程自 join，重复调用返回首次结果 |

完整阶段、信号所有权、CLOSED 与 shutdown 的区别、上游 IO 清理内容见 [初始化与退出流程](DM-RUNTIME-INITIALIZATION.md)。上游 `CleanupDartIo()` 已处理事件循环、子进程退出监视、SSL、Process 和 IOService；无需重做 Flutter 私有资源的清理。未加入完整 Dart API 导出机制，Flutter Engine 不调用 dm 自定义宿主。

验证：五平台 Release/Profile 共 10 份 runtime 初始化层交叉编译通过，macOS arm64 44 项行为/失败注入/会话生命周期检查全部通过；源码完整性随移动测试补齐后为 278 项、Dart analyze 和 23 项续跑回归（1 项可选真实构建跳过）通过。随后已完成 Android 16 arm64 与 iOS 27.0 arm64 模拟器的 Release/Profile 运行复验，四组均通过（独立/嵌入宿主及应用沙箱、Profile 失败回滚与线程退出）；未完整重跑缓存复用打包。

候选构建/测试证据：`dm-offline/build/logs/runtime-initialization-prepare.log`、`dm-offline/build/tests/runtime-initialization-fixes/verification.json`。新增专项已接入默认 tools；移动端运行证据在 `dm-offline/build/tests/runtime-initialization-mobile/verification.json`，182 个构建/部署/运行步骤全部成功；详见流程文档的模拟器复验节。没有构建新 VM、没有改写既有 dist。

## 范围与基线

- Dart 3.14.2：`00891b1a251ec6b56a9819c6e2fedad7a9de5372`。
- Flutter 3.44.9：`6b182d2c7585eba26d4edce0f97630effd256c33`，使用当前 FM 已适配的 Engine 源码。下文涉及的启动职责同时核对了锁定 Dart 的官方 standalone 实现。
- 实测使用现有 `dm-offline/dist/2026-12-04_18-09-26-322/dart-sdk`；没有重建 SDK、VM 或 Flutter Engine。
- 主要对象是调用 `dm_session_*` 的 dm 自定义宿主路径，包括 `standalone.c` 和纯 C 嵌入宿主。当前 `dm dart compile exe` 的默认 `ExecutableEmitter` 也使用这个宿主，不能因为命令名是原版工具，就认为它与这些问题无关。
- 原版 JIT / `dartaotruntime` 的原生入口具有各自的初始化路径。Flutter 使用自己的宿主路径，并不调用 dm 的 `Session::Start`。本次发现不能直接扩大为这几条路径都存在相同缺陷。
- 直接静态链接 `Dart_*`、自行创建 VM 的第三方宿主，其初始化仍由宿主负责；本报告不是所有 Dart API 的可用性承诺，也不实施此前暂缓的 API 暴露设计。

对照源码根目录缩写：

```text
E = fm-offline/build/workspace/flutter/engine/src/flutter
D = E/third_party/dart
A = dm-offline/dm/native/runtime/core/src/dart_adapter.cc
R = dm-offline/dm/native/runtime/core/src/dm_runtime.cc
```

`E`、`D` 是本次检查的还原目录，不是新增的 dm 构建依赖。后续修复只应使用 dm 已锁定的离线物料。

## 启动与退出职责对照

| 阶段 | Flutter / 官方 Dart | dm 当前实现 | 结论 |
|---|---|---|---|
| 平台进程设置 | `Platform::Initialize`，Flutter 不安装 Dart crash handler | 自定义宿主和 adapter 均未调用 | INIT-02 |
| ICU 数据 | Flutter Shell 初始化 ICU；standalone 调用 `SetupICU` | 没有数据注册；当前 runtime archive 也没有 `kIcuData` 定义 | INIT-01 |
| IO 子系统 | `BootstrapDartIo`：时钟、Process、SSL、EventHandler | 经 `embedder::InitOnce` 调用相同实现，另保存初始工作目录 | 已有 |
| 固定进程配置 | executable、argv、证书、VM flags 在相应启动阶段设置 | 证书/IO/flags 已有；executable/argv 推迟到每个 isolate 的设置函数 | W01 |
| VM 创建参数 | 版本、生命周期、文件、熵源等回调 | 版本/生命周期/熵源已有；文件回调全空 | INIT-03 |
| 快照与 root library | 从匹配快照创建 group；AOT 快照包含 root library | `CreateRoot` 使用业务 data/text，随后通过 `Dart_RootLibrary` 启动 | 已有；不需要重新加载 root library |
| Native Assets / FFI | group 创建后、执行 Dart 之前注册 resolver | `CreateRoot` 成功后立即注册，按 group 保存相对资产基址 | 已有；不等于支持所有构建 hooks |
| 标准库 resolver / hooks | IO、core、async、isolate 等按宿主安装 | 调用上游 `DartUtils::SetupCoreLibraries` | 已有，见后文 |
| script / package 上下文 | 官方 Loader 或 Flutter IO 设置 | package config、`_Init`、script URI、工作目录和退出权限 | 已有；宿主可选不同策略 |
| root 消息与微任务 | Flutter task runner + tonic；standalone run loop | notify callback + executor pump + `_runPendingImmediateCallback` | 已有；具体实现无需与 Flutter 相同 |
| main 入口 | 各宿主调用自己的 trampoline | 经 `dart:isolate._startMainIsolate`；路由模式走 `dmBootstrap` | 已有；root 在 bootstrap 后标 runnable，未复现因此失效 |
| 同程序子 isolate | 初始化回调、VM scheduler、清理回调 | `InitializeChild` 复用标准库设置；登记、终止并等待子 isolate 清理 | 正常 spawn 路径已有；VM 会补 runnable |
| VM Service | 依构建档位和配置启用 | Profile 可选，Release 拒绝；stream / embedder info 已有 | 按 dm 产品边界，不应强开 |
| session 关闭 | 宿主关闭业务 isolate / group | 关闭 root、kill 子 isolate、等 cleanup；VM 留在进程内供同程序 reopen | 有意的生命周期策略 |
| 进程最终退出 | VM cleanup 后再 IO cleanup | `dm_runtime_shutdown` → `Dart_Cleanup` → `embedder::Cleanup` | 正常路径已有；异常回滚见 W02 |

`embedder::InitOnce` 名字容易让人误以为它完成了全部宿主初始化。当前 `D/runtime/bin/dart_embedder_api_impl.cc:38` 实际只保存初始工作目录、调用 `BootstrapDartIo`；它没有调用 `Platform::Initialize`，也没有设置 ICU 或填充 `Dart_InitializeParams`。

## 已复现的问题

### INIT-01 / P1：没有准备并注册 ICU 数据

证据：Flutter `E/shell/common/shell.cc:137` 初始化 ICU；官方 Dart `D/runtime/bin/main_impl.cc:1254` 调用 `SetupICU`，其实现位于 `D/runtime/bin/icu.cc:22`，在 `DART_EMBED_ICU_DATA` 下把 `kIcuData` 注册给 `udata_setCommonData`。dm 使用的 `runtime/engine:dart_engine_aot_static` 目标没有纳入 standalone 的 `icu.cc` / `icudtl_cc` 初始化组合，`A` 也没有另行处理。

当前 Profile archive 的符号检查可见 `udata_setCommonData_78`，没有 `SetupICU` 或 `kIcuData` 定义。存在 ICU 代码不代表数据已经可用。

用运行参数传入正则文本，确保正则在目标进程中动态创建：

```dart
final regexp = RegExp(args[0], unicode: true);
print(regexp.hasMatch(args[1]));
// 参数：\p{Emoji}  和  😀
```

dm Profile 和 Release 都发生 `FormatException: Invalid property name`，退出 255；同版本原版 JIT 返回 `true`。控制实验不改 VM/runtime，通过探针 C 函数调用现有的 `udata_setCommonData_78` 注册固定 ICU 数据后，两档 dm 程序均返回 `true`，ICU error 为 0。中文 Letter、Greek Script、Number 属性的探针原先就能通过，因此仅测试普通 Unicode 或 ASCII 会漏掉这个问题。

控制实验使用 `E/third_party/icu/flutter/icudtl.dat`，SHA-256：

```text
325a86063d26334c2eabe1743cea073b612540fbf3d8fc2ef0b5708e3763a8c7
```

该 ICU 目录按 FM 物料清单来自 dm 的 `required/sources/third_party_icu.tar.gz`，不是 Flutter 原版的另一套 ICU。这里只读取现成还原文件验证因果，正式 dm 修复必须从自己的锁定物料生成/打包数据，不能依赖 FM workspace，更不能依赖参考工程。

建议：在首次执行依赖 ICU 的 Dart 代码前完成进程级数据注册，明确数据存储和生命周期。独立静态宿主不能依赖机器上的 ICU 数据目录或偶然由其他组件先初始化。Flutter 已有自己的 ICU 初始化，仍由 Flutter 宿主负责；不要因此在 Engine 中再启动 dm 宿主或引入另一份 VM。

建议回归：动态 Emoji 属性、普通 Unicode 属性、独立 exe、纯 C 静态宿主、Profile/Release，以及相关移动端；故意不注册数据的对照应能复现旧失败。

### INIT-02 / P1：遗漏平台信号初始化

证据：`E/runtime/dart_vm.cc:299` 调用 `Platform::Initialize(false)`；官方 standalone 在 `D/runtime/bin/main_impl.cc:1246` 调用它。macOS/Linux 的实现会忽略 `SIGPIPE` 并屏蔽调用线程的 `SIGTTOU`，避免写已关闭管道终止进程、后台终端操作挂起进程。dm 的自定义初始化路径没有这些设置。

macOS 探针在子进程以默认信号状态启动后，读取到 dm 的 `SIGPIPE=SIG_DFL`，原版 JIT 为 `SIG_IGN`。关闭 stdout 管道的读端，再执行 `stdout.writeln` / `await stdout.flush`：

- dm 自定义宿主被 `SIGPIPE` 终止，Python 记录 `returncode=-13`，Dart 的 try/catch 没有机会处理。
- 原版 JIT 捕获 `FileSystemException` 并正常结束；独立的锁定官方 AOT driver 在相同关闭管道场景正常结束。
- 既有纯 C 嵌入宿主和 `dm dart compile exe` 生成的程序同样可复现 `-13`。

控制实验在启动前仅将 SIGPIPE 设为忽略，同一套 Profile/Release 探针均改为捕获 `FileSystemException`、返回 0，进一步确认因果。这不是正式 runtime 修复。

建议：独立宿主补齐平台初始化；嵌入宿主需要明确进程信号的所有权和既有自定义 handler 的处理策略，不能不加说明地覆盖宿主信号。应在 IO/VM 工作线程创建前处理需要继承的线程信号 mask。无需照搬官方 standalone 的 crash handler，Flutter 本身就传 `false`。

本轮实际验证了 macOS 的 SIGPIPE；其他目标以及后台终端 SIGTTOU 尚未做运行验证，不能把源码推断写成全平台通过。

### INIT-03 / P2：没有注册 VM 文件回调

证据：`A:354` 的零初始化参数只填了版本、熵源和生命周期回调，`file_open/read/write/close` 保持 NULL。Flutter 在 `E/runtime/dart_vm.cc:461` 注册四项，官方 standalone 在 `D/runtime/bin/main_impl.cc:1497` 左右也注册四项。

这套回调供 VM 本身写 timeline、读取某些诊断资源等使用，和 `dart:io` 的文件 native resolver 不同。普通 `File.readAsString` 通过，不能证明 VM 文件回调已配置。

当前 Profile 自定义程序接受以下选项并返回 0，但打印缺回调警告，没有生成文件：

```text
DART_VM_OPTIONS=--timeline-recorder=file:<输出路径>,--timeline-streams=Dart,VM,Isolate
Warning: failed to initialize file timeline recorder ...: Could not access file callbacks.
```

`--timeline-dir=<目录>` 也出现 `warning: Could not access file callbacks.`。独立官方 AOT driver 使用 file recorder 能写出 JSON。不同构建档位的 recorder 支持范围不同，不能要求 Release 的 endless recorder 与 Profile 相同；本问题是已支持的回调没有注册。

建议：在 `Dart_Initialize` 前注册锁定上游的四个文件实现，沿用其分配/关闭约定。回归检查实际文件内容和关闭刷新，而非仅检查退出码。另需核对 `D/runtime/vm/log.cc:46` 等未判空就调用文件回调的诊断路径；此轮没有通过崩溃注入验证这些分支。

## 需要继续 review 的风险

### W01：进程身份配置在子 isolate 初始化中重复写入

`A:379` 的 `SetupCoreLibraries` 同时设置进程级 executable、resolved executable、argv。`InitializeChild` 也调用它，而公开头文件明确子 isolate 初始化回调可能运行在不同线程。

当 `executable_name` 非空时，每个子 isolate 都调用 `Platform::SetExecutableName`；`D/runtime/bin/platform.h:71` 是普通全局指针赋值，没有原子操作或锁。多个 spawn / root 读取进程名时存在 C++ 数据竞争，即使写入的是同一个地址。argv 在 root 后通常已经填好，不能把它误报为每次 spawn 都重新构造 vector；resolved executable 的 setter 则使用原子 compare-exchange。

建议将固定进程身份的写入移到一次性初始化阶段，每个 isolate 只设置自己的 script、package 和标准库状态。这也能明确 resolved executable 覆盖值与默认路径解析的顺序。

32 个并行 `Isolate.run` 返回预期总和 528；这是功能探针通过，不是竞争排除证据。本轮没有重编 TSan runtime，故不宣称已通过 sanitizer 复现。

### W02：VM 成功后、adapter 成功前的失败回滚不完整

非 Product 下 `A:373` 的 `Dart_SetServiceStreamCallbacks` 若返回错误，adapter 直接返回 false，没有执行 `Dart_Cleanup` 和 IO cleanup。外层 `R:147` 因此不会设置 `vm_initialized`，而 `R:598` 的最终 shutdown 又会跳过清理。

当前上游只在重复/不匹配的回调注册时返回这类错误；受控的首次启动正常不会触发。因此列为源码确认的防御性缺口，不计入三个已复现问题。建议用明确阶段状态回滚已完成步骤，并增加失败注入验证；不能在 VM 仍活着时先销毁 IO 子系统。

## 已核对、暂不列为遗漏的差异

- **标准库初始化并未整体缺失。** `A:399` 调用 `D/runtime/bin/dartutils.cc:556` 的 `SetupCoreLibraries`，后者安装 builtin/CLI/IO resolver，执行 finalize，并设置 print、工作目录、`Uri.base`、async schedule-immediate closure、isolate `_setupHooks`。Flutter 的 `DartIO` / `DartRuntimeHooks` 使用另一种宿主实现，不要求 dm 也调用 `dart:ui`。
- **普通子 isolate 不必由 dm 手动标 runnable。** `D/runtime/lib/isolate.cc:1210` 的 `EnsureIsRunnable` 会补齐；`RunLightweight` 对初始化失败有 VM 侧 shutdown。公开回调注释存在与该实现不一致的描述，不能据此贸然在 dm 回调内再 shutdown。另一个 `Isolate_create_` 内部调用点的失败处理不同，本轮没有验证其对公开 Dart API 的可达性，不将结论推广到它。
- **group 创建失败后删除 dm group handle 不是已证实的 double free。** 当前 VM 的 `initial_spawn_successful` 门控确保首次 group 创建失败不回调 embedder group cleanup，dm 负责回收这个失败对象。
- **普通 deferred import 不等于分片 AOT 加载。** 单 AOT 程序的 deferred import 实测成功；dm 专属构建拒绝受管理的多 loading-unit 配置，因此不能仅因 Flutter 设置了 deferred-load handler 就判定 dm 普通启动失败。以后若开放分片，需要补 loader、数据生命周期和失败契约。
- **root runnable 的设置时机有差异。** dm 在 bootstrap/main trampoline 和首次微任务处理后再设 runnable；Flutter 更早设置。本轮计时器、spawn、并行 spawn、deferred 等探针通过，未确认这构成当前缺陷；仍建议后续故障注入覆盖启动中途 close/spawn。
- **线程回调不是必填的 TLS 初始化函数。** Flutter 当前 `ThreadExitCallback` 本身为空，不能仅因 dm 参数为 NULL 就判定遗漏 VM 线程清理。
- **Flutter UI、窗口、资源管理、图形库、HTTP 策略钩子、task runner、平台 isolate pinning，以及 idle/low-memory 通知都有宿主职责。** 不应全部复制到 dm。dm 已有自己的执行线程检查；是否增加 VM idle/内存压力接口应单独作为能力设计。
- **JIT/kernel service、断言、热重载和额外 AOT 程序加载不属于补初始化。** 本次不改变 dm 业务 runtime 的档位与边界，也不把其限制传播到原版工具。

## 实测证据与复验

本轮证据保存在 `dm-offline/build/tests/runtime-initialization-audit/`，该目录按既有规则不入 Git：

| 文件 | 内容 |
|---|---|
| `existing-host-probes.json` | 既有自定义 main/纯 C/Profile 宿主：Timer、Isolate.run、文件、进程、socket、watch、信号监听通过；关闭管道复现 SIGPIPE。这里标为 dm-compile-exe 的程序是 dm 自定义宿主，不是官方参考 |
| `official-driver-probes.json` | 独立锁定官方 AOT driver 与 SDK 原版 runtime 入口的关闭管道对照 |
| `current-sdk-probes.json` | 用当前 SDK 新编的小型 Profile 程序与原版 JIT 对照；signal-state、flush、deferred、spawn、并行 spawn、timeline |
| `icu-and-driver-probes.json` | 四组动态 Unicode 属性正则对照；官方 AOT file recorder 实际生成 JSON |
| `icu-controlled-probe.json` | 同一个 dm Profile 二进制在 ICU 数据注册前失败、注册后成功，含二进制/数据 SHA-256 |
| `release-probes.json` | 当前 SDK 新编 Release：ICU 和 SIGPIPE 同样失败；注册 ICU 后恢复；deferred 和并行 spawn 通过 |
| `signal-controlled-probes.json` | Profile/Release 在宿主预先忽略 SIGPIPE 后，关闭管道都能被 Dart catch |
| `project/`、`icu_probe.c` | 小型复现源码；C shim 只把探针调用转到已链接的 ICU 函数，不修改 runtime |

探针构建直接调用现有 SDK：

```sh
<dm-sdk>/bin/dmr build \
  -C dm-offline/build/tests/runtime-initialization-audit/project \
  -o dm-offline/build/tests/runtime-initialization-audit/profile \
  -mode profile -no-obfuscate \
  -native-library dm-offline/build/tests/runtime-initialization-audit/libicu_probe.a \
  -export-symbol dm_audit_set_icu_data
```

普通 `unicode-regex` 模式不调用 shim，复现缺数据；`unicode-regex-with-data <icudtl.dat> <pattern> <text>` 才主动注册数据。探针内分配的数据保持到进程退出，不能将这个临时加载方案直接当作正式宿主架构。

SDK/Engine 未重建，网络物料未下载，正式 runtime 源码和交付物未修改。只编译了审查用小程序；探针的 dSYM 和大体积分析中间文件在验证后清理，保留小程序、源码、清单及日志。本轮不能替代 Android、iOS 真机和模拟器的运行验收。后续修复应先处理 INIT-01/02，再补 INIT-03，并把 W01 的进程配置迁移一并 review；W02 用失败注入覆盖。
