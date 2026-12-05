# 原版工具实现问题复核列表

更新：2026-12-04。按[新约定](ORIGINAL-TOOL-CONTRACT.md)重新检查入口、共享构建 API、上游命令与原生模块。初次复核只修改文档并补充小型离线探针。已按用户授权修复 R01、R02、R03、R04、R05、R06、R07、R08、R09、R10、R11 并通过各自回归验证；R12 已修复现有离线能力内的包装层限制并通过回归，底层新增后端/runtime 缺口保留。R13 参数边界已按锁定原生驱动修复；R14 已修复并验证 doc/JS/DDC/SDK 服务边界；R15 已补齐未经补丁修改的上游命令基线并分离别名/产物测试证据，尚未发布新 SDK。

基线为 Dart 3.14.2 / revision `00891b1a251ec6b56a9819c6e2fedad7a9de5372`，SDK `2026-12-03_21-59-27-991`。沿用[此前 74 次探针](../dm-offline/build/tests/original-cli-audit/results.json)与[两次 JIT 断言探针](../dm-offline/build/tests/original-cli-audit/jit-assertions.json)，本轮新增[五次边界探针](../dm-offline/build/tests/original-cli-audit/boundary-review.json)，均禁止网络、临时二进制已清理。覆盖所有现有入口不等于穷尽每个参数组合；尚无独立原版 SDK 二进制全量对照。

## 本轮修正

1. Product 不等于没有 JIT，也不等于 Dart assert 必须关闭。当前 `dm dart --enable-asserts` 的源码断言已实测生效，不列为“JIT 断言待恢复”。
2. 上游 `pkg/dart2native/lib/generate.dart:390` 的 generateKernel 默认 product=true；其 `dart2native.dart:110` 也会选择 Product platform 和写入 product define。因此仅见 compile kernel 的 Product 默认值，不能认定 dm 独有回归。需要修复的是额外禁止显式参数、强制 no-support-mirrors、hooks 处理和上游流程差异。
3. 上游 AOT 编译本身也有限制，Native Assets 的支持随命令/入口条件不同。应复原原版分支，不能一概“放开 hooks/mirrors”；`run/test/build cli` 与 `compile exe` 分开对照。
4. 原 `P01` 不再作为一项可豁免的“产品冲突”。以下分别指出策略扩散、原工具能力缺口和待对照项。

## 待 review 总表

“实现确认”表示已定位代码差异，不代表已经完成原版二进制与全部产物的对照验收。

| 编号 | 问题与影响入口 | 当前判断 | 实现/证据 | 建议方向 |
| --- | --- | --- | --- | --- |
| R01 | frontend/resident 覆盖显式 platform、sdk-root、mirrors、product | 已修复维护源码，待 SDK 发布 | dartdev_tools.dart:99；verify_frontend.dart；旧 F01 | 原版入口保留调用者配置；resident 仅重定位 SDK；缓存标记升级避免读取旧策略产物 |
| R02 | compile 继承 dmr flags/defines 禁令，含公共 BuildRequest 二次拒绝 | 已修复维护源码，待 SDK 发布 | compile_snapshots.dart:93、compile_exe.dart:191、build_model.dart:72、build_options.dart:123；旧 F02 | 分离共享机制与 dm 策略，不能只跳过一处 validator |
| R03 | AOT 编译与 build cli 拒绝 `--enable-asserts` | 维护源码已修复，回归通过，未发布 | compile_exe.dart、cli_bundles.dart、compiler.dart；verify_aot_assertions.dart | 原工具恢复原选项；前后端同步开关；现有 Product runtime 可运行 AOT 断言；dm 专属限制保留 |
| R04 | run/test/build/install/compile 全依赖 hooks 禁令，run/test 同时关闭上游 hooks 能力 | 维护源码已修复，回归通过，未发布 | original_native_assets.dart、cli_bundles.dart、dart_adapter.cc；verify_native_assets.dart（53 项） | 原工具走对应上游 hooks/Native Assets 路径，dm 专属 API 保留自身禁令 |
| R05 | gen_kernel 缺 `--batch` 和批次状态重置 | 维护源码已修复，回归通过，未发布 | frontend.dart、dm.dart、minimal.dart；verify_gen_kernel_batch.dart（30 项）；旧 F03 | 包装完整 main 入口及协议 |
| R06 | dart2wasm 默认 platform 与显式 libraries-spec 冲突 | 维护源码已修复，回归通过，未发布 | web_compilers.dart；verify_wasm_sdk_options.dart（专项 53 项）；旧 F04 | 仅在两项都未提供时补默认 platform；标准 compile wasm 的显式 platform 保持上游语义 |
| R07 | SDK snapshot 前置 VM flags 导致分派失败或被丢弃 | 维护源码已修复，回归通过，未发布 | host.dart、dart_cli.dart、dartdev_tools.dart、0008 patch；verify_snapshot_vm_options.dart；旧 F05 | 由原版 AOT runner 解析参数、初始化服务 VM；只替换规范 SDK 服务的静态快照缓冲区 |
| R08 | dart2wasm 日志/dry-run 诊断变化，显式 wasm-opt 选择失效 | 维护源码已修复，回归通过，未发布 | web_compilers.dart、0009 patch；verify_wasm_tool_behavior.dart；旧 F06 | 复用原 generateWasm/IO；默认内置优化，显式路径按上游执行与调度 |
| R09 | 手写 compile 替换上游命令后遗漏校验/成功输出，JIT depfile 阶段改变 | 维护源码已修复，回归通过，未发布 | dartdev_tools.dart、compile_snapshots.dart、web_compilers.dart、0010 patch；verify_compile_contract.dart；旧 F07 | 全部格式使用原 parser/帮助；kernel 保留原命令；恢复原校验/输出，训练成功后生成 JIT depfile |
| R10 | build cli 的 root-package 上下文与包归属/资产选图 | R04 已解决，本轮补齐专项回归；待 SDK 发布 | cli_bundles.dart；verify_cli_root_package.dart | R04 已直接传递根包给上游 builder；本轮补齐包归属/dev 图专项回归与关闭依据 |
| R11 | 宿主 Product JIT 缺调试/服务及运行时源码前端，源码入口强制禁用反射 | 维护源码已修复，回归见下文，未发布 | build_jit_command.py、dart_run.dart、0011 patch；verify_jit_capabilities.dart | 宿主改用优化的非 Product JIT，嵌入原版 Kernel service；VM 启动前分派，execv 切换，不增加同时活动的 VM 或目标 Debug runtime |
| R12 | 原 compile/build/install 目标与 sanitizer 范围被限制 | 包装层已修复（现有离线能力内），新增后端/runtime 缺口保留 | original_targets.dart、compile_exe.dart、cli_bundles.dart；verify_native_targets.dart | 快照仅要求匹配后端，exe/bundle 还要求精确 ABI runtime/链接器；macOS sanitizer 继续遵循原 parser |
| R13 | 顶层 flags 分流、compile 过滤、服务参数丢弃及 DART_ROOT 重设 | 维护源码已修复，234 项专项与相关回归通过，未发布 | original_dart_arguments.dart、dart_cli.dart、dartdev_tools.dart、native_commands.dart；verify_dart_driver.dart | 原驱动参数归属/顺序，不额外给 compile 注入选项；直接文件绕过 Dartdev；环境非覆盖 |
| R14 | doc 的错误执行路径、raw dart2js 的 invoker/默认值、SDK 路径/服务细节 | 维护源码已修复，专项与相关回归见下文，未发布 | 0001/0012 patch、web_compilers.dart、tool_wrappers.dart、host.dart；verify_tool_details.dart | 恢复原 doc 与 raw/compile 身份，DDC 仅定位默认 SDK；服务按原生解码后的文件身份分派 |
| R15 | 原版兼容测试缺独立基线，部分断言固化 dm 策略 | 测试基线已修复，专项及相关回归通过；未发布 | verify_original_baselines.dart、prepare_original_tool_baseline.py、verify_command_aliases.dart | 原始上游源码对照、别名一致性、产物执行及资源缺口分别记录；不宣称独立官方 SDK 二进制全量等价 |

## 策略共享路径需要怎样拆开

初次审计时的调用关系（R01 当前已改为仅 SDK 定位）：

