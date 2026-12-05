# 原版工具封装兼容性审计

最新复核：[原工具新约定](ORIGINAL-TOOL-CONTRACT.md)已确认；按新约定维护的[问题列表](ORIGINAL-TOOL-ISSUES.md)优先于本文初次分类。本文保留原始证据，F 编号可用于追踪；P01 已拆分，不能再视为原工具的产品豁免。

2026-12-04 进展：R01、R02、R03、R04、R05、R06、R07、R08、R09 已按单独授权修复维护源码并通过各自回归，尚未发布修复版 SDK。R03 已恢复原版 AOT/build cli 的 `--enable-asserts`，使用现有 Product runtime，不改变 dm 专属构建/API 的断言限制；验证范围与证据见问题列表 R03。R04 已恢复各原版命令的 hooks/资产管线及 runtime 加载回调，新增专项 53 项通过，dm 专属限制保留；R05 已补齐 gen_kernel batch 入口和逐项名字表重置，专项 30 项及编译/管线回归通过。R06 已修复底层 dart2wasm 的 platform 默认值注入，专项 53 项（含 11 个 Wasm 产物的 Node 执行）及 compile 68 项通过，标准 compile wasm 的显式 platform 与互斥语义保持上游规则。R07 已恢复服务 snapshot 前置 VM 参数的分派及实际应用，专项 87 项、真实服务 38 项、编译/前端回归通过。R08 已恢复 Wasm 入口日志/诊断与显式优化器执行，专项 52 项及 R06/编译回归通过。R09 已恢复原 compile parser/帮助、kernel 命令流程、校验/成功信息与 JIT 训练后 depfile，详见 F07 和问题列表 R09。R10 复核确认 R04 已直接保留根包到 hooks builder，本轮补齐 bin/lib、dev 依赖及包外/多根包真实资产测试，没有新增运行时行为修改。下文结论保留为初次审计基线。

日期：2026-12-03。约束：`dm <原工具> <原参数>...` 应维持锁定上游工具的使用方法；`dmr` / `dm run` 是独立的定制命令空间。

结论：当前实现不满足完整的原工具兼容承诺。问题既包括显式参数被覆盖、有效选项被拒绝，也包括批处理入口遗漏、SDK snapshot 分派位置受限和输出行为变化。并非每个入口都有同样问题：原生 gen_snapshot、wasm-opt 和普通用户 AOT snapshot 的 dartaotruntime 路径没有发现同类参数覆盖。

本次完成入口与参数处理路径的源码审查、74 次离线进程探针；没有修改工具实现、重建 dm 或改写已发布 SDK。修复仍遵循用户此前要求：实际代码/行为修改先一起 review。

## 基线与证据

- SDK：`dm-offline/dist/2026-12-03_21-59-27-991/dart-sdk`，Dart 3.14.2，revision `00891b1a251ec6b56a9819c6e2fedad7a9de5372`。
- `bin/dm` SHA-256：`348f53e9a11a01c9df58f7d6da3f15216d13e06624b6622d47916ac2ffe310e7`。
- 对照源码：FM 已还原的同版本 Dart 源码 `fm-offline/build/workspace/flutter/engine/src/flutter/third_party/dart/`；涉及 dm patch 的文件同时检查 patch。对照编译器 parser、gen_kernel batch 和 dart2wasm main 的路径未被这些 patch 替换。
- 探针记录：[results.json](../dm-offline/build/tests/original-cli-audit/results.json)，每项包含完整命令、退出码、stdout/stderr 文件、耗时与超时状态。74 项均未超时；其中包含故意失败的用法，不能解读为 74 项兼容性测试通过。
- 使用隔离 HOME / PUB_CACHE / DART_DATA_HOME / TMPDIR，并通过 `sandbox-exec` 禁止网络。没有下载、安装或更改用户全局配置。
- 同版本源码对照通过 dm 的 JIT 执行，只证明被调用源码入口/parser 的差异；没有独立原版 SDK 二进制，不据此声称全部 VM 行为已与原版逐项比较。
- 本次删除探针生成的约 8.2 MiB Kernel，保留约 416 KiB 文本证据；build 下证据允许后续清理，本文保留关键复现和结论。

## 已发现的问题

