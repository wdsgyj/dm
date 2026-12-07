# 最小 dm 与离线 SDK

2026-12-07 更新：公共嵌入接口已改为 [dm_api.h](DM-EXTENSION-API-DESIGN.md)，复用 Dart API；下文的旧会话/RPC 接口现为内部实现。归档产物改交付 dm_api.h、Dart 公共头文件及 dm_program.h。

目标交付采用 Dart SDK 的目录习惯。`bin/dm` 是唯一含工具实现的可执行文件；`bin/dmr`、`bin/dart`、`bin/dartaotruntime`、`bin/dartvm`、`bin/utils/gen_snapshot`、`bin/utils/gen_kernel` 和 `bin/utils/wasm-opt` 均为 shell 转发脚本；`dmr ...` 转发为 `dm run ...`，其他脚本转发为 `dm <工具名> ...`。`lib/` 保存 SDK 标准库及 Kernel 数据，`include/` 提供统一嵌入头和 Dart 公共头，`version`/`revision` 记录上游版本。

目录兼容与 CLI 完整兼容是两件事。目前支持的命令范围见 OFFLINE-AND-SDK-TOOLS.md；没有实现的 dartdev 命令不会因新增脚本而自动支持。

## 启动种子

`required/tools/bootstrap/dm` 是 macOS arm64 release AOT 最小编译器，当前约 94.5 MiB（99,069,536 bytes），包含业务/工具前端、macOS release gen_snapshot 原生命令、统一 C 核心和匹配 runtime，以及构建 macOS 原生程序所需数据。它可以独立对已解析依赖的 Dart 工程执行 `dm run build ... -target macos-arm64 -buildmode exe`。

种子不含 Pub、JIT、analyzer、formatter、JS/Wasm 编译器、Binaryen、移动端或 Profile 后端。额外保留前端和原版 macOS gen_snapshot CLI 入口；`dm gen_snapshot` 不解析选择参数，`dm run gen_snapshot` 仅支持 macos-arm64/release，供自举时生成 Kernel/core snapshot；没有额外复制或释放可执行工具。

维护者使用 `dm/tool/minimal.dart --dm <现有完整dm> --out <目录>` 制作种子；若输入为SDK产品dm，则需额外传 `--sdk <build/resources/bootstrap>` 提供自举归档。代码入口独立位于 `dm/lib/src/minimal.dart`，避免导入完整命令树。

## 离线构建顺序

`build.sh` 默认先尝试查询 Dart SDK 源码的最新稳定版本，对照 `required/metadata/upstream.json` 的版本与源码提交号，仅提示，不升级。`./build.sh --check-version` 可单独检查，无需构建工具链。查询整体最多等待 6 秒，失败不阻断构建；完全离线使用 `--skip-version-check`（可与 `--resume` 组合）。支持宿主标准代理设置，详细行为见[离线工程说明](../dm-offline/dm/README.md)。

1. 校验种子、依赖源码归档、依赖来源/离线配置、构建数据及工具锁；记录宿主工具版本。
2. 从现有源码归档还原121个依赖到build/vendor/，生成标准Pub workspace。workspace从离线包元数据生成完整可迁移的 package_config；最小 dm 使用该映射 和固定构建数据，编译完整 Stage1 dm。
3. 从归档还原固定 Dart/Git 身份和所有必需依赖源码，用宿主工具重建默认五目标双档 VM（含 OHOS）、八套 snapshot 后端、JIT、dartaotruntime driver、Binaryen。OHOS Native SDK 自动从环境变量和 DevEco 默认安装路径发现，无需传入任何值；缺少时报错并说明安装方法。所有 Dart 命令通过 Stage1 的进程内实现执行。
4. Stage1 使用新原生归档构建携带自举资料的 Stage2 dm。Stage2 再以 `-link-tools` 构建 SDK 产品 dm，生成中间产品 `build/sdk`。
5. 自动逐组运行与 `test/run.dart` 相同的全部八组默认校验（包括 OHOS）；成功后由 `tool/dist.dart` 在 `build/publish` 组装并移入 `dist/<构建日期时间>/dart-sdk/`。最终 SDK 的 package.json 保存文件哈希和校验摘要，详细记录在 build/metadata/distributions/；成功发布后自动删除 `build/sdk`，后续使用 dist 中的 SDK；失败时保留中间 SDK 以便排查，且不发布到 dist。

`./build.sh --reuse-native` 跳过第 3 步，复用锁定归档及同一源码锁/补丁下有校验记录的 OHOS 缓存，重新编译全部平台 C API 核心，用于快速验证 Dart 源码改动和两阶段自举。缺少 OHOS 缓存时明确报错，先执行 `./build.sh --resume` 完整构建；不会省略 OHOS。完整构建默认执行第 3 步。构建过程中不会下载依赖。workspace 阶段自动校验并解压 required/tools/bootstrap/resources.tar.xz；所有解包文件和临时目录都在 build/resources/。资源包省去两份重复 platform Kernel，解包时从 dart-sdk/lib/_internal 复制恢复；analyze_snapshot_api.h 和 dart_embedder_api.h 不作为预构建链接输入交付，源码重建时仍使用锁定上游源码中的头文件。