```text
原 dart compile exe ───────────→ BuildRequest / Compiler ─→ dm 业务 runtime
原 dart build cli / install ───→ buildCliBundle ──────────→ 同一 BuildRequest / Compiler
原 dart compile aot-snapshot ──→ 单独适配器 ──────────────→ 同一 dmr validators
原 dart run / dartvm / test ───→ runDartProgram ──────────→ Project.source / Product JIT
SDK frontend / resident ───────→ internal frontend-server → 无条件追加 dm 配置
```

- R02：即使删掉 compile_exe 的一个参数拒绝，`BuildRequest.validate` 仍拒绝 `dart.vm.*`，Compiler 仍带 no-support-mirrors、固定业务编译/产物规则。公共 API 是 dm 专属 API，不应被迫取消自身约束；原工具可以改用兼容策略或上游命令链，而不是复制整个编译器。
- R03（修复前链路）：上游 AOT 的 `generateKernelHelper` 和 `generateAotSnapshotHelper` 都传递 enableAsserts；dm 两个适配器先拒绝，BuildRequest 又没有相应字段，共同编译器关闭断言，dm C runtime 配置器还拒绝 enable_asserts。不能承诺仅删两处 throw 就全路径可用，也不能以没有 Debug 静态库断定无解。先验证匹配 AOT/runtime 是否需要初始化标记、配置接口或采用原 runner。
- R04：`_LinkedRunCommand` 调用 super 时没有保留官方 RunCommand 的 nativeAssetsExperimentEnabled / dataAssetsExperimentEnabled；替换 TestCommand 时又使用缺省 false。随后 Project.source 对 package_config 中所有包检查 hook 文件，连未引用的包也拒绝。运行阶段/产物 assets 处理也要对齐，不能只放行 parser。
- R10（初次审计基线，现状见文末）：上游 build CLI 允许 `--root-package` 为包外入口指定 hooks 根包。dm 用该值做前置包名校验，但创建后续 BuildRequest 时只传入 inputFile/packages，没有传 runPackageName。当前 hooks 已被统一拒绝，不能据此额外声称普通包外 File 入口必定失败；恢复 R04 时必须把根包上下文一起贯通，并对照包外入口和原生资产流程。此项目前是候选影响。

## 本轮新增验证

[boundary-review.json](../dm-offline/build/tests/original-cli-audit/boundary-review.json) 包含以下五次记录：

| 探针 | 结果 | 能证明什么 |
| --- | --- | --- |
| raw gen_kernel，显式 packages，包配置含未引用 hook，普通 main | 0 | 原 compiler 层能处理该输入；没有执行 hook |
| 同样输入走 dart compile kernel | 254，Native Assets hooks not supported | 额外失败来自 Project.source 策略，并非编译输入必然无效 |
| dart compile kernel 显式 `-Ddart.vm.product=true`（连默认值也未改变） | 254，managed by dmr build | define 禁令不只是保护不兼容 VM 配置 |
| dartvm mirrors，仍在含 hook 的包配置中 | 1，先因 hooks 被拒绝 | 说明拒绝发生在 mirrors 检查前，不能拿它证明 mirrors 底层情况 |
| 隔离无 package config 的 dartvm mirrors | 254，CFE 拒绝禁用的 dart:mirrors | 确认包装层 no-support-mirrors 生效；尚未证明移除该参数后的 JIT 底层支持 |

上次两次断言探针分别输出 `assertions=false product=true` / `assertions=true product=true`。因此 JIT 断言保持有效，R03 只针对 AOT/业务构建链。

## 不应误报或顺带改变的部分

- gen_snapshot、wasm-opt 的直接原 native CLI 未发现同类覆盖；普通用户 AOT snapshot 的 dartaotruntime 路线未发现自定义过滤。SDK 服务 dispatcher 单独修 R07。
- 上游自身的 AOT mirrors 限制、compile 对部分 hooks 的拒绝、多个 executable 与 depfile/recorded-uses 的限制仍由原版决定。`cli_bundles` 的多个 executable 禁令在上游 build.dart:378 也存在，不另列 dm 新缺陷。
- analysis-server 只在没有显式 sdk/dart-sdk 时补位置，未发现 frontend 式后置覆盖。其他 analyze/format/pub/create/fix/migrate/info/installed/uninstall 入口未发现同类策略过滤，不声称其全部路径已完成对照。
- 上游 MCP 源码本就优先使用随 SDK 的 snapshot，缺失才回退 `dart run dart_mcp_server@`；dm 内置离线版本可对应上游已有路径，不能把“没有首次下载”单独认定为违规。
- 现有 SDK 服务以 AOT dispatcher 代替独立 snapshot、DTD linked isolate、C++ 命令符号隔离是既有架构。是否改变这些实现需结合外部语义验收；本次不改 VM 数量、符号隔离或打包架构。
- 目标平台、AOT runtime、Flutter Release 范围以及 dm 专属 ABI/哈希校验继续保留；本次不自动补齐所有上游平台、sanitizer、服务和调试能力。

## 建议一起 review 的顺序

1. R01 / R02 / R04：明确从原版入口移除的 dm 策略和共享代码边界；R01 优先解除 Flutter 编译阻塞。
2. R03 / R11 / R12：分别判断 AOT 断言、宿主 JIT 功能、目标后端的实际能力与代价；这些不应笼统归结为“需要 Debug runtime”。
3. R05–R10 / R13–R14：补齐入口协议、参数边界、默认值与诊断；对未验证项先做上游对照。
4. R15：把修复对应的原版基线与 dm 专属测试分开，完成实际产物/运行验收后再发布；不能仅凭旧八组测试通过宣布兼容完成。

R01–R15 已获用户逐项授权并完成各自修复/回归；R12 新增后端/runtime 的底层能力缺口仍明确保留。

## R01 修复（2026-12-04）

- `runInternalTool` 不再追加 platform、no-support-mirrors 或 product define；显式 sdk-root（含分离传值）原样保留，缺省仅补 SDK 定位。
- `0004` patch 用可选 `embeddedSdkRoot` 替代最终参数回调，resident 默认平台与请求处理继续走原版逻辑；不在生成结果上追加产品策略。
- 普通包缓存标记升级为 `dm-linked-jit-v2`，旧 `dm-product-jit-v1` 产物失效，避免修复后继续加载旧强制 Product Kernel。
- `verify_frontend.dart` 随默认 tools 组执行，读取实际 Kernel 常量验证 product/重复 define；检查相对/绝对 platform、带空格路径、两种 SDK snapshot 路由、缺失输入、mirrors 开关及 resident 多次请求。可用 `--flutter-sdk` 指向本地 patched SDK，额外验证 dart:ui 的 Flutter Release AOT 编译，不依赖参考工程或下载。
- `verify_run_analyze.dart` 继续覆盖包执行缓存、断言、resident 复用，并新增旧策略缓存失效用例。当前修复仅在 build 内重编 dm 工具验证，复用已交付 native runtime/后端，不代表整套 SDK 发布或 APK/设备全流程完成。

最终验证：修复前 SDK 在 `product=false` Kernel 常量断言处失败；最终候选通过前端专项 23 项（含 Flutter dart:ui Release AOT）、运行/缓存专项 43 项、上游 patch 测试 11 项及离线源码完整性检查。证据位于 `dm-offline/build/tests/r01-verified/verification.json`、`r01-run-final/verification.json` 和 `r01-maintenance/`；它们是可删除的构建记录。已清理解包资源及重复编译中间目录，保留 build 内候选工具；dist 未修改。


## R02 修复（2026-12-04）