| 编号 | 问题 | 证据强度 | 影响 |
| --- | --- | --- | --- |
| F01 | frontend 强制追加 platform、mirrors、product；resident 还覆盖 sdk-root | 源码 + 已有 Flutter 复现 | 当前 Flutter 编译阻塞 |
| F02 | 原版 compile 入口套用 dmr 的额外参数/define 禁令 | 源码 + 发布 SDK 复现 | 原版 escape hatch 不再透传 |
| F03 | gen_kernel 遗漏上游 `--batch` 入口 | 发布 SDK / 同版源码对照 | 批处理协议无法使用 |
| F04 | dart2wasm 无条件补 platform，排斥显式 libraries-spec | 发布 SDK / 同版 parser 对照 | 有效调用退出 64 |
| F05 | SDK 服务 snapshot 分派不支持前置 VM flags | 源码 + 发布 SDK 复现 | 标准运行器把 shell dispatcher 当动态库加载 |
| F06 | dart2wasm 绕过上游 main 的日志/诊断策略；wasm-opt 选项失效 | 日志有进程对照；optimizer 为静态确认 | stdout/stderr 和显式工具选择不透明 |
| F07 | dart compile 手写适配遗漏上游记录用途校验等逻辑 | 静态确认，未做全部产物对照 | 不能等同于原版命令实现 |
| F08 | 顶层 VM/前端参数分流 | R13 已对照锁定原 C++ driver 并修复；见下文 | 按原归属，不额外移入叶子编译器 |
| P01（已拆分） | 旧产品限制传播到原工具命名空间 | 见新列表 R03/R04/R11/R12 | 区分策略扩散与真实底层能力缺口，不再统一豁免 |

### F01：frontend-server（维护源码已修复，发布 SDK 仍为旧版）

位置：[dartdev_tools.dart](../dm-offline/dm/lib/src/dartdev_tools.dart:99)。初次审计时在用户参数后追加：

```text
--platform=<dm>/platform/vm_platform_product.dill
--no-support-mirrors
-Ddart.vm.product=true
```

Resident 回调还在用户参数后追加 `--sdk-root=<dm dart-sdk>/`。这不是单纯提供 SDK 默认路径：后出现的值替换显式值，Flutter 的 patched platform 因此失效。产品配置也不应作为无条件覆盖原版入口的理由。

最新 SDK 的标准 `bin/dartaotruntime bin/snapshots/frontend_server_aot.dart.snapshot ...` 已在 Flutter 最小程序上退出 1，无 Kernel/APK；同版本前端源码保留 Flutter platform 可编译成功。具体参数与复现见 [REVIEW-002](../fm-offline/docs/REVIEW-002.md) 和 [result.json](../fm-offline/build/tests/android-emulator/result.json)。首次编译与 resident 两条路径均须修复，不能只处理 `--platform=` 一种拼写。