中断后使用 `--resume` 按阶段输入和产物 SHA-256 继续构建，复用未失效的自举、原生资源、SDK 和各验收组；开始全新构建时移走 `build/`。原生对象缓存延后到全部默认验收和发布成功后才清理。详见[断点续建](BUILD-RESUME.md)。

原始业务/工具源码可编辑；校验会将改动列入实际构建记录。外部源码、种子和构建数据仍强制校验。重建原生库的中间对象在 SDK 验收并发布成功后清除，保留源码、静态归档和日志。

`--resume` 在输入和归档校验匹配时直接复用完整 native 阶段，不重新进入 Ninja；native 阶段尚未完成时才进入原有构建系统继续增量编译。阶段记录位于 `build/metadata/resume/`，原生内部的命令模块复用记录仍保存在 source-build.json。首次使用新调度器、没有阶段记录的旧构建会保守执行一次。已发布且输入未变时可直接复用 dist 中的 SDK 身份，不重新组装或重复发布。

上游改动集中在 `dm-offline/required/patches/`，离线工程对应 `required/patches/`。Dart SDK 原始锁定归档保持不变，工具适配 patch 应用于生成的 vendor 副本，OHOS GN patch 应用于原生源码构建副本；Binaryen 的一份 patch 在构建副本中将 wasm-opt 两条成功退出路径改为返回。manifest 固定提交、应用顺序及 patch/原文件/结果文件哈希，构建自动检查与应用；源码漂移即失败。独立适配、生成配置和升级清单见该目录 README。`--reuse-native` 跳过上游原生源码构建，但 workspace 仍会应用当前 Dart 工具 patch。

## Runtime 原生符号

Profile 和 Release runtime 都采用优化构建，并在静态归档内保留原生 DWARF；统一 C 核心使用 `-O2 -g`。静态归档不预先去掉调试信息，最终链接后才分离和裁剪符号。

Apple 宿主最终链接 App/可执行文件后生成匹配 UUID 的 dSYM，Android 宿主生成匹配 build ID 的 ELF 调试文件。静态库尚没有最终加载地址，因此一份预先生成的 runtime 符号文件不能替代每个最终映像的符号文件。接入 C 静态库的宿主需在其最终链接/发布流程中完成此步骤。

`dmr build -buildmode exe` 自动在输出根目录的 `symbols/native/` 为 macOS 保存 `<程序>.dSYM`、为 Android/OHOS 保存 `<程序>.sym`，然后裁剪运行文件。manifest 记录符号文件哈希；SDK 的 `symbols/dm.dSYM` 保存 dm 自身的原生符号，`symbols/dart/` 保存包含其 Dart DWARF 与混淆映射的 `.dmsym` 符号包。业务构建默认 Release 混淆、Profile 不混淆，`-obfuscate` / `-no-obfuscate` 可覆盖；混淆时自动生成 `.dmsym`，未混淆时也可用 `-debug-info` 请求 Dart 符号包。通过 `dmr symbolize` 还原同次构建的 Dart AOT 堆栈；原生符号单独用于 C/C++ 诊断。长期分析资料、符号、日志与临时文件分目录保存，见 [构建分析物料](BUILD-ANALYSIS.md)。

## 工具版本策略

`build.sh` 在编译和解包工作区之前检查宿主工具，汇总缺失/版本/配置问题及安装步骤，失败以非零退出码停止，不显示宿主工具检查的 Python 堆栈。Python 缺失或过旧由 shell 单独提示。完整 Xcode（含 macOS/iOS/iOS Simulator SDK）、Android NDK 和 OHOS Native SDK 在默认构建及 `--reuse-native` 模式下都必需，因为默认验收包含跨平台构建；Ninja/CMake 仅原生源码重建需要。具体安装步骤见 [离线工程说明](../dm-offline/dm/README.md)。

| 工具 | 策略 | 依据 |
| --- | --- | --- |
| GN | 随离线工程固定二进制及 SHA256，提交 `510ec7992c30f172205792f190e96111a896ba8f` | Dart DEPS 明确指定 GN，GN 与构建描述紧密关联 |
| Ninja | 使用宿主，当前支持基线 >=1.12 | 本机普通 Ninja 1.13.2 已验证，无须 Chromium 专用构建；上游推荐版本仍记录在锁中 |
| Python 3 | 使用宿主，当前支持基线 >=3.10 | 构建脚本接口要求，无须固定补丁版本；离线流程不调用下载脚本中的 extractall(filter=...) |
| CMake | 使用宿主 >=3.16.3 | Binaryen CMakeLists 声明的最低版本 |
| Xcode/Apple SDK | 使用宿主，不打包、不固定版本 | 平台编译、链接、签名工具 |
| Android NDK | 使用宿主，不打包、不固定版本 | Android 编译及维护过程所需 LLVM 工具 |
| Git、curl、tar、shell 等 | 使用宿主 | 离线构建不调用 curl；Git 用于版本身份，tar 用于源码还原 |