- 原版 kernel / jit-snapshot 不再调用 dmr flags validator；exe 使用内部 `Compiler.forDartCompile`，只共用产物结构、ABI、资源哈希与链接检查，不经过公共 API 的产品策略。`BuildRequest.validate()` 和默认 Compiler/public build() 仍执行完整 dm 限制。
- 显式 dart.vm.* define、额外 frontend/backend 参数按原版顺序传递，调用者参数排在缺省值之后。kernel 恢复上游 mirrors 缺省；AOT 不再额外注入 no-support-mirrors，由上游 CFE 拒绝 AOT/mirrors 不兼容组合。Product platform 缺省保持上游选择。
- 原版 AOT 使用当前 dm 可执行文件的子进程，进入已链接的原版 gen_snapshot CLI，而不是使用 dm 定制的可返回 backend API；不解包、不执行独立 SDK helper。直接对照中，定制 backend 在额外 strip/debug/VM 参数组合下生成的 ELF 运行崩溃，而同物料的原版 CLI 产物正常。原版 CLI 还负责所有原生参数拼写、解析、默认值和诊断，避免仅放开 validator 后继续受定制 parser 限制。dm 专属构建继续使用进程内 backend，不修改 native runtime 或 VM 架构。
- exe 的混淆/debug 路径记录与有效参数同步，额外参数仍原样交给后端，不再被默认参数覆盖。格式/输出覆盖若不能组成后续可链接产物，仍按真实编译阶段报错，不宣称任意组合有效。
- 新增 `verify_compile_options.dart` 并接入默认 tools：比较锁定 dart2native helper 参数顺序的直接 CFE 基线与适配器 Kernel 常量；实际编译并运行 Kernel/JIT/AOT/exe，覆盖重复 define、路径空格、显式 platform/packages/target/embed-sources、额外 debug/strip/VM 参数、输出重定向、混淆记录、mirrors 正反例、缺失 platform/无效 backend 参数，以及 public build() 拒绝 dm 专属托管参数。不是独立原版 SDK 二进制的全量兼容验收。
- R03 AOT 断言已在后续单独授权修复；R04 hooks、R09 其余 parser/输出差异及 R11/R12 能力范围仍待单独 review。本轮未发布新 dist SDK。

最终验证：修复前 R01 候选在原版 compile kernel 显式 dart.vm.* define 用例失败；最终 R02 候选通过专项 38 项、既有 compile 67 项、dm 专属 build 56 项参数检查与 19 条命令、R01 前端 22 项，以及离线源码完整性检查。证据位于 `dm-offline/build/tests/r02-verified-final/verification.json`、`r02-compile-final/`、`r02-build-final/`、`r02-frontend-final/` 与 `r02-maintenance/`；默认前端测试未传可选 Flutter SDK，本次未重跑 Flutter/APK 全流程。已删除本轮恢复的 bootstrap 资源、重复编译目录及测试二进制，保留候选工具和小型记录；dist 保持原样。


## R03 修复（2026-12-04）

- 原版 `dart compile exe/aot-snapshot --enable-asserts` 和 `dart build cli --enable-asserts` 不再拒绝该选项。前端（签名探测及最终 AOT）与原版 gen_snapshot 同步传入断言开关；不传选项时仍关闭断言。
- `Compiler.forDartCompile` 的内部选项承接上游 enableAsserts，公共 `BuildRequest` 不新增断言开关，默认 Compiler/public build()/dmr 仍保持产品约定。CLI bundle 也走原版内部入口和已链接原版 native CLI，不再让 public build 产品策略参与原工具开关处理；安装入口保留上游默认不开断言。
- 已直接验证现有 Product/Release runtime 能运行包含断言的 AOT 机器码：主 isolate、子 isolate 均执行断言；失败时产生 AssertionError 和非零退出码。无需运行时 enable_asserts 配置，不修改 dm runtime C API 的参数拒绝、不修改 native 库、不增加 Debug runtime 或调整 ABI。
- 新增默认 tools 专项 `verify_aot_assertions.dart`：原版 CFE/gen_snapshot 源码流程基线、开关反复切换、root/child/async 断言失败、捕获 AssertionError、纯 Kernel 输入（原源码删除）、build cli 和安装默认、dm public API/运行时限制；额外交叉编译 Android arm64 Release 的开/关断言 exe 和启用断言的 CLI bundle。Android 设备执行与交叉编译证据分开，不能据此宣称设备全流程通过。
- 修正 `verify_compile.dart`、`verify_cli_bundles.dart`、`verify_exe_compatibility.dart` 中把原版拒绝 AOT 断言固化为正确行为的预期。R04/hooks、R11/JIT 服务与反射、R12/额外目标仍待单独 review。本次仅在 build 中重编 dm 工具进行验证，未发布新 SDK。

最终验证：R03 专项 90 项、既有 compile 68 项、CLI bundle 71 项、R02 专项 38 项、dm 专属 build 56 项参数检查与 19 条命令全部通过；离线源码完整性检查通过（240 个维护输入）。同一新增专项在修复前 R02 候选上因原版 AOT 断言被拒绝而失败，证明可捕获此次回归。汇总见 `dm-offline/build/tests/r03-maintenance/verification.json`，逐项记录见 `r03-assertions/`、`r03-compile/`、`r03-bundles/`、`r03-r02/`、`r03-build/`，修复前证据见 `r03-before/`。本轮未运行完整 tools/八组验收，也未运行完整 exe compatibility 组；Android 仅验证 arm64 Release 交叉编译，现有 AVD 配置缺失，未完成设备/Flutter APK 全流程。已清理解包 bootstrap、重复编译目录及测试产物，保留候选和小型证据；dist 保持原样。


## R04 修复（2026-12-04）

- 保留原版 RunCommand 的 native/data assets 开关，TestCommand 直接沿用上游配置，不再替换成缺省禁用版本。源码和预编译加载不再执行 dm 的全依赖图 hooks 拒绝；源码加载器按锁定上游 kernel_service 的顺序读取 native_assets.yaml。
- kernel/JIT 编译不运行 hooks，也不拒绝 package_config 中的 hook 文件；exe/aot-snapshot 则按上游规则，仅对 bin 入口检查根包的非 dev 依赖图并保留 build-hooks 拒绝条件。dm 的公开 Project 构造器、BuildRequest/build()/dmr 仍保留自身 hooks 禁令，不新增公共策略绕过开关。
- CLI bundle/安装复用 DartNativeAssetsBuilder 的图选择、build/link hooks、recorded uses、资产打包、macOS install-name/rpath 处理。CFE 生成主体 Kernel 后运行 link hooks，将资产 Kernel 拼入 snapshot 输入；多入口共享资产结果。显式 root-package 保留到 builder，覆盖包外入口（R10 的关联上下文）。上游静态链接 CodeAsset 禁令继续保留。
- 实际运行暴露 dm AOT embedder 缺少 NativeAssetsApi 回调：包内相对动态库加载失败。已在 CreateRoot 成功后、执行 Dart 代码前按上游初始化 resolver，复用锁定 native_assets_api_impl.cc；相对路径基于该 isolate group 的规范文件路径，避免 URI 转义和多 group 路径混用。VM、本机 ABI 和公开 C API 不变；既有五平台双档 dm core 在 build 内重编，上游 VM 机器码沿用。完整构建 prepare.dart 与 --reuse-native 脚本同步纳入源文件、恢复及归档替换。
- 新增默认 tools 专项 verify_native_assets.dart，使用真实 C 动态库验证主/子 isolate、package:test、bundle 搬移/安装、根包、多入口、stable 数据资产实验门槛、hooks 失败、原版 compile 边界与 dm 专属负例。旧 run/CLI bundle 测试中的 hooks 禁用预期同步修正。测试禁网，SDK dart/dartaotruntime 仅为同一 dm 的 shell 分派，不调用独立原版 SDK 二进制。

- 验证：新增专项 53 项全部通过；修复前 R03 候选在同一测试的 run 阶段以 255 失败，确认能捕获旧回归。最终候选同时通过 compile 68 项、CLI bundle 71 项、run/缓存 43 项、R03 断言 90 项、dm build 56 项参数检查及 19 条命令、宿主 runtime 65 条命令（含 Profile/Release 生命周期、C ABI、FFI、可执行文件及混淆）。源码完整性检查覆盖 242 项输入、121 个 vendor 包及 4838 个实现文件。
- 原生验证：五平台双档共十份 runtime 更新 dm core/上游回调并通过哈希、关键符号及单 VM 检查；Android/iOS/模拟器的修改源文件另有六次交叉编译检查。移动端仅构建/归档检查，未执行设备运行或 Flutter/APK 全流程，未运行完整 tools/八组验收；stable 渠道的数据资产实验仍按上游拒绝，不声称已验证其运行支持。
- 汇总证据：`dm-offline/build/tests/r04-maintenance/verification.json`；专项报告：`dm-offline/build/tests/r04-complete-final/verification.json`。候选位于 `build/tests/r04-maintenance/sdk`，与既有 dist 共享未修改资源；本轮解包的 bootstrap、headers、重复编译目录及测试中间产物已清理，保留候选和小型记录。已发布 SDK 未修改。R10 关联的包外入口/root-package 已有正例覆盖，其余 R 项未据此宣告完成。