2026-12-04：R01 已按授权修复，改为只补缺省 SDK 定位；resident 不再改写最终编译选项，新增默认回归与旧策略缓存失效验证。完整记录见[问题列表](ORIGINAL-TOOL-ISSUES.md#r01-修复2026-12-04)。旧 SDK 的上述复现保留为修复前证据，新工具尚未发布。

### F02：原版 compile 混入定制构建限制

位置：[compile_snapshots.dart](../dm-offline/dm/lib/src/compile_snapshots.dart:93)、[compile_exe.dart](../dm-offline/dm/lib/src/compile_exe.dart:191)、[build_options.dart](../dm-offline/dm/lib/src/build_options.dart:123)。

上游 `dart compile kernel --extra-gen-kernel-options` 将额外选项交给 gen_kernel；dm 先调用 `validateKernelFlags`，禁止 platform、packages、target、support-mirrors、enable-asserts、from-dill、filesystem-root/scheme、embed-sources 等，并拒绝所有 `dart.vm.*` defines。Snapshot validator 又拒绝 strip、dwarf_stack_traces、snapshot 类型等一批选项。exe 经公共 BuildRequest、aot-snapshot 经适配器，两条路线都受到这些限制。

发布 SDK 实际结果：

```text
dm dart compile kernel --extra-gen-kernel-options=--support-mirrors -o out.dill main.dart
# exit 254: -kflags: support-mirrors is managed by dmr build; use its build options.

dm dart compile kernel -Ddart.vm.product=false -o out.dill main.dart
# exit 254: -kflags: dart.vm.* definitions are managed by dmr build.
```

这两项失败发生在 dm 的 validator，不能归因于上游 parser。`dmr` 可以维护自身的 flags 安全边界，原工具入口不能直接继承这些禁令并继续宣称原参数透传。具体额外参数在上游最终是否成功仍由原工具和输入决定，并非承诺任意冲突参数都应编译成功。

### F03：gen_kernel batch 漏封装

位置：[frontend.dart](../dm-offline/dm/lib/src/frontend.dart:8) 只封装 `createCompilerArgParser` 与 `runCompiler`；上游 `pkg/vm/bin/gen_kernel.dart:31` 在 parser 之前专门处理末尾 `--batch`，使用 stdin 协议，并重置批次全局命名状态。

同样输入空行：

```text
dm gen_kernel --batch
# exit 1: Could not find an option named "--batch".

# 通过 dm dart + 锁定 package_config 执行同版本 pkg/vm/bin/gen_kernel.dart --batch
# exit 0: >>> BATCH START / >>> BATCH END (0)/0 ...
```

因此“调用同一个 parser”并不等于完整包装原工具 main。帮助文本也被改为 dm 用法；无效选项通过顶层 catch 输出 `dm: ...`，错误外观并非上游原样。

### F04：dart2wasm 的 libraries-spec 被默认 platform 排斥

位置：[web_compilers.dart](../dm-offline/dm/lib/src/web_compilers.dart:40)。无条件在参数前补入 `--platform=<内置 dart2wasm_platform.dill>`。上游 parser 要求 libraries-spec 与 platform **二选一**，并非“后面值覆盖前面值”就能处理。

```text
dm dart2wasm --libraries-spec=<sdk>/lib/libraries.json main.dart out.wasm
# exit 64: Either --libraries-spec or --platform has to be supplied.
```

同版本原 parser 对仅传 libraries-spec 的调用退出 0，得到 librariesSpecPath 非空、platformPath 为空。此处编译前就失败，与 SDK library 内容无关。补充复核：上游 `dart compile wasm` 本身会先选择普通/standalone platform，故 `-E--libraries-spec=...` 的互斥错误符合上游，不能作为 R06 缺陷正例。R06 修复底层 `dm dart2wasm` 无显式选择时的 SDK 默认值注入；R08 的日志/dry-run/优化器选择另行 review。

### F05：标准服务 snapshot 对 VM flags 的兼容不完整（R07 维护源码已修复）

位置：[tool_wrappers.dart](../dm-offline/dm/lib/src/tool_wrappers.dart:56)、[host.dart](../dm-offline/dm/lib/src/host.dart:57)、[dart_cli.dart](../dm-offline/dm/lib/src/dart_cli.dart:85)。

Shell 只检查 `$1`，C host 只检查 `argv[2]` 是否为 SDK 服务路径。标准的 `dartaotruntime [VM flags] snapshot [服务参数]` 在加 VM flag 后绕过分派：

```text
<SDK>/bin/dartaotruntime --old_gen_heap_size=128 <SDK>/bin/snapshots/frontend_server_aot.dart.snapshot --help
# exit 255: dlopen(...frontend_server_aot.dart.snapshot...): 加载失败
```

`dm dartaotruntime` 直接入口结果相同。不带 VM flag 时能进入 frontend parser；本例 frontend 本身不接受 `--help`，退出 1，因此该基准仅用于确认分派路径，不能把它误报为 frontend 帮助回归。

换成 `dm dart --old_gen_heap_size=128 <snapshot> ...` 则能分派，但 `runDartCli` 返回 `runInternalTool` 时丢掉已收集的 vmArgs。识别服务后仍需明确落实前置 VM 参数，不能默默忽略。普通用户真实 AOT snapshot 继续进入原生 dartaotruntime，不属于这个 shell 兼容问题。

2026-12-04：R07 改为完整转发 runner 参数，由已链接原版 AOT CLI 完成 VM 初始化/关闭，新增可选静态快照回调仅映射规范 SDK 服务。Dart 已启动的入口通过 execv 替换为同一 dm 进程，再执行原 runner，保留 PID/stdio/环境和 dart CLI 错误边界；普通 AOT 加载流程保留。不增加 VM 副本，目标 runtime 与公开 C API 不变；源码构建和 --reuse-native 均重建该 driver。详见[问题列表 R07](ORIGINAL-TOOL-ISSUES.md#r07-修复2026-12-04)。

### F06：dart2wasm main 被部分重写（R08 维护源码已修复）

位置：[web_compilers.dart](../dm-offline/dm/lib/src/web_compilers.dart:40)，对照上游 `pkg/dart2wasm/lib/generate_wasm.dart:17`。

- 原版 verbose main 打印输入、platform、优化器与 translator 配置；dm 直接调用 compile，漏掉这段。本次 `--dry-run --verbose` 原源码 stdout 1282 字符，dm stdout/stderr 均为空。
- 原版 dry-run 隐藏 CFE 诊断；dm 回调无条件打印。错误源码 `void main() { missing(); }` 的 dry-run，两者均退出 0，但 dm stderr 104 字符，原源码两路输出为空。这里没有把上游自身的 dry-run 退出策略误报为 dm 错误。
- 编译器崩溃文本与输出流也被手写映射；应统一核对上游 main，不能只对齐数值退出码。
- `_InProcessWasmIO.runWasmOpt` 固定调用内置 `dm_wasm_opt_main`，不使用用户的 `options.wasmOptPath`。`--wasm-opt` 被 parser 接受后没有原版工具选择语义；max-active-wasm-opt-processes 也没有原版子进程并发含义。此项静态确认，没有执行外部优化器探针。

固定内置优化器来自现有进程内工具架构。若该架构与保留显式原版工具路径选项冲突，应在 review 中决定如何实现契约，不能悄悄吞选项。

2026-12-04：R08 已按授权复用原 generateWasm/IO；通过 0009 的逐次可选注入保留默认内置 Binaryen，显式 --wasm-opt 则执行用户指定程序并沿用上游参数、输出捕获及 Pool。专项 52 项验证日志/诊断、实际外部优化、失败信息、source-map、4 模块并发与默认离线路径；R06 53 项及 compile 68 项回归通过，尚未发布 SDK。详见[问题列表 R08](ORIGINAL-TOOL-ISSUES.md#r08-修复2026-12-04)。

### F07：compile 适配器并非完整原版命令（R09 维护源码已修复；doc 已由 R14 恢复原执行链）

`_LinkedDartdevRunner.addCommand` 用 `_LinkedCompileCommand` 替换整个上游 CompileCommand；其各 leaf 为自写 parser/流程。

除 F02、F04、F06、P01 以外，还确认：

- 上游 CompileJSCommand 对 recorded-uses/record-use experiment 的先行校验，以及 CompileNativeCommand / CompileWasmCommand 的 `handleRecordedUses`，没有在对应 dm 适配入口中保留。底层可能再检查部分组合，但不能据此认为错误时机、信息和退出码相同。
- `dart compile wasm` 成功后的上游 Generated 信息/standalone 使用说明没有复现；本次未额外生成 wasm 来比较该成功路径。
- JIT depfile 在 dm 前端阶段生成，原版由执行训练的 VM 输出；训练时动态加载依赖的覆盖范围需专项测试，不能仅凭同名 `--depfile` 判断等价。
- `dart doc` 的 dm patch 把 executeGuarded 换成 generateDocs 和自写 zone/error 日志。参数仍由原 parser 处理，但异常行为需专项对照，不列入“完全未改动”的命令。

这组为静态审核发现/待验证行为，不能作为已经跑完全部兼容用例的结论。

2026-12-04：R09 改为继承各上游命令 parser/帮助，并通过 0010 默认 null 的内部进程启动回调保留完整 kernel 命令流程。恢复 recorded-uses 原校验、Wasm Generated/standalone 信息及 JIT 训练后 depfile；源码依赖先私存，训练成功后合入正式文件。已加入锁定原 DartdevRunner/命令的实际对照、失败/转义/静态包依赖、动态 Kernel isolate 与快照执行测试。未恢复 R11 的运行时 .dart frontend，也未改 doc。详见[问题列表 R09](ORIGINAL-TOOL-ISSUES.md#r09-修复2026-12-04)。

### F08：顶层选项过滤（R13 已修复）

初次位置探针表明顶层 `--packages=<missing> compile kernel` 被 dm 静默忽略，而放在 kernel 后才读取文件。R13 增补了锁定原 C++ native driver 参考：原版把顶层 packages 放在 `compile` **组命令之后**，该位置应由原组 parser 报用法错误；不能直接移入 kernel 使之成功，也不能忽略。顶层 `-D` 本就属于执行 VM，不应传入编译常量；原 DartdevRunner 用 vmArgs 处理实验能力与合法性，并不自动给 compile/analyze 的叶子注入它们。

现已移除包装层的二次插入/规范化，按原 native driver 收集 VM/命令参数，直接文件绕过 Dartdev；`--version` 有后续命令时不提前退出。DART_ROOT 请求来自上游，实际缺陷是 dm 的环境 callback 使用了覆盖写；现改为非覆盖并修正 pub 平台视图。原 SDK 服务前置参数继续由 R07 原 AOT runner 处理。测试、候选和范围见[问题列表 R13](ORIGINAL-TOOL-ISSUES.md#r13-修复2026-12-04)。

### P01：原分类已按新约定拆分

原工具不继承 dm 专属业务限制。最新分类见问题列表 R03（AOT 断言）、R04（hooks）、R11（宿主 JIT 服务/反射）、R12（目标/后端）。dm 专属构建/API 的既有边界继续保留。

补充核对：当前 Product JIT 已实测支持 Dart assert；没有目标 Debug 归档不是关闭 JIT/断言的理由。上游 compile kernel 也默认用 Product platform，因此不能仅以 `dart.vm.product=true` 默认值判定该入口新增了 dm 限制。frontend 显式参数覆盖、compile 额外 flags/defines 禁令与 hooks blanket 检查仍是实际问题。

上游 AOT 的 mirrors/hooks 限制必须逐命令保留，不能一概放开。完整原版调试/反射是否需要替换宿主 JIT 配置，以及 AOT 断言是否需要 runtime 初始化调整，属于 review 后验证的底层能力问题；不能仅删拒绝条件就宣称支持。

## 全入口覆盖表

“未发现覆盖”仅指本次源码路径与有限探针，没有承诺所有选项、输入和服务生命周期完全等价。

| 入口 | 实现与参数处理 | 本次结论 |
| --- | --- | --- |
| dm gen_snapshot / utils/gen_snapshot | native host 直接进入 macOS arm64 Release 原 CLI，argc/argv 原样交接 | 未发现自定义参数过滤；help/无效输入已探测。只有 dmr 路线处理目标/档位选择 |
| dm wasm-opt / utils/wasm-opt | 启动 host VM 前调用原 C CLI；上游 patch 只将成功 quick-exit 改为返回 | 未发现参数覆盖；help/未知选项已探测；算法输出未做全量对照 |
| dm dartaotruntime / bin/dartaotruntime | 普通 AOT 进入原 native CLI；SDK 服务特殊分派 | 普通路径未发现覆盖；服务路径 F05 |
| dm dartvm / bin/dartvm | 有源码时手工编译，再调用链接的 Product JIT | P01；不能按纯 native argv 透传认定 |
| dm gen_kernel / utils/gen_kernel | 原 parser/runCompiler，漏原 main 前置逻辑 | F03；非 batch 参数未发现 frontend 式无条件覆盖 |
| dm dart2js | 原 js.main 前补 invoker=dart_cli、cfe-invocation-modes=compile 和 SDK 路径 | 共享 compile js 适配会改变底层工具调用身份/默认配置，非原 main 原参数原样；显式值重复解析仍需更多用例 |
| dm dart2wasm | 原 parser + 自定义 compile/IO/main | F04、F06 |
| dm dart 全局/直接文件/--version | 手工分离 VM/globals 后调用 DartdevRunner 或 native VM | F05、F08、P01；未发现任意改写应用位置参数 |
| dart compile exe / aot-snapshot | 手写 parser + 公共 build 或 AOT frontend/backend | F02、F07、F08、P01 |
| dart compile kernel / jit-snapshot | 手写 parser + Product frontend/JIT | F02、F07、F08、P01 |
| dart compile js | 调用同一个 compileJs，不保留全部 dartdev 前置校验 | F07、F08；底层参数仍进入原 js parser |
| dart compile js-dev（隐藏） | 原 DDC internalMain，前补 summary/libraries 路径 | 没发现后置强制覆盖；F08；help 探针按原 parser 返回 64，不据此判失败 |
| dart compile wasm | 手写 parser + compileWasm | F04、F06、F07、F08 |
| dart run / 直接源文件、Kernel | 官方 RunCommand 子类、官方缓存/VM-host 协议 + 自写 frontend/JIT | F01、P01；有意改变缓存 key，避免跨 VM 配置误用 |
| dart analyze | 官方命令/LSP，替换子进程启动器 | 未发现同类参数覆盖；底层 analysis-server 仅在未指定 sdk/dart-sdk 时补 SDK 路径 |
| dart format | 原 FormatCommand | 未发现包装层选项过滤；本次 help，既有 format/alias 测试只做有限验证 |
| dart pub | 原 pub 命令；DART_ROOT 指向嵌入 SDK | parser 未发现改写；运行程序后仍受 P01；未做网络/全局安装操作 |
| dart create / fix / migrate / info | 继承上游命令 | 未发现额外封装参数过滤；已探测 help，未执行工程修改 |
| dart doc | 上游 parser + 改过的文档执行/异常 patch | F07；不能声称整条执行流程未变 |
| dart test | 上游 TestCommand 关闭 hooks 集成、用户 package:test、后续 linked JIT | P01；无 pubspec 时 --help 退出 65，来自上游依赖准备路径，本次不判为新增缺陷 |
| dart build cli / install | 原 parser + patched embeddedBuilder/targetError | P01；没有执行安装或覆盖输出目录 |
| dart installed / uninstall | 原官方安装管理实现 | 未发现额外参数过滤；只探测 help，未更改用户安装 |
| dart language-server / debug-adapter（debug_adapter 别名） | 上游命令，SDK service 路径进入同 dm 服务 | parser 未发现强制覆盖；服务的被调试目标仍受 P01 |
| dart devtools / development-service / tooling-daemon / mcp-server | 原服务命令，DTD helper 改为 linked isolate，DDS/DTD/MCP args 直接交给原 starter | 未发现 F01 式强制覆盖；未做端口/长驻连接完整验收 |
| dart compilation-server start/shutdown | 上游命令 + patched frontend resident | F01；help 不代表 resident 配置兼容 |
| SDK frontend_server_aot.dart.snapshot | shell dispatcher → internal frontend-server | F01、F05 |
| SDK analysis_server{,_aot}.dart.snapshot | shell dispatcher → internal analysis-server | 有调用者 sdk 参数检测；F05 |
| SDK dds_aot / dart_tooling_daemon_aot / mcp_server snapshot | shell dispatcher → 对应原服务 starter | 参数表面透传，F05；DTD internal --help 不支持来自原 starter，不另外计缺陷 |

SDK 包装脚本本身 `"$@"` 保留参数，现有 recorder 测试覆盖空串、空格、中文、shell 特殊字符。问题主要在脚本之后的路由与各工具适配器。也不能把脚本形式的标准 snapshot 说成一份可绕过封装的独立原版二进制。

## 测试盲区与建议修复边界

现有默认八组验证通过，证明已定义的 dm 产品能力，不证明完整原 CLI 等价：

- `verify_command_aliases.dart:43` 的 reference 是 `[dm, 'dart', ...]`，比较 dm 与自己的别名，不是 dm 与独立原版 SDK。
- `verify_compile.dart` 将拒绝 AOT assertions 等行为作为预期。若新的原工具契约要求保持原版，这些预期必须随修复一起调整，不能靠原测试绿灯掩盖冲突。
- SDK wrapper recorder 验证了 shell argv，未验证 frontend 最终解析后的 platform/sdk-root，亦未覆盖前置 VM flag + SDK 服务 snapshot。
- 既有 exe 独立 standalone 参考测试对其覆盖的运行行为有价值，但不包含整个 dartdev/编译器/服务参数空间，不能据此泛化。

建议 review 后按以下边界实施：

1. 先修 F01，并为首次启动/resident、两种 option 拼写、显式 SDK/platform 与默认值补回归；恢复 Flutter 编译再继续 Android 验证。
2. 原工具 namespace 使用上游 parser/main 和默认/错误语义；若必须提供可移动 SDK 路径，仅在用户没有给出任何互斥显式选项时补默认值。不要只做字符串形式的“后值优先”。
3. dmr 的产品策略从原工具适配层分离，包括 validators、编译配置、工具选择与断言限制；原 P01 按新列表 R03/R04/R11/R12 分别核对，不能用文档豁免替代用户要求。
4. 补齐 main 层 batch、日志、诊断、实验校验以及 VM 参数/服务路由；原版 runner 的 VM 参数必须作用在实际承载服务的 VM 上。
5. 后续兼容性验证按“同锁定版本原版基线 vs dm”建立矩阵，覆盖正例、无效参数、重复选项、互斥选项、stdout/stderr、退出码、stdin 协议和默认文件名；保留现有 alias 测试，但不充当原版对照。

最新复核已完成文档边界更新及问题拆分，见[问题列表](ORIGINAL-TOOL-ISSUES.md)。工具行为尚未修改，也没有恢复 Flutter 构建或模拟器全流程。


2026-12-04：R02 已按授权修复维护源码并添加默认 tools 回归；原版 compile 隔离 dm flags/define 策略，额外参数按上游顺序传递，AOT 使用同一 dm 程序子进程中的原版 native CLI，dm 专属 API 保留限制。专项 38 项、既有 compile 67 项及 dm 专属回归通过，详见[问题列表](ORIGINAL-TOOL-ISSUES.md#r02-修复2026-12-04)。旧 SDK/旧探针是修复前证据，dist 尚未更新。

2026-12-04 R11：宿主 JIT 改用上游优化非 Product 配置，内嵌原版 Kernel service/platform，恢复源码 isolate、反射、VM Service/调试。切换到 VM 前分派或 execv 同一 dm，避免并存活动 VM。JIT snapshot 回归上游训练流程，DAP 默认启动增加宿主命名空间适配；0011 回调默认关闭。真实断点/单步/求值/热重载、CPU/Timeline、DAP/DDS 证据见 [JIT 状态](JIT-CAPABILITY-STATUS.md)和 R11 汇总。上文 Product JIT 与手工预编译路径为历史基线；dist 未发布更新，其他待 review 项不据此关闭。


## R12 后续修复（2026-12-04）

维护源码已拆分快照后端与精确 ABI 可执行 runtime 的能力检查，恢复已有 Linux arm64 的 aot-snapshot，不再用 exe 的两目标白名单拦截快照。compile/build/install 共用资源预检；缺失后端/runtime 时在改动输出之前退出，Linux 不借用 OHOS musl runtime。锁定上游 macOS parser 本就只允许 sanitizer=none，本轮保留其诊断并增加源码对照测试。详见问题列表的 R12 矩阵与 `verify_native_targets.dart`；未新增其他架构、Linux glibc 或 sanitizer runtime，完整上游目标覆盖仍有底层物料缺口。


2026-12-04 R14：doc 已移除 0001 中的执行替换，恢复锁定 executeGuarded；raw dart2js 不再注入 Dart CLI 身份，compile js 保持原默认值。DDC 的 SDK fallback 通过 0012 注入 getSdkPath，显式 summary/libraries、compile-sdk、环境与请求合并仍走原逻辑；异步异常恢复独立工具退出策略。analysis SDK 别名优先级经真实符号分析验证，未因此改写。SDK 服务改用原 POSIX 路径解码后的文件身份，支持改名符号链接与 file URI，同时继续拒绝外部同名文件误分派。专项与相关回归、证据边界见[问题列表 R14](ORIGINAL-TOOL-ISSUES.md#r14-修复2026-12-04)，上文审计发现保留为历史基线。


## R15 后续测试修复（2026-12-04）

上文“测试盲区”为初次审计结论。R01–R14 已逐项补齐相关源码/执行回归；R15 另加入默认 `verify_original_baselines.dart`，从锁定归档恢复未经补丁修改的 Dartdev/formatter，并直接对照退出码、两路输出和文件变化。alias 组明确只验证 dm 路由与产品工作流；compile/CLI bundle 的资源能力负例与上游语义分开标记。共享 format 故障注入中四条 dm 路由继续相同，新上游对照正确失败。具体范围与证据见[问题列表 R15](ORIGINAL-TOOL-ISSUES.md#r15-测试基线修复2026-12-04)。仍无独立官方 SDK 二进制全量等价证明，R12 资源缺口和设备验证范围继续保留。
