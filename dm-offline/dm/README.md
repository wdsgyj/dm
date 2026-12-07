# dm 离线维护工程

离线根目录的维护输入为 `build.sh`、`dm/`、`required/`；构建过程写入可删除的 `build/`，校验通过的最终 SDK 发布到 `dist/<构建日期时间>/dart-sdk/`。当前锁定 Dart 3.14.2，ABI 8 / protocol 4。宿主为 macOS arm64，Xcode/Android NDK/OHOS Native SDK、Git、Python >=3.10、Ninja >=1.12、CMake >=3.16.3 使用本机安装。固定 GN 随工程提供，构建不依赖网络或外部 Dart SDK；默认额外尝试在线查询上游稳定源码版本，可跳过。

依赖实现不在 required/ 重复展开：121 个包来自锁定的 Dart SDK 和 DEPS 第三方仓库，其中 test 及其依赖也用于离线验收。workspace 阶段从现有 sources/ 归档还原到 build/vendor/，再生成正式 Pub workspace；dm/pubspec.yaml 的路径依赖指向该构建目录。

`dmr test` 为工程的 package:test 套件构建或复用独立 AOT 可执行文件，每次都执行测试；默认产物进入
`<工程>/build/dmr-test/`。未变化的测试复用 AOT 缓存，重编译覆盖旧版本；
`current/` 仅保留最新运行信息，`suites/` 每个测试文件仅保留一版，删除测试时自动清理。可用 `-C`、`-o`、`-mode profile|release`、`-v`，
其余测试筛选/报告参数沿用 package:test 语法。调度器使用 JIT，实际套件使用 AOT，
Dart assert 按 AOT 规则关闭，expect 正常；官方 `dart test` 保留 JIT 测试流程。
详见 [测试命令与缓存布局](../../docs/COMMAND-LINE.md#测试)。先由用户执行 pub get。

`dmr build` 将长期分析物料保存到输出根目录的 `analysis/<程序>/`，符号保存到 `symbols/native/` 与 `symbols/dart/`；过程日志在 `logs/`，临时文件在 `work/`，成功后清理。物料以索引和 SHA-256 对应最终产物，静态库不伪造宿主最终链接映射。详见 [构建分析物料](../../docs/BUILD-ANALYSIS.md)。

使用 `dmr help build`、`dmr help test`、`dmr help gen_snapshot` 查看命令说明，`dmr help` 列出命令；也可使用 `dm run help <命令>`。详见[命令帮助](../../docs/COMMAND-LINE.md#查看帮助)。

以下命令从离线根目录执行：

```sh
./build.sh
# 仅检查 Dart SDK 源码的新稳定版本，不开始构建
./build.sh --check-version
# 完全离线续建，不发起版本查询
./build.sh --resume --skip-version-check
# 清理全部构建产物、缓存和续建记录
./build.sh clean
```

`./build.sh clean` 删除离线工程的整个 `build/`，包含隐藏文件、测试产物、模拟器数据和阶段记录，保留源码、`required/` 和已发布的 `dist/`。清理不需要 Python、平台工具链或网络；目录不存在时也成功。该命令单独使用，不与构建选项组合；在构建和使用该目录的模拟器停止后执行。清理后需要重新构建，不能复用原续建状态。

默认构建前将 `required/metadata/upstream.json` 中锁定的 Dart SDK 源码版本与官方稳定通道 [VERSION](https://storage.googleapis.com/dart-archive/channels/stable/release/latest/VERSION) 对照，输出版本号与源码提交 revision；不检查本机安装的 SDK。按数字比较稳定版本号，只对更高版本提示，不降级、不读取确认输入、不更新源码/依赖/补丁/bootstrap。具体升级流程后续另行实现。
版本查询整体最长等待 6 秒；断网、超时或响应无效时提示后继续使用锁定源码。支持标准 `HTTPS_PROXY` / `NO_PROXY` 等宿主代理配置，不需要安装 curl。`--check-version` 无需 Xcode/NDK 等构建工具、不会启动编译，已有 `build/stages/` 也可执行；查询失败仍正常退出，并明确提示未取得最新版本。`--skip-version-check` 完全跳过查询，不能与 `--check-version` 同时使用。

离线构建不需要代理：源码、依赖和自举工具均从 `required/` 还原，常规构建中只有上述可选版本查询尝试联网。上游维护下载脚本 `native/runtime/tools/bootstrap_toolchain.py` 和 `prepare_upstream.py` 的联网分支用于准备初始 SDK、GN 和源码依赖；常规构建不调用前者，调用后者时设置 `DM_OFFLINE=1`，缺少依赖即报错，不回退下载。

需要联网时，版本查询和维护下载沿用调用进程的标准 `https_proxy` / `HTTPS_PROXY`、`no_proxy` / `NO_PROXY` 环境变量；建议使用小写，避免大小写同时设置不同值。脚本不预设代理地址，也不再读取原有的 `DM_PROXY`。例如只为一次版本查询设置代理（将占位地址替换为自己的配置）：

```sh
https_proxy='http://<代理主机>:<端口>' ./build.sh --check-version
```

代理由 Python urllib 或 curl 按各自规则处理；curl 还支持 `all_proxy` / `ALL_PROXY`，版本查询不使用该变量。未配置代理时使用工具默认网络行为。完全离线仍使用 `--skip-version-check`。

默认构建：最小种子 → Stage1 → 锁定源码重建五目标双档共十份 runtime 和十一个原生命令模块 → Stage2 → `build/sdk/` → 默认 8 组校验 → `dist/<构建日期时间>/dart-sdk/`。
`--reuse-native` 明确复用固定原生归档，重用上游 VM/命令机器码，重新编译当前 dm core，再重建自举链和 SDK；`--resume` 按阶段输入和产物哈希续建，复用成功的编译阶段及验收组；详见[断点续建](../../docs/BUILD-RESUME.md)。全新构建前运行 `./build.sh clean`，或移走 `build/`。

| 位置 | 用途 |
| --- | --- |
| `dm/pubspec.yaml` | 标准 Dart workspace；根包 dm 与 dm_build、dm_constant_obfuscation 成员包共用依赖解析 |
| `dm/bin/`、`dm/lib/` | Dart 工具入口与实现 |
| `dm/packages/dm_build/` | 构建目录定位等共享维护能力，resolution: workspace |
| `dm/packages/dm_constant_obfuscation/` | 可选 Kernel 字符串/字节序列混淆与转换报告，resolution: workspace |
| `dm/tool/` | Dart 构建、自举、SDK 布局、打包和工程导出脚本 |
| `dm/test/` | 全部测试入口和 Dart fixtures；fixtures 是独立受测工程，无示例目录 |
| `dm/native/commands/` | 原生命令桥接及构建脚本，删除了原有重复副本 |
| `dm/native/runtime/` | 统一 C 核心、VM 适配和上游原生构建脚本 |
| `dm/native/test/` | C/Objective-C 测试宿主及 Android 测试清单 |
| `required/sources/`、`required/sources.lock.json` | 固定提交和 SHA256 的上游源码归档 |
| `required/metadata/vendor.json` | 121 个 Dart 依赖的原始归档路径、离线 pubspec 和逐文件哈希；源码只在 sources/ 保存一份 |
| `required/patches/` | 集中上游 patch、基线和严格应用器 |
| `required/tools/bootstrap/` | 最小自举 dm、匹配原生符号、初始包映射，以及 resources.tar.xz / resources.json 链接资源包和校验清单 |
| `required/tools/gn` | 固定 GN 二进制 |
| `required/offline.json`、`required/host-tools.json` | 初始输入哈希与宿主工具策略 |

构建开始时会检查用户提供的工具；缺失、版本过低、不可执行或配置错误会逐项列出，并附安装/修复步骤。检查失败立即停止，不开始编译，也不自动安装工具。Python 缺失或过旧由 build.sh 直接提示；其他工具集中检查，避免每次只发现一个问题。

- Python ≥ 3.10：`brew install python`。
- Ninja ≥ 1.12、CMake ≥ 3.16.3：`brew install ninja cmake`；已有旧版可用 `brew upgrade ninja cmake`。
- Git：`brew install git`，也可使用 Xcode 提供的版本。
- 完整 Xcode：从 App Store 或 Apple Developer 安装；运行 `sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer`、`sudo xcodebuild -license accept` 和 `sudo xcodebuild -runFirstLaunch`。需要 macOS、iOS、iOS Simulator SDK；仅安装 Command Line Tools 不够。如使用自定义路径或 DEVELOPER_DIR，请指向实际 Xcode。
- OHOS Native SDK：在 DevEco Studio → SDK Manager 安装 Native，默认路径自动发现。自定义安装可设置 `OHOS_NATIVE_HOME` 或 `OHOS_NDK_HOME`，均不是必填。
- Android NDK：在 Android Studio 的 SDK Manager → SDK Tools 安装 NDK (Side by side)，默认自动查找 `$HOME/Library/Android/sdk/ndk/` 下最新完整版本；自定义安装可设置 `ANDROID_NDK_HOME` / `ANDROID_NDK_ROOT` 或 SDK 根目录 `ANDROID_HOME` / `ANDROID_SDK_ROOT`。

`--reuse-native` 跳过 GN/Ninja/CMake 和维护用 LLVM 检查，但仍检查完整 Xcode、三个 Apple SDK、NDK、OHOS Native SDK 及默认验收使用的工具。默认八组验收包含 OHOS 交叉构建，不要求启动模拟器或连接设备。GN、bootstrap 和锁定源码由工程自带；Dart/Flutter/curl 无需另外安装。安装工具可以联网，构建本身不会下载工具。

`--reuse-native` 需要同一源码锁和补丁下已验证的 OHOS runtime/后端缓存；缺少缓存时明确报错，请先执行 `./build.sh --resume`。该模式执行原生阶段时重新编译当前 C API 核心；与 `--resume` 组合时，已成功且输入/产物均未变化的整个原生阶段可复用。复用记录保存到 `build/metadata/core-rebuild.json`。

Bootstrap 是首次启动自举所需的预构建输入。删除它就需要由外部提供兼容的 Dart 编译工具和链接资源，离线工程将无法独立从零启动。因此仍保留在 required/tools/bootstrap/，SDK 产品本身不内嵌这些构建输入。资源以 resources.tar.xz 保存，构建时校验包和逐文件哈希，只解压到 build/resources/bootstrap/；不会在 required/ 生成文件。包内保留五目标双档共十份 runtime 的原生 DWARF、十一个原生命令静态库、标准库和许可证；两份重复 platform Kernel 在解压后从标准路径恢复，两个未使用的内部头文件不收录。

中间产物、缓存及验证记录统一进入 `build/`；`dist/` 仅保存通过校验的最终 SDK：

| 子目录 | 内容 |
| --- | --- |
| `build/vendor/` | 从锁定 SDK/DEPS 源码归档还原的 121 个 Dart 依赖包 |
| `build/workspace/` | dm 的构建副本、标准 Pub workspace 元数据；不向维护源码写入 .dart_tool/lock |
| `build/stages/stage1/`、`stage2/` | 两阶段自举可执行文件、符号和各阶段日志 |
| `build/headers/`、`build/runtime-core/` | 复用模式从锁定源码还原的头文件和重编 dm core |
| `build/native/` | 上游源码还原树、GN/Ninja 构建和平台 runtime/命令归档 |
| `build/resources/bootstrap/`、`rebuilt/` | 初始资源包解压后的可写文件及源码重建后的资源 |
| `build/sdk/` | 待校验和发布的 SDK 中间产品；发布成功后自动删除，失败时保留 |
| `build/publish/` | 发布组装暂存区，成功后移入 dist/ |
| `dist/<构建日期时间>/dart-sdk/` | 通过默认校验的完整 SDK，直接使用 bin/dm |
| `build/metadata/` | 工具版本、源码构建身份和 SDK 组装记录；`resume/` 保存阶段及分组验收的续建记录 |
| `build/logs/` | 原生构建等维护日志 |
| `build/tests/` | 测试用例副本、编译产物和验证记录 |
| `build/cache/`、`build/tmp/` | Pub 缓存和系统临时文件，名称均可见 |

Dart 工具规范中的 `.dart_tool` 保留，其余自定义构建目录均使用可见名称。完整还原的上游 `.git` 是锁定源码的版本身份，不是产物缓存。删除 build/ 即可清理构建和测试状态，已发布的 dist/ 保留。时间目录使用本地构建主机时间，格式为 `yyyy-MM-dd_HH-mm-ss-SSS`；SDK 的 package.json 记录文件哈希和通过的校验组，详细日志保存在 build/metadata/distributions/。

默认构建自动执行测试，全部通过后才发布；手动重跑入口见 [test/README.md](test/README.md)。更新上游版本见 [patches/README.md](../required/patches/README.md)。导出不含生成物的离线副本：

```sh
DM_SDK="$PWD/dist/<构建日期时间>/dart-sdk"
TMPDIR="$PWD/build/tmp/" "$DM_SDK/bin/dart" run build/workspace/tool/offline.dart --out build/tests/export/project
```

dm 专属业务 AOT/runtime 保留普通 FFI，目前不支持 mirrors、Native Assets hooks、热重载和断点调试。这些产品策略不得扩散到原版工具；新约定和未修复项见[能力边界](../../docs/ORIGINAL-TOOL-CONTRACT.md)及[问题列表](../../docs/ORIGINAL-TOOL-ISSUES.md)。字节码后置。

命令规范见 [COMMAND-LINE.md](../../docs/COMMAND-LINE.md)：原工具使用 `dm <工具名> ...`，专属命令使用 `dmr ...`（即 `dm run ...`）。SDK 提供 `bin/dmr`；构建和测试中的 Dart 脚本使用 `bin/dart run ...`。原工具参数由其解析器处理，`dmr build` 及 `dmr test` 的专属选项使用单减号；原工具及透传参数保留自身语法。官方工程命令、compile 各格式、开发服务、CLI 安装及 run/analyze/全局选项已接入；原工具与 dm 专属能力分别定义，R11 已恢复宿主 JIT 的源码前端、反射、VM Service 与调试，目标业务 runtime 档位保持原范围；详见命令规范和问题列表。

`dm gen_snapshot ...` 以及 SDK 的 `bin/utils/gen_snapshot` 默认采用原版 macOS arm64 Release 行为；只有 `dmr gen_snapshot --target=... --runtime-mode=... ...` 解析多后端选择参数。

OHOS ARM64 默认包含在 `./build.sh` 构建和发布的 SDK 中，无需启用选项或工具链路径。
`dmr build -target ohos-arm64 -buildmode c-archive` 输出统一 C API 静态库；
`dmr build -target ohos-arm64` 默认从 pubspec.executables 生成独立程序。
业务构建自动从 OHOS_NATIVE_HOME/OHOS_NDK_HOME 和 DevEco 默认目录查找工具链，全部找不到时报错。
所有 dmr 命令和公开 `BuildRequest` API 均自动发现目标原生工具链，不提供 NDK、OHOS SDK 或 Xcode 路径参数。旧 `-ndk`、`-ohos-sdk` 会报错并提示改用环境变量；缺少工具链时给出安装步骤。查找顺序、完整安装判定、默认目录和自定义安装方式见[工具链自动发现](../../docs/COMMAND-LINE.md#工具链自动发现)。

Linux ARM64 负责代码生成，OHOS sysroot 负责系统 ABI，Profile/Release runtime 分别构建。
详见 [OHOS 设计与验证范围](../../docs/OHOS.md)。

`dmr build` 与公共 `BuildRequest` 默认在 Release 开启混淆、Profile 关闭；用 `-obfuscate` / `-no-obfuscate` 显式覆盖。混淆构建会在输出目录的 `symbols/dart/` 保存 `.dmsym` 符号包（DWARF 和混淆映射），供后续还原堆栈。

`dmr analyze` / `dmr format` 等价于官方 `dart analyze` / `dart format`，原样保留选项、标准输入输出和退出码。固定简写为 `b=build`、`t=test`、`g=gen_snapshot`、`a=analyze`、`f=format`，也支持 `dmr help b/t/g/a/f`。

`dmr symbolize -d <同次构建的.dmsym> [-i crash.log] [-o restored.log]` 还原 Dart AOT 地址堆栈；输入/输出默认 stdin/stdout，另支持位置参数文件和 `-text` 文本。官方 `native_stack_traces` 随 dm 编译，无需 Flutter 或外部解码工具。查看 `dmr help symbolize` 或[命令规范](../../docs/COMMAND-LINE.md#还原-dart-堆栈)。

公共 `build(..., pipeline: KernelPipeline(...))` 支持内存 `Component → Component` 同步/异步转换，在 CFE 后、AOT 全局分析/裁剪和后端混淆前按顺序执行；每步验证结构，错误包含阶段名。默认不启用扩展，签名探测不执行。详见 [编译 pipeline 使用与中间件开发](../../docs/BUILD-PIPELINE.md)。

独立 workspace package [dm_constant_obfuscation](packages/dm_constant_obfuscation/README.md) 提供可选的字符串/字节序列混淆 pass，通过上述 pipeline 注册。恢复逻辑直接编入业务 AOT，首次使用恢复并缓存；可变字节列表复制缓存以保持独立。注解、默认参数等常量上下文保留，值与未转换 canonical 常量的对象身份可能不同；不默认改变官方命令或 dmr 构建行为。

`dmr build/test -pipeline=+constant-obfuscation` 可启用内置字符串/字节序列转换；`-pipeline=-constant-obfuscation` 关闭，Release/Profile 均默认关闭。选项可重复、可逗号分隔，同名最后设置生效；帮助列出可用名称，测试缓存纳入有效状态。详见[命令规范](../../docs/COMMAND-LINE.md#编译-pipeline-扩展)。

编译中间件的持久文件放在输出目录 `pipeline/<package>/<程序>/`，通过 `context.outputDirectoryForPackage` 取得路径。常量混淆生成 `report.json` 和 `report.txt`，记录文件/行列、转换结果和原因，统计转换数量及占比；计数以进入中间件的 IR 出现次数为准。目录按程序重建替换，关闭扩展也清除旧报告，manifest 保存文件哈希。

### 与 Flutter 一致的 libc++ ABI

bundled libc++ 由正式 `0007-flutter-libcxx-abi-namespace.patch` 固定为 ABI version 1、namespace `__fl`。离线源码构建自动应用，SDK 元数据记录配置身份。旧 `_d` 产品保持不变，不能作为新配置的 runtime；切换后需执行 `./build.sh --resume --skip-version-check` 从源码生成新成品，不能用旧 bootstrap 的 `--reuse-native` 验证这次切换。系统提供的 libc++ 仍遵循对应平台工具链配置。

原版 `dart compile exe/aot-snapshot --enable-asserts` 与 `dart build cli --enable-asserts` 保留上游选项，使用现有 Release runtime 执行编译进产物的断言，默认仍关闭。dm 专属构建/API 保留断言关闭和运行时参数限制，详见问题列表 R03 及 `test/verify_aot_assertions.dart`。本次维护修复尚未发布到 dist。

R04 已恢复原版 run/test 的 hooks 开关及资产加载、build cli/install 的上游 build/link hooks 和动态库/数据打包流程。原版 compile 按自身规则处理 hooks，dm 专属构建/API 仍拒绝 hooks。专项见 `test/verify_native_assets.dart`；本次维护修复尚未发布到 dist。

### Dart 源码格式

`bin/`、`lib/`、`tool/`、`packages/` 和 `test/`（含 fixtures）统一使用固定 SDK 内的官方 Dart formatter，2 空格缩进、默认 80 列。顶层函数、类型及声明之间留一个空行；类中的构造器、方法和访问器逐项分隔，数据成员按职责分组，与方法之间留空行。局部辅助函数与相邻语句分隔；说明注释和注解紧贴对应声明，与前一声明留空行。import 按 `dart:`、`package:`、相对路径分组，与 export 和实际声明分隔。formatter 会保留这些声明分组的空行，新增代码也需遵循这一布局。

以下命令从离线根目录执行，使用已有 SDK，不下载工具；只整理自有源码，第三方依赖保留原样：

```sh
DM_SDK="$PWD/dist/<构建日期时间>/dart-sdk"
# 整理格式
"$DM_SDK/bin/dart" format dm
# 仅检查，格式不符时返回非零退出码
"$DM_SDK/bin/dart" format --output=none --set-exit-if-changed dm
```

native 源码规则与检查入口见 [native/README.md](native/README.md)。