## R05 修复（2026-12-04）

- 原版 gen_kernel CLI 增加独立入口 runGenKernel；完整 dm 和最小 bootstrap 均使用该入口。参数末项为 --batch 时复用锁定上游 kernel batch_util 的 stdin/响应循环，逐项返回 PASS/FAIL/CRASH，保留 stderr EOF、空行终止和 EOF 行为；不更改上游分词及汇总计数规则。
- 每个正常返回的编译请求（包括编译错误和用法错误）后重建 globalDebuggingNames，释放全局名字表引用的 AST；parser 异常仍由上游 batch 循环报告 CRASH 并继续。内部 compileKernel 保持单次编译及每程序 Kernel pipeline 上下文，不把批处理嵌入构建 API。
- 新增 verify_gen_kernel_batch.dart，归入默认 tools。以锁定 vm/bin/gen_kernel.dart 源码在同一 dm 上执行为协议基线，测试真实交互响应、错误后继续、产物常量/执行、选项隔离、SDK wrapper、bootstrap 维护入口和名字表重置。测试禁网，不使用独立原版 SDK 二进制。

- 最终验证：新增专项 30 项、既有 compile 68 项、Kernel pipeline 42 项全部通过。专项包括 CRLF、空批次、末项 sentinel 及前置参数规则；状态探针在三个逐项响应中确认成功/失败后全局名字表被替换且编号重新开始。修复前 R04 候选在相同测试中因 `--batch` 未识别而退出，锁定上游源码先成功完成七项请求，证明测试能够捕获原问题。源码完整性检查通过（243 项输入、121 个 vendor 包、4838 个实现文件）。
- 汇总见 `dm-offline/build/tests/r05-maintenance/verification.json`，专项见 `build/tests/r05-verified-final/verification.json`，修复前证据见 `build/tests/r05-before-final`。候选为 `build/tests/r05-maintenance/sdk`，复用 R04 候选的已验证 runtime 和已发布 SDK 的未修改资源；不改 native runtime、VM/ABI/平台/档位。bootstrap 入口通过维护源码验证，未重新发布 bootstrap 二进制；未运行完整 tools/八组验收或设备/Flutter 全流程。已清理本轮解包资源、重复编译目录和测试产物，保留候选及小型证据；dist 未修改。

## JIT 能力补充复核（2026-12-04）

R05 候选的十九次禁网探针确认：普通 JIT、断言、Isolate.spawn、Kernel/JIT snapshot 训练与执行可用；VM Service/observe 被拒绝，Service.getInfo 无服务。直接源码及 file-run 禁用 mirrors，但同一 JIT 执行 Kernel、JIT snapshot 和按包名缓存运行时基础反射成功，因此修正 R11 中把反射统一视为底层能力缺失的说法。Isolate.spawnUri 加载 .dart 缺少运行时前端，加载 .dill 成功。现有 DAP/DDS 对接的是 Profile AOT，不能证明 JIT 调试/热重载已恢复。详见 [JIT 状态复核](JIT-CAPABILITY-STATUS.md)。本轮只复核及更新文档，未修复 R11 或其他待 review 项。

## R06 修复（2026-12-04）

- 底层 dart2wasm 不再无条件前置 platform：按锁定上游选项声明解析 token，只有 platform/libraries-spec 均未提供时补 SDK 默认 platform。等号/分离传值、重复同项、URI、空格路径、选项值中类似选择器的字符串以及 -- 后的位置参数都按原 parser 边界处理；无效选项/缺值交回原 parser 报错，不吞掉显式双项冲突或将无效路径回退到默认 SDK。
- 补充上游复核：dartdev CompileWasmCommand 本身先选普通或 standalone platform，后追加 -E。因此标准 dart compile wasm 的 -E--libraries-spec 仍应报互斥错误；这不是 R06 遗漏。重复 -E--platform 仍保留最后值。R08 日志/dry-run/显式优化器选择未在本轮更改。
- 新增默认 tools 专项 verify_wasm_sdk_options.dart，以锁定 dart2wasm 源码在同一 dm 执行为基线，实际从 libraries-spec 编译 SDK 源码并检查 Wasm/JS runtime。负例逐项对照原 parser/compiler 的退出码与诊断，另验标准 CLI 普通/standalone、显式 platform 覆盖、进程内 Binaryen 优化及延迟模块。测试禁网并禁止独立 SDK helper；Node 为可选参数，默认测试不新增外部 runtime 依赖。
- 验证：专项 53 项及既有 compile 68 项全部通过；专项中 11 个 JS-hosted 产物使用本地 Node v24.14.1（--experimental-wasm-exnref）实际执行，standalone 只验证编译产物。旧 R05 候选在锁定上游源码成功编译/运行之后，同一个有效 libraries-spec 用例退出 64，确认新增测试能捕获原缺陷。源码完整性检查通过（244 个维护输入、121 个 vendor 包、4838 个实现文件）。
- 证据：build/tests/r06-maintenance/verification.json；专项 build/tests/r06-verified-final/verification.json；修复前 build/tests/r06-before-final/verification.json；既有回归 build/tests/r06-compile/verification.json。候选 build/tests/r06-maintenance/sdk 复用既有 R04 runtime 及发布资源，仅重编工具，不改 native runtime/VM/ABI/平台，不发布 SDK。已清理本轮恢复的 bootstrap、重复编译目录和测试临时产物，保留候选及小型证据；未运行完整 tools/八组验收或 Flutter/设备全流程。


## R07 修复（2026-12-04）

- SDK wrapper 原样转发全部参数，C host 按锁定原版 AOT runner 的参数边界定位首个脚本；只有当前 SDK 规范路径中的六种服务文件映射到链接实现。相对/空格/符号链接路径可用，外部同名 AOT 文件和无效文件继续交给原版加载器，不扫描脚本之后的参数。
- 新增 driver-only `0008` patch，可选回调缺省为空，仅提供已链接 dm 程序的 snapshot data/text。前置 VM/runner 参数由原版 CLI 完整解析、应用、启动及关闭；不再由 dm 宿主直接启动服务而忽略 VM flags。原版不支持的 `--` / 分离 VM 选项值及非法参数仍由原 runner 拒绝，不新增自定义解释规则。
- `dm dart`/dartdev 已启动后识别服务时通过 execv 替换为同一个 dm，保留 PID、stdio 和环境，进入原 AOT runner；保留 dart CLI 的参数错误诊断/退出码。LSP、缓存编译及 resident 前端工厂完整保留上游 runner argv，SDK 服务执行协议中的 packages/system-isolate/script URI/退出清理配置一并保留。R13 其余顶层分流、compile 与 DART_ROOT 语义不据此宣布完成。
- 不改公共 runtime C API、VM/目标 runtime、ABI、平台或档位，不增加 VM 副本。仅在生成的原生 driver 源码副本应用 patch，构建结束恢复源码；正常源码构建和 --reuse-native 均重建该 driver，离线断点输入纳入维护脚本，避免复用旧 driver。锁定原始源码归档、发布 SDK 与 bootstrap 归档保持原样。
- 新增默认 tools 专项 `verify_snapshot_vm_options.dart`：真实用户 AOT snapshot 的原版 runner 基线、六种 SDK 服务、五种入口、未知 VM 参数、重复参数、路径/参数边界、普通同名文件、runner depfile/退出清理及实际前端 GC 行为；既有服务测试另验真实 LSP/DAP/DTD/MCP/DDS 传输。专项禁止网络和独立 SDK helper。原版 CLI 基线使用同物料已链接 driver 的普通 AOT 加载路径，不是独立原版 SDK 二进制全量对照。