最低支持基线不代表这些工具只能使用该版本。真实使用的工具版本记录在 `build/metadata/host-tools.actual.json`；不同编译器/系统 SDK 产生的二进制不保证逐字节一致。

`sources.lock.json` 固定上游来源、提交、归档 SHA256；`offline.json` 固定项目初始文件内容和种子；`host-tools.json` 固定工具策略。Git 身份单独保存真实对象及 shallow 信息，不携带外部对象 alternates 或原宿主路径。当前 AOT 构建不引入 Flutter、ffigen、jnigen 或字节码参考分支。

## Bootstrap 与 SDK 产品的打包边界

Bootstrap dm（最小种子及 Stage1/Stage2）允许通过 `-bundle-sdk` 携带构建输入，便于脱离 SDK 目录自举。SDK 产品 `bin/dm` 使用 `-link-tools` 静态链接相同命令实现和自身 macOS arm64 Release AOT runtime，但不含 `__dm_resources` 资源段。

SDK 产品依据可执行文件真实路径寻找相邻 `sdk.json`，直接读取 `runtimes/`、`include/`、`lib/` 及 `lib/_internal/` 的资料；移动整个 SDK 和通过符号链接调用均受支持。standalone C 启动代码位于 `lib/_internal/dm/standalone.c`。运行 Dart 文件使用独立临时目录，不写入或清理 SDK。

SDK 不再携带用于再次链接工具自身的 `native/*.a`；这些输入压缩保存在离线工程 `required/tools/bootstrap/resources.tar.xz`，配套 resources.json 记录逐文件 SHA256；构建时解压到 build/resources/bootstrap。维护者需要重建 dm 时使用该工程。SDK 的 runtime 归档仍保留完整原生 DWARF，dm 自身的 dSYM 仍独立交付。

`dm/tool/sdk_layout.dart --dm <Stage2 dm> --out <SDK>` 构建目录版产品；`dm/tool/package.dart` 增加必需 `--product <SDK>` 参数，分别校验 bootstrap 与 SDK 产品的精确哈希，不将两者视作同一可执行文件。

原版工具的行为契约另见[能力边界](ORIGINAL-TOOL-CONTRACT.md)。本节逐文件布局校验不等于 CLI 等价；标准服务 snapshot 的分派与 VM flags 仍有[待修复项](ORIGINAL-TOOL-ISSUES.md)。

## 与原版 SDK 的布局对比

逐文件审计工具：`test/audit_sdk.dart --reference <原版SDK> --sdk <dm SDK> --out <审计目录>`。报告写入测试指定输出目录；不保留历史报告。五个原版可执行工具的相对路径保留为 bin/dart、bin/dartvm、bin/dartaotruntime、bin/utils/gen_snapshot、bin/utils/wasm-opt。新增 bin/dm、bin/dmr 和 bin/utils/gen_kernel；原版 gen_kernel 位于 bin/snapshots/gen_kernel_aot.dart.snapshot，没有对应的独立可执行入口。

工具 snapshot 不复制，已集成功能从 dm 调用；bin/snapshots 的开发服务路径是 shell 分派脚本，SDK 的 dart/dartaotruntime 转入同一个 dm 的内部服务入口。原版 lib 的503个文件逐份保留（包括原版本就重复的vm_platform.dill/strong两个标准路径），额外只放standalone.c；公共头保留原版七份文件和dm_runtime.h，不交付只用于runtime源码编译的analyze_snapshot_api.h/dart_embedder_api.h。

底层布局/打包工具用 --evidence-out 指定外部记录目录；标准构建统一使用 build/metadata/，不向 dist 写入日志或中间文件。SDK无evidence/。sdk_layout产生的layout.json只用于产品到最终包的校验，package将其放进外部product-layout.json，最终SDK仅保留package.json文件索引。sdk_packages.yaml保留原版空包声明，供Pub查询。许可证按包保留归属信息，匹配文本不代表可以删除相应归属。runtime和dm的原生crash符号继续保留。

## R11 的宿主 JIT 自举

锁定的最小种子只带 macOS Release snapshot 后端，不能直接生成非 Product 的 JIT core。先用它和现有 bootstrap 归档编译完整 Stage1；Stage1 已链接归档中原有的 macOS Profile backend，新 JIT 构建用 `Stage1 run gen_snapshot --runtime-mode=profile` 生成 core，再由 Stage1 gen_kernel 编译原版 Kernel service。`rebuild_jit.py` 的缺省编译器也是 build/stages/stage1/dm，单独维护可用 --dm 指定已有完整候选。

Stage1 尚含旧 Product JIT，native 阶段不执行 `Stage1 dart run tool/prepare.dart`。改由 Stage1 的 AOT compile exe 先生成独立维护程序，再执行它准备资源；不要求第一阶段提前具备新 JIT 的源码/调试能力。Stage2 才链接重建后的 JIT 与新宿主入口。原始种子和 resources.tar.xz 保持不变。