- 最终验证：R07 专项 87 项、真实服务传输 38 项、既有 compile 68 项、前端 22 项均通过；patch 回归 12 项通过，离线恢复测试 20 项完成（按环境跳过 1 项）。真实前端编译在 `--verbose_gc` 下输出 Scavenge 并产出有效 Kernel，后置 `--no-verbose-gc` 可关闭日志，证明参数作用于实际服务 VM。修复前 R06 候选在同一专项成功完成真实用户 AOT 基线之后，遇到有效 VM 参数前缀的 SDK 服务以 255 加载失败，确认测试可捕获旧缺陷。
- 离线源码完整性覆盖 247 个维护输入、121 个 vendor 包和 4838 个实现文件。实际仅重建原生 AOT CLI driver 和 dm 工具，driver-only 离线重建成功，未重新编译 VM；正常源码构建接线和 --reuse-native 恢复/失效路径均已更新，但未执行一整套 --reuse-native SDK 发布流程。
- 汇总见 `build/tests/r07-maintenance/verification.json`；专项 `r07-snapshot-verified/verification.json`，既有回归 `r07-services-complete/`、`r07-compile-final/`、`r07-frontend-final/`，修复前证据 `r07-before-final/`。候选位于 `build/tests/r07-maintenance/sdk`，不代表新发布版本；已发布 dist 全部清单文件重新核验无变化。本轮恢复的 bootstrap、重复编译及测试二进制/缓存已清理，只保留候选和小型记录。未运行完整 tools/八组或 Flutter/设备全流程，R11 的 JIT 调试等缺口保持待 review。


## R08 修复（2026-12-04）

- Wasm 包装器直接复用锁定上游 `generateWasm`，恢复 verbose 配置、dry-run 的诊断抑制、CFE 编译错误与崩溃文本/输出流/退出码。仅更换默认 optimizer 的执行函数，不再复制 main 的结果映射、优化参数与 source-map 处理。CFE 外的 optimizer/IO 异常按原版未捕获异常的形式输出 stderr、返回 255，避免被 dm 顶层改为 1；调用栈因集成入口不同不要求逐地址相同。
- 新增 `0009-linked-wasm-io.patch`，为原 generateWasm 和 IO manager 提供逐次调用的可选注入；未传入时仍使用原始逻辑和 Process.run，无全局 hook。原始归档、vendor 原始文件指纹保持不变。
- 默认继续调用已链接 Binaryen，不查找 PATH 或释放独立优化器；用户显式提供 `--wasm-opt` 或 `dart compile wasm -E--wasm-opt=...` 时，按上游 URI/路径、参数、输出捕获和失败语义执行指定程序，不自动下载、不因路径错误回退内置实现。复用上游 Pool，显式外部优化器的 `--wasm-opt-process-limit` 在延迟模块中实际限制并发；默认进程内调用保持同步。
- 新增默认 tools 专项 `verify_wasm_tool_behavior.dart`，使用锁定原 main/default IO 作为基线。测试 stdout/stderr、dry-run、不合法源码、真实损坏 platform 导致的 CFE crash，以及临时显式优化器的逐参数记录、真实 Binaryen 优化、路径/URI/重复项、source-map URI、save-unopt、错误退出/stdout/stderr、缺失路径、不运行 opt、延迟模块并发和默认内置路径。测试禁网并禁止独立 SDK helper；临时优化器仅调用同一 dm 的 wasm-opt，Node 仅作可选执行验证。

- 最终验证：R08 专项 52 项、R06 专项 53 项、既有 compile 68 项通过；R08 中 5 个普通产物、R06 中 11 个 JS-hosted 产物使用本地 Node v24.14.1（--experimental-wasm-exnref）实际运行。真实延迟编译产生 4 个模块，指定并发 1/2/-1 时观测最大同时执行数分别为 1/2/4。默认内置优化器在禁用独立工具且 PATH 被无效 wasm-opt 替换时仍成功。补丁回归 12 项通过；离线恢复测试 20 项完成（按环境跳过 1 项）；源码完整性通过（249 个维护输入、121 个 vendor 包、4838 个实现文件）。
- 修复前 R07 候选在新增专项的 dry-run verbose 流对照失败；优化器单独专项在上游成功执行外部程序后，确认旧候选未调用指定优化器。证据分别在 `build/tests/r08-before-diagnostics/` 与 `r08-before-optimizer-final/`；最终专项 `r08-behavior-verified/verification.json`，关联回归 `r08-r06/`、`r08-compile/`，汇总 `r08-maintenance/verification.json`。
- 候选为 `build/tests/r08-maintenance/sdk`；不改 VM、native runtime、ABI、平台/档位，不发布 SDK。为维护构建恢复的 AOT driver 与 R07 哈希完全相同；已发布 dist 的 1118 项清单/主程序核验无变化。已清理本轮 bootstrap、重复编译目录和测试缓存/二进制，保留候选与小型记录。未运行完整 tools/八组、浏览器延迟模块加载、Flutter 或设备全流程；R09/R11 等其余问题不据此关闭。

## R09 修复（2026-12-04）

- compile 各格式继承锁定上游命令的 parser、选项元数据、默认值、帮助及 UsageException；删除手写叶子 parser 和 runLinkedCompile 的二次解析。顶层仅保留先前实验参数转发边界，未扩展 R13 的其他 VM flags 归属。
- kernel 直接保留原 CompileKernelSnapshotCommand.run/generateKernel 流程。0010 patch 仅为 generateKernelHelper 增加默认 null 的进程启动回调；dm 将其指向同一 dm 的 gen_kernel 子进程，原参数生成、stdout/stderr 捕获与错误处理不变，finally 清除回调。没有解包或执行独立 SDK 编译器。
- exe/aot-snapshot/wasm 使用上游 handleRecordedUses；JS 保留原 CompileJSCommand 的前置判断。当前 Dart 3.14.2 已默认启用 record-use，不能额外要求实验开关；测试另通过上游可替换 Runtime seam 验证未启用时的拒绝分支。JS 后端本身对 recorded-uses 的不支持保留原错误，不擅自改写原工具参数。
- 恢复缺失/多余入口、缺失文件、输出不可写、已废弃 null-safety 参数的原校验次序/信息/流，以及 Wasm 成功 Generated 信息、standalone 使用说明；dry-run/失败不输出成功信息。
- JIT 训练通过同一 dm 的链接 JIT 子进程执行并沿用上游 runProcess 的子进程与逐行输出行为；正式 depfile 由训练 VM 在成功结束时写出。源码前端的依赖清单只存临时目录，训练成功后保留 VM 内容并合入源码、静态 import、包依赖，不保留已删除的临时 Kernel。非零退出/异常不改写既有 depfile，输出路径转义沿用上游空格/反斜杠规则；depfile 打开失败发生在训练之后并保留 VM 的退出码。
- 新增 verify_compile_contract.dart 接入默认 tools：使用锁定原 DartdevRunner/CompileCommand，仅重定位 SDK 路径和启动器，逐字比较参数校验/帮助/输出、Wasm 成功提示，并验证真实 JIT 训练时机、失败、静态及包依赖、动态 Kernel isolate、depfile 转义和快照执行。原工具源码没有改写命令流程，仍不是独立原版 SDK 二进制对照。
- R08 候选在新增 preflight 文本、Wasm 成功输出、JIT depfile 时机测试中分别失败，证明测试能检出旧行为。维护候选为 build/tests/r09-maintenance/sdk，最终证据见 build/tests/r09-maintenance/verification.json。未发布 SDK；R11 的动态 .dart frontend/VM Service 能力缺口、R12 目标及其余 review 项不据此关闭。

- 最终候选 `11ae352bc756d900622994303f8ab51bbb04baed5c7eb9dc7cbd9e81223a016b`：R09 专项 187 项、主测试组 import 入口 14 项、compile 68 项、原版选项 38 项、Native Assets 53 项、R06 42 项、R08 42 项全部通过，共 444 项。补丁 12 项及离线恢复 20 项（跳过 1 项）通过；源码完整性覆盖 251 个输入、121 个 vendor 包、4838 个实现文件。Wasm 本轮未使用 Node，仅验证编译/优化/诊断与模块调度。
- 已核验发布 SDK 全清单和主程序哈希未变；清理约 6.55 GiB 逻辑大小的本轮解包资源、重复编译/测试产物及中断测试缓存，保留候选、JSON/日志和源码依赖清单。清理后启动/帮助检查通过，没有留下对临时 bootstrap 的资源依赖。


## R10 关闭与回归（2026-12-04）

- 复核确认 R04 已把解析后的 runPackageName 直接传入 DartNativeAssetsBuilder，完成 build/link hooks 和打包；后续 source-only Compiler/Project 只处理源码及 package_config，不再选 hooks 图。因此无需给公共 BuildRequest 增加根包参数，也不把 dm 专属 hooks 限制扩散到原工具。原清单中“未进入 BuildRequest”本身已不构成功能缺陷，本轮没有新增运行时行为修改。
- 根包选图遵循锁定上游：显式值优先于入口所属包，bin/lib 入口排除 dev 依赖，test/ 和包外入口包含所选根包的 dev 依赖。path.canonicalize 仅规范化路径文本，不解析符号链接；同一个文件经 bin/lib 下符号链接路径访问与直接经包外真实路径访问时，dev 图可能不同。这是上游规则，不能自行改成物理文件归属规则。
- 新增默认 tools 专项 verify_cli_root_package.dart：离线 Pub workspace 的两个根包、传递依赖、各自 dev 依赖及无关 workspace 依赖；每例清理 hooks 缓存，核对上游图、实际 build/link markers 和 bundle/lib 精确清单。覆盖推断/显式根包、符号链接 bin/lib 的两种路径拼写、普通 bin、test/、同一包外入口切换根包、显式根包覆盖入口所属包及包外缺失根包诊断。所有成功产物实际执行 @Native、Isolate.run，并搬移后从 / 再运行。测试禁网，SDK wrapper 分派同一 dm。

- 最终验证：R10 专项 65 项、既有 Native Assets 53 项、CLI bundle/install 71 项，共 189 项通过。临时源码变异丢弃显式根包后，正常推断场景先通过，第二例以实际选择 root B 的 build markers 失败，证明测试可捕获根包丢失；这份变异未进入维护源码。默认 tools 入口和汇总已接线、import 编译通过；未跑完整 tools/八组或 Flutter/设备流程。
- 沿用 R09 候选 `build/tests/r09-maintenance/sdk/bin/dm`，SHA256 `11ae352bc756d900622994303f8ab51bbb04baed5c7eb9dc7cbd9e81223a016b`，38 个维护 bin/lib 源码与既有构建工作区一致。完整性检查 252 输入/121 vendor 包/4838 实现文件通过，已发布 SDK 1117 清单文件及主程序哈希未变。汇总 `build/tests/r10-maintenance/verification.json`，专项 `build/tests/r10-root-final/verification.json`；已清理约 3.91 GiB 本轮 bootstrap、测试物料及临时缓存，保留候选和小型证据。未发布 SDK。

## R11 修复（2026-12-04）

- 宿主 JIT 使用上游 GN release（优化、非 Product、非 C++ Debug）配置，保留原 VM Service、调试器与 Perfetto；将锁定版本的非 Product platform、Kernel service 和 core snapshot 静态嵌入同一模块，不下载或解包独立工具。VM 源码不改，移动端/业务 AOT runtime、ABI 与 Flutter Release 目标不变。
- 原版 VM 直接接收源码/Kernel/snapshot，移除包装层的 no-support-mirrors、Product define、调试参数拒绝与临时源码预编译。dartvm 先于工具 AOT VM 启动；dartdev 完成 hooks/包解析后 execv 同一 dm，保持 PID、stdio、环境及参数，不在活动 AOT VM 内初始化第二份 JIT。
- JIT snapshot 恢复完整上游 CompileJitSnapshotCommand 训练逻辑。0011 的默认空回调仅重定位子进程为同一 dm 的 dartvm；不再手工编译临时 Kernel 或合并 depfile。依赖清单、训练失败、输出转义与诊断由原 VM 负责，也支持训练中和快照运行时动态加载源码 isolate。
- 0011 另提供默认空的 DAP 宿主 argv 前缀；默认 launch 在同一 dm 前加 dart 命名空间，显式 customTool 保持原行为，终端与 test adapter 同步适配。缓存版本升级为 dm-linked-jit-v3，避免读取旧 JIT 策略缓存。
- 默认源构建和 --reuse-native 都接入新 JIT 构建；core 使用完整 Stage1 的 Profile backend（最小种子不带该后端）。native 准备工具由 Stage1 先 AOT 编译再运行，绕开第一阶段的旧 JIT 源码入口；续建将 JIT helper、vendor 元数据纳入原生输入。旧 from-dart 模块在链接前明确报错，避免进程反复重启。恢复资源使用写时替换，避免修改 bootstrap 硬链接源。
- 专项回归 verify_jit_capabilities.dart 接入默认 tools：直接源码、run file/package、Kernel、JIT snapshot 的反射与断言，源码 isolate 的包依赖/错误传播，data URI，实际 VM Service、源断点/单步/帧内求值/热重载、CPU 样本与应用时间线，真实 JIT 的 DAP launch/attach，以及自动 DDS。外部网络禁止，调试仅使用本机回环；默认 DDS 使用现有同 dm 的 shell dispatcher。
- 汇总与实际候选哈希见 build/tests/r11-maintenance/verification.json；旧 R09 候选在同一反射回归上失败，记录在 before.log。当前维护候选为 build/tests/r11-maintenance/sdk；未发布新 SDK，不把专项覆盖等同于所有原版参数/平台的全量兼容。
- 最终候选 SHA-256：`ec947d8f2031acaa510d520e9b1dbe9097a20d4dc8e55f2d42257156316daff7`。R11 26、编译契约 187、原选项 38、服务 38、compile 69、frontend 22、Native Assets 53、run/analyze 70，共 503 项通过；patch 12、Python 23（跳过 1）。源码完整性 255 输入通过；旧种子到完整 Stage1、Profile backend、prepare.dart AOT 编译和布局/输出探针通过。已清理约 11.82 GiB 中间产物，候选清理后 version/dart version/run help 通过，dist 1117 文件与主程序哈希不变。未执行完整 tools/八组、全部 native 目标重建或 Flutter/设备流程。


## R12 修复与底层能力边界（2026-12-04）

- `compile exe/aot-snapshot` 与 `build cli/install` 统一使用原版目标类型和当前宿主缺省值，不再分别固定 `arm64` 或维护 macOS/Android 的入口白名单。重复 OS/arch 由原 parser 决定，省略的项使用上游宿主值。
- `aot-snapshot` 按 SDK 清单中的 Release CLI 后端选择平台，不要求目标 runtime。恢复已有 Linux arm64 后端；已有 Android/iOS 后端也可生成快照，属于 dm 的既有后端扩展，不新增 VM 配置或工具链。原生 dispatch 已能选择 Linux CLI，本轮无需修改原生代码。
- exe/bundle 除后端外还需要相同目标 ABI 的 `libdm_runtime.a`、归档文件和现有可执行链接支持。Linux arm64 只有后端，OHOS musl runtime 不能当成 Linux glibc runtime 使用；iOS 后端可生成 snapshot，但原版 exe/bundle 不借此承诺 iOS 可执行交付。预检发生在 hooks/编译和删除 bundle 输出之前；不下载缺失资源、不生成假的成功产物。
- sanitizer 重新核对上游：Dart 3.14.2 在当前 macOS 宿主仅允许 `none`，exe 也始终只允许 `none`。asan/msan/tsan 的拒绝由上游 parser 完成，退出码/文本与原版一致；install 原版没有 sanitizer 选项，同样保持原诊断。并没有新增 sanitizer runtime。

| 目标 | 上游 macOS arm64 交叉目标规则 | 本 SDK 已有 Release 后端 | 本轮 aot-snapshot | 本轮 exe/build cli |
| --- | --- | --- | --- | --- |
| macOS arm64 | 本机 | 有 | 支持 | 支持 |
| Linux arm64 | 支持 | 有 | 支持 | 缺少 Linux runtime |
| Linux arm/x64/riscv64 | 支持 | 无 | 缺少后端 | 缺少后端和 runtime |
| Android arm64 | 上游 cross 集合不含；dm 扩展 | 有 | 支持 | 支持 |
| iOS arm64 | 上游 cross 集合不含；dm 扩展 | 有 | 支持 | 缺少 executable linker；dm c-archive 路线保留 |
| 其他 x64/Windows 等 | 由上游宿主/交叉规则决定 | 无 | 不承诺 | 不承诺 |

上述包装层缺陷已修复；**完整原版交叉编译覆盖仍存在底层物料缺口**。新增 Linux glibc runtime、其他架构后端或 sanitizer 归档不属于本轮自动扩展范围，继续单独评估。dm 公共 API、业务 runtime、C API/ABI 和 Flutter Android/iOS 真机 arm64 Release 范围保持原约定。

新增 `verify_native_targets.dart` 接入默认 tools 组，对照锁定上游目标解析与命令 parser，并检查真实快照、宿主执行、Android bundle 链接、install、预检错误和输出保护。原版源码对照不代表独立官方 SDK 二进制全量验收，跨平台产物格式/链接也不替代设备执行。最终测试结果与维护候选见 `dm-offline/build/tests/r12-maintenance/verification.json`。


R12 最终验证：目标专项 107 项、编译参数 38 项、build/install 71 项、Native Assets 53 项、compile 69 项，共 338 项通过；上游 patch 12 项通过，离线恢复 23 项（跳过 1 项）完成。静态分析无问题，源码完整性覆盖 257 个维护输入、121 个 vendor 包、4838 个实现文件。新测试在旧 R11 候选的 Linux snapshot 正例失败（128），最终候选通过四平台 snapshot 生成、宿主执行、Android bundle 链接、install、六组目标失败输出保护及缺资源预检。首次专项因测试包遗漏 executables 声明在 install 处失败，补齐 fixture 后完整重跑通过，无对应实现改动。

候选 `build/tests/r12-maintenance/sdk` 的 SHA256 为 `abf1423a6287b5d3baa578bcd9f07541b1ee82404bad53958342553c9dfd6540`。十份业务 runtime 归档与 R11 候选完全相同，dist 的 1117 项清单文件及主程序核验无变化。已清理本轮约 4.23 GiB 逻辑大小的解包资源、重复编译和测试缓存，保留候选/小型 JSON 与日志；清理后版本入口和 Linux snapshot 实际编译通过。未执行完整默认 tools/八组、全目标 SDK 发布、Flutter 或设备测试。

## R13 修复（2026-12-04）

- 新增 original_dart_arguments.dart，按锁定 Dart 3.14.2 原生驱动的识别表与扫描规则分流。保留顶层/命令后 VM flags、长短拼写、前缀匹配、重复顺序、analytics 特例、`--version` 的终止条件、`run --` 及 `-e`/`-P` 的分离值边界。`--version compile --help` 现在显示 compile 帮助，不提前退出为版本信息。
- 删除 _LinkedDartdevRunner.parse 的 packages/experiments 自动补入及 compile 例外，删除 _LinkedRunCommand 的第二次 VM 参数收集与 runDartProgram 的参数改写。顶层 `--packages` 紧接原命令转发；在 compile 组不支持时保留原用法错误。顶层 define 由执行 VM 持有，不擅自变成编译器 define。原驱动未转发的选项不因 Dartdev parser 接受而额外送进 VM。
- 已存在文件/认可 URI 直接 execv 同一 dm 的链接 JIT，原始 argv 和环境完整保留，不经 `_dm-file`/Dartdev 生命周期；规范 SDK AOT 服务仍走 R07 的原生 AOT runner，完整前置参数回归保留。data URI 的直接执行能力属于 dartvm；本锁定版本 dart native driver 将 data: 识别为未知命令，旧 R11 测试已纠正入口。
- DART_ROOT 的设置请求本身来自上游 runDartdev，原 `setenv(..., 0)` 不覆盖已有值。dm 原先采用 overwrite=1 并在 pub 平台层强设根目录，现改为上游非覆盖语义。Dartdev 未设置时补 SDK 根目录，已有调用者值保留；直接文件不补。telemetry 的显式更新仍按原先 unset/set 协议工作。
- 新增 original_dart_driver.py，从校验过的离线 Dart 源码归档取原 C++ 参数扫描与注册宏，编译小型无 VM 参考程序。替身仅为 OS 文件存在检查、argv 存储、日志和容器；环境 callback 在原 VM callback 之后不可达。verify_dart_driver.dart 对照该原生程序，并对照原 DartdevRunner 的帮助/诊断及原链接 VM 的参数拒绝，实际运行 JIT/Kernel 检查常量、断言、环境、PID 和应用参数。加入默认 tools 组；修正旧 run/analyze 测试中与该锁定版本冲突的预期。

候选、最终测试计数与清理记录见 `dm-offline/build/tests/r13-maintenance/verification.json`。同版本源码参考不等于独立官方 SDK 二进制全量验收；保留 R12 底层目标物料缺口，R14/R15 尚未关闭。业务 runtime、C API/ABI、FM 平台范围不变，未发布 dist。

R13 最终验证：新增专项 234 项（其中 201 组与原 C++ driver 对照），run/analyze/globals 70、JIT 能力 26、SDK 服务 VM flags 87、编译契约 187、Native Assets 53，共 657 项检查通过。全部使用同一个最终候选；断点、热重载、DAP、DDS、源码/Kernel/JIT snapshot、hooks 与真实常量/断言/环境/argv 验证均保留。旧 R12 候选在新增 `--version compile --help` 对照中失败，原生解析参考预期是 compile 帮助，实际却提前输出版本。文件名的 #/?/percent 存在性判断按原生 URI decoder；后续原版 CFE 自身的 URI/文件限制及诊断同样保留，不保证所有名字都能成功编译。

上游 patch 12 项、离线恢复 23 项（跳过 1）通过，静态分析无问题，源码完整性覆盖 260 输入、121 vendor 包、4838 实现文件。最终候选 `build/tests/r13-maintenance/sdk-final` 的 SHA256 为 `f64c99e821d82418279f71bc531b0c9d6dba44bcf1d429c70688adbf48bc767c`。十份业务 runtime 归档与 R12 完全相同，dist 的 1117 项文件及主程序哈希未变。已清理本轮约 5.31 GiB 逻辑大小的解包 bootstrap、重复构建/候选和测试缓存，保留最终候选及 JSON/日志；清理后版本、命令参数顺序、Unicode 源码、Kernel 编译和执行五项检查通过。未执行完整 tools/八组、完整 SDK 发布、Flutter 或设备流程。


## R14 修复（2026-12-04）

- 移除 0001 中 DocCommand 的自写 generateDocs/zone/error patch，恢复锁定 DocCommand 与 Dartdoc.executeGuarded 原执行链，包括 runtimeStats、进度监听、print zone、带版本/脚本名的 stderr 失败前缀和 1/255 退出码。SDK 目录形式的资源在命令返回后仍可用；实际 HTML 生成与配置为 error 的未解析文档引用分别验证成功/失败流程。
- compileJs 分开 raw 与 Dartdev 身份。只有 `dart compile js` 补入上游 `cfe-invocation-modes=compile` / `invoker=dart_cli`；raw `dm dart2js` 保留原快照的未标记调用检查，使用该底层入口时需显式 invoker。SDK 数据路径只负责默认发现，调用者的重复选项仍按原顺序解析。原来的共享适配会把 raw 调用错误地标为 Dart CLI 并成功编译，新测试能在 R13 候选上复现。
- DDC 不再前置显式 summary/libraries-file。0012 仅在原 getSdkPath 添加默认 null 的嵌入位置，原 resolvedExecutable 环境变量继续优先；显式 summary 自己推导 libraries.json，compile-sdk 不被偷偷加入 summary，@file/batch/worker 参数仍由原流程合并。链接 DDC 的未捕获异步异常保留独立工具的 255 退出码，不再由 Dartdev 转为 1。
- analysis-server 的 sdk/dart-sdk 缺省补入没有确认同类缺陷，保留实现；专项以临时 SDK 库中的新符号验证真实解析位置、别名优先级和重复值。两种名称同时提供时原 Driver 优先 dart-sdk，不把它改为全局“最后出现者优先”。
- 服务识别不再先用传入 basename 过滤；Dart 与 native host 均按原 POSIX UriToPath 规则处理 file:///、percent 字节及字面 #/?，再比较标准 SDK 文件身份。允许同一服务的改名符号链接，外部同名文件仍走原 snapshot 路径。只改路由，不改变 runner VM flags、VM 数量、业务 runtime 或 C API/ABI。
- `verify_tool_details.dart` 纳入默认 tools，在禁网/禁止独立 SDK helper 沙箱下比较锁定源码入口与候选，并验证真实 JS、HTML、DDC batch、SDK 分析协议及服务启动。不是独立官方 SDK 二进制的全量兼容证明。旧 R13 的 raw JS、DDC 显式 summary 推导、doc 错误前缀及旧 host 的改名服务均有失败证据。

最终候选、验证数量和清理记录见 `dm-offline/build/tests/r14-maintenance/verification.json`。本轮使用当前维护入口源码生成 native host，避免让旧维护候选内嵌的 host 生成器遗漏新路由；离线正式两阶段流程仍保留。未发布 dist，R12 底层资源缺口与 R15 测试基线范围继续保留。


R14 最终验证：专项 99、compile 69、服务 38、SDK snapshot VM 参数 87、原生驱动参数 234、run/analyze 70、编译契约 validation 140，共 **737 项检查通过**，全部对应同一最终候选。patch 12 项、离线恢复 23 项（跳过 1 项）通过；静态分析无问题，完整性检查覆盖 262 个维护输入、121 个 vendor 包、4838 个实现文件。十份业务 runtime 与此前候选完全相同，dist 1117 项清单和主程序未改。

最终维护候选 `build/tests/r14-maintenance/sdk-verified/bin/dm` 的 SHA256 为 `c044b9688315421937af2727d51b6ba4e243c033e0f649bb6e7a9b090eb20828`。已清理本轮约 4.71 GiB 逻辑大小的资源、重复候选、编译和测试缓存，只保留最终候选及小型报告/日志。原上游源码对照未使用独立官方 SDK 二进制；未执行全部默认 tools/八组、SDK 发布、Flutter 或设备构建。

清理后另通过 9 项冒烟：版本、raw JS invoker 检查、JS/Kernel 编译与执行、HTML 文档生成/失败状态，以及两条工具路径上的改名服务 URI 启动。见 `post-clean-verification.json`。


## R15 测试基线修复（2026-12-04）

- 新增 `prepare_original_tool_baseline.py`，从哈希校验后的锁定离线归档恢复 **138 份未经补丁修改的 Dartdev/dart_style lib 文件**；独立 package_config 指向这些源码，保留逐文件哈希、归档 revision/哈希及共享依赖说明。不调用 dm 的 Dartdev 替代子类，不把 SDK 分派脚本当作官方二进制。
- 新增默认 tools 专项 `verify_original_baselines.dart`，直接执行原 DartdevRunner/formatter，对照 analyze 的有效输入、错误、警告开关、machine/JSON、重复选项，以及 format 的输出/写文件/检查模式、重复选项、两种 stdin-name、语法失败、缺失文件、帮助和非法参数；同时对照 compile/build cli 帮助及非法参数。退出码、stdout、stderr、文件修改结果逐项精确比较，正例还必须实际成功。比较器自身验证退出码、流归属、换行/中文及文件变化不能被忽略。
- `verify_command_aliases.dart` 明确只证明 dm 路由一致性和 dm 产品工作流；命令观察与真正断言分开，失败时写入 passed=false/complete=false。`verify_compile.dart` / `verify_cli_bundles.dart` 标为产物执行测试；x64 后端和 Linux glibc runtime 缺失明确是当前 SDK 能力，不能据此推导上游禁令。AOT 断言等旧禁令已由 R03 等前序修复改为正例，本轮再次实际验证。
- `verify_tools.dart` 默认执行新上游专项并检查报告类别，分别聚合上游、别名及产物证据。R01–R14 的前端、batch、VM flags、编译参数、hooks、JIT、目标、JS/DDC/doc 专项继续作为各自范围的基线；不以一次别名/产物绿灯宣布全部原 CLI 等价。
- 故障注入：临时共享 format 包装层为 canonical 与三个 alias 同时增加错误 stderr，四条路线仍完全相同；新上游专项在第一个 format 对照处正确失败，记录退出码 255 与 passed=false，证明可以拦住自比较漏掉的共享回归。该包装层只在 build 测试目录中存在，不修改实现/成品。

基线边界：使用原始命令源码，但仍共用当前 VM、analysis 服务、SDK 资源及其他锁定依赖；不是独立官方 SDK 二进制对照，也不穷尽全部组合。R12 物料缺口、设备运行范围与 SDK 发布状态不因本项测试修复而改变。


最终验证：新上游源码专项 45 项、别名/产品 44 项（57 条命令）、compile 69 项、CLI bundle 71 项、AOT 断言 90 项、目标能力 107 项，合计 **426 项检查通过**；共享 format 故障注入按预期被上游专项拒绝。静态分析与 264 输入/121 依赖包/4838 实现文件完整性检查通过。汇总为 `dm-offline/build/tests/r15-maintenance/verification.json`，负例为 `r15-negative-shared-adapter/verification.json`。全部复用同一 R14 候选 `build/tests/r14-maintenance/sdk-verified/bin/dm`（SHA256 `c044b9688315421937af2727d51b6ba4e243c033e0f649bb6e7a9b090eb20828`），本项未重编工具或 runtime；十份业务 runtime 和 dist 的 1117 文件清单保持一致。未重跑整个默认 tools/全部验收组、Flutter/设备构建，也未发布 SDK。验收后清理本项生成的 reference snapshot、原始源码副本、fixture、安装缓存及编译产物，仅保留可删除报告/日志。


### R15 默认 tools 漏项补正（2026-12-04）

用户在完整离线构建中发现 `verify_tools.dart` 仍把 `dart run --define value --packages path` 视为成功。此前 R13 驱动/run 专项已恢复锁定原版的参数分流，但 R15 只跑了分组专项，遗漏默认聚合器自身的这条旧断言。当前修正为退出 255 / `Unrecognized flags: define`，另加 bare `--packages path` 的 255 / `Unrecognized flags: packages`，并用 `--define=DM_OPTION=separate value` + `--packages=path` 实际成功输出作为正例；不修改原工具参数分流实现。前文 426 项仅是当时已跑的专项结果，不代表默认 tools 完整通过。

完整 tools 复核又发现顶层 `--verbose compile wasm --help` 的旧断言：native driver 消费顶层 verbose 后本来应输出普通帮助，不能要求隐藏的 `--extra-compiler-option`。现分别断言顶层 verbose 不泄漏到 Dartdev、`help -v compile wasm` 才显示隐藏选项，并在 `verify_dart_driver.dart` 加入这两种帮助及 bare define/packages 组合的原始源码对照。两项均为测试预期修正，SDK 实现不变。

继续复核发现 `verify_exe_compatibility.dart` 仍预期原版 `--extra-gen-snapshot-options=--optimization_counter_threshold=50` 返回 254。R02 已恢复接受该原生 VM 选项；现改为直接 gen_snapshot/dartaotruntime 与 compile exe 产物实际运行比较，同时检查真正未知后端参数仍返回 254。修正后的 exe 专项 130 项通过。维护源码仅变更测试和输入哈希，未改实现。


补正最终验证：使用本次离线失败构建留下的 `build/sdk/bin/dm`，SHA256 `352e4edeb1bf459b41ca5ccd71d2a9e9d3b1b2d63ae2313d0a3dac03759a9310`，完成全部 tools 检查范围：33 个已配置子组 + 82 条直接检查，合计 2404 条记录通过。原生驱动扩展至 237 项，exe 专项扩展至 130 项，AOT 测试 39 项；静态分析、264 输入完整性与 diff 检查通过。执行方式为前缀实际运行、修正失败专项后重跑、后缀分组并行，同一 SDK 哈希校验；不是一次不中断的 verify_tools.main 全组通过。首轮失败日志与分段证据保留在 `dm-offline/build/tests/r15-tools-followup/`，汇总为其 `verification.json`。未重编 SDK/runtime、未发布，也未重跑全部八组或 Flutter/设备构建。正式构建可用 `./build.sh --resume --skip-version-check` 继续，受影响的测试由续建机制重新验收。
