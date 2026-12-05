# dm 命令规范

原工具入口采用 `dm <工具名> <原参数>...`；dm 专属命令采用 `dmr <命令> ...`，等价于 `dm run <命令> ...`。

2026-12-03 新约定：dm 专属产品限制仅约束专属命令及其构建/嵌入 API，不得扩散到原版工具；确需新增 VM/后端能力的部分单独 review。见[能力边界](ORIGINAL-TOOL-CONTRACT.md)和[问题复核列表](ORIGINAL-TOOL-ISSUES.md)。以下同时记录已接入能力与当前缺口，不代表实现已修复或完成全量原版等价验收。

| SDK 脚本 | 转发命令 |
|---|---|
| `dart ...` | `dm dart ...` |
| `dartvm ...` | `dm dartvm ...` |
| `dartaotruntime ...` | `dm dartaotruntime ...` |
| `utils/gen_snapshot ...` | `dm gen_snapshot ...` |
| `utils/gen_kernel ...` | `dm gen_kernel ...` |
| `utils/wasm-opt ...` | `dm wasm-opt ...` |
| `dmr ...` | `dm run ...` |

SDK 服务入口支持 `dartaotruntime [VM/runner 选项] <SDK>/bin/snapshots/<服务> [服务参数]`，`dm dartaotruntime` 与 `dm dart` 的同类路径也保留前置 VM 参数。实际由已链接的原版 AOT runner 解析并初始化服务 VM；SDK 脚本原样转发参数。runner 选项值沿用上游的 `--name=value` 形式，首个脚本路径之后全部为服务参数；不额外赋予原版 AOT runner 不支持的 `--` 分隔或分离传值语法。只有当前 SDK 的规范服务文件被映射到内置实现，外部同名 AOT 文件仍走原版加载器。`dart` 服务入口保持既有参数错误诊断和退出码。此修复不代表恢复 Product VM 缺失的调试/热重载能力。

## 命令简写与官方工具转发

| 命令 | 简写 | 行为 |
|---|---|---|
| `dmr build` | `dmr b` | 构建 AOT 可执行文件或静态库 |
| `dmr test` | `dmr t` | 构建或复用 AOT 测试套件并执行 |
| `dmr gen_snapshot` | `dmr g` | 选择内置 AOT 后端 |
| `dmr analyze` | `dmr a` | 等价 `dart analyze` |
| `dmr format` | `dmr f` | 等价 `dart format` |
| `dmr symbolize` | — | 使用匹配的 .dmsym 符号包还原 AOT 地址堆栈 |

`analyze` / `format` 直接调用已集成的官方命令实现，保留选项拼写、工作目录、标准输入输出和退出码。例如 `dmr a --format=machine lib/`、`dmr f --output=none --set-exit-if-changed lib/`。不转换单双减号、不解释或重写后续参数。

简写是固定名称映射，不做任意前缀匹配，仅作用于 `dmr` / `dm run` 的命令名以及 help 主题；`dmr help a` 等价 `dmr help analyze`。官方 `dm dart ...`、`dm gen_snapshot ...` 的命名空间不变。

## 查看帮助

```sh
dmr help                 # 列出 dmr 命令
dmr help build           # 构建选项、默认值和工具链发现说明
dmr help test            # AOT 测试选项、缓存与支持范围
dmr help gen_snapshot    # 后端选择参数及官方 gen_snapshot 帮助
dmr help analyze         # 官方 analyze 帮助
dmr help format          # 官方 format 帮助
dmr help symbolize       # 堆栈还原的输入、输出与符号选项
dmr help b               # 等价 help build
```

等价入口为 `dm run help <命令>`。分别与 `dmr build -help`、`dmr test -help`、`dmr symbolize -help`、`dmr gen_snapshot --help` 以及官方 `dart help analyze/format` 输出一致；查看帮助不要求当前目录存在工程或安装目标工具链。未知命令、多余参数会以非零退出码报错。

`dmr test --help` 仍显示工程的 package:test 选项；`dmr help test` 显示 dmr 自身的 AOT 测试说明。`dm gen_snapshot --help` 保持官方 legacy 帮助。

## 构建工程

```sh
# 当前工程的 executables，默认宿主目标、release、输出到当前目录的 build/
dmr build
# 指定工程与输出；所有相对路径均相对于调用时的工作目录
dmr build -C ./app -target android-arm64 -mode profile -o ./build/android -v
# iOS 嵌入用完整 AOT/runtime 静态库
dmr build -C ./library -buildmode c-archive -target ios-arm64 -o ./build/ios
# 各阶段附加参数：引号保留空格，重复指定时依次追加
dmr build -C ./app -v \
  -kflags '-DAPP_NAME="My App"' -kflags '-DFEATURE=true' \
  -sflags '--print_snapshot_sizes' \
  -ldflags '-Wl,-map,"build/link map.txt"'
```

| 选项 | 默认值 / 行为 |
|---|---|
| `-C dir` | 当前工作目录；只定位含 pubspec.yaml 的工程，不切换工作目录，不修改 PWD |
| `-o dir` | `./build`；输出目录，不存在则创建 |
| `-target target` | 宿主平台/架构；当前构建宿主为 macos-arm64 |
| `-buildmode exe\|c-archive` | exe；c-shared 尚不支持 |
| `-mode release\|profile` | release；两档 runtime 都为优化版本 |
| `-v` | 默认关闭；显示阶段完整参数列表、实时外部命令输出和耗时 |
| `-ldflags "..."` | 空；传给目标平台 clang++ 最终链接驱动；c-archive 显式指定即报错 |
| `-sflags "..."` | 空；传给所选 AOT 后端；VM 选项用 `--name` 或 `--name=value` |
| `-kflags "..."` | 空；传给 Kernel 前端，签名分析及最终 AOT Kernel 阶段均应用 |
| `-pipeline +name,-name` | 可重复、逗号分隔；开启/关闭内置 Kernel 扩展。同名以后一次设置为准，未知或空名称报错；当前 `constant-obfuscation` 默认关闭 |
| `-obfuscate` / `-no-obfuscate` | Release 默认开启，Profile 默认关闭；可显式覆盖；启用时自动保存混淆映射 |
| `-debug-info dir` | 混淆时（含默认 Release 构建）默认输出包含 Dart DWARF 和混淆映射的 `.dmsym` 符号包到 `<输出>/symbols/dart`。输出 DWARF 时同时启用可还原的地址堆栈 |
| `-native-library file.a` | 空，可重复；合入归档的原生静态库 |
| `-export-symbol name` | 空，可重复；保留/导出供 FFI 查找的 C 符号 |
| `-packages file` | 自动查找已解析的 package_config.json，用户先执行 dart pub get |
| `-help` / `-h` | 查看帮助 |

`exe` 根据 pubspec 的 executables 映射生成全部可执行文件，缺少映射时报错，支持 macOS/Android/OHOS arm64。`c-archive` 根据 dart_mobile.libraries 生成含业务 AOT、匹配 runtime 与统一 C API 的完整静态库，覆盖 macOS/Android/iOS/iOS Simulator/OHOS arm64。iOS 需显式指定 c-archive。

所有 dmr 命令及公开 BuildRequest API 均自动发现原生工具链，不接受 NDK、OHOS SDK 或 Xcode 路径参数。旧 `-ndk`、`-ohos-sdk` 显式报错；具体顺序见[工具链自动发现](#工具链自动发现)。

构建开始时始终显示有效配置，包括未指定选项的默认值。`-v` 在 Kernel、AOT 和链接阶段额外显示实际调用参数及各自拆分后的 kflags/sflags/ldflags，以 JSON 数组保留空参数和空格边界。无 -v 时失败诊断及输出目录下的阶段日志仍然保留。

输出根目录将最终产物、`analysis/<程序>/` 长期分析物料、`symbols/native/` 与 `symbols/dart/` 符号、`pipeline/<package>/<程序>/` 中间件物料、`logs/` 过程日志、`work/<程序>/` 临时文件分开保存；成功后自动删除 work，失败时保留。默认保留 AOT 指令大小、输入归档身份、符号清单和 exe 的最终 link map，并用索引及哈希绑定同轮产物。静态库的最终映像分析需在宿主链接阶段补充。详细布局、清理与搬移规则见 [构建分析物料](BUILD-ANALYSIS.md)。

前端参考官方 dart2native 的设置，指定 `--invocation-modes=compile` 并关闭源码嵌入。签名分析和最终 AOT 编译使用相同的目标 OS、包配置、用户 defines 及 `dart.vm.product` 值，保证条件导入下的类型一致。生成方式仍为 AOT 汇编与匹配 runtime 静态链接，不使用官方追加快照到 dartaotruntime 文件的打包方式。

指定 `-debug-info` 或启用混淆时，后端配套开启 `--dwarf-stack-traces`；manifest 的 `dart_stack_traces` 为 `dwarf`，需保留同次构建的 `.dmsym` 文件供还原 Dart 调用栈。Release 默认混淆，使用 `dwarf` 堆栈；Profile 默认关闭混淆且未指定 `-debug-info` 时，保留符号形式的堆栈，字段为 `symbolic`。`-no-obfuscate` 可关闭 Release 混淆，`-obfuscate` 可开启 Profile 混淆。该默认规则也适用于公共 `BuildRequest` API；集成的官方 `dart compile exe` 和 `dart build cli` 仍保持其原有默认行为。这些 Dart 调试资料独立于 C/C++ 的 `.dSYM`/`.sym`。

三组 flags 支持单/双引号、反斜杠转义和重复追加，按类似 POSIX shell 的规则分词，但不执行 shell、不展开 `$HOME`、`$(...)`、通配符或其他变量。只移除分词所需的引号；引号不匹配、末尾不完整转义、NUL 会报错。透传参数保留原工具语法，不转换单双减号。输出位置、目标/ABI、runtime Product 配置、快照格式、禁用反射和断言等由工具管理，冲突参数提前报错；响应文件不支持用于绕过链接参数检查。其余受支持参数交给实际工具校验。

构建参数均以一个减号开始，支持 `-name value` 和 `-name=value`。旧 `dmr compile`、`-bin`、`--project`、`--runtime-mode`、`--out` 不再接受；构建入口统一为 dmr build。dmr 自有选项沿用单减号规范，不更改集成原工具、独立维护/测试脚本或 dmr gen_snapshot 的既有语法。

### 编译 pipeline 扩展

中间件 API、独立 package 编写与注册、报告目录及验证方法见 [编译 pipeline 专题](BUILD-PIPELINE.md)。

```sh
dmr build -pipeline=+constant-obfuscation
dmr build -pipeline=-constant-obfuscation
# 同一扩展以后一次设置为准；省略 + 也表示开启
dmr build -pipeline=constant-obfuscation -pipeline=-constant-obfuscation
dmr test -pipeline=+constant-obfuscation --reporter=expanded
```

当前内置 `constant-obfuscation`，同时处理支持的字符串和字节序列；Release/Profile 均默认关闭，与后端名称混淆 `-obfuscate` 相互独立。它默认处理所有非 `dart:` 库，包括依赖；默认参数、注解、嵌套 const 对象等保留上下文可能仍包含明文，且与未转换 canonical 常量的身份不保证一致。启用前应确认业务接受[转换边界](../dm-offline/dm/packages/dm_constant_obfuscation/README.md#语义与边界)。精细库筛选和独立字符串/字节开关仍通过 package API 配置。

扩展在最终 CFE 编译之后、TFA/裁剪和 AOT 后端之前执行，不参与签名探测。多个扩展按内置注册顺序执行，选项顺序只决定开关状态。构建摘要列出有效状态及执行阶段，`-v` 显示每个阶段耗时；manifest 的 `build_options.pipeline_extensions` 保存有效开关，`kernel_transforms` 保存实际阶段。扩展需预先编入 dm，不从路径或网络加载任意插件；官方 `dart compile`、`dart run/test`、`gen_snapshot` 等入口不应用这些选项。

启用常量混淆后，逐项报告位于 `<输出>/pipeline/dm_constant_obfuscation/<程序>/report.json` 和 `report.txt`，包括源文件 URI、行/列、已转换/未转换及原因；文本报告可直接阅读。统计同时给出全部审计常量与字符串/字节序列的转换个数及占比。计数单位是进入中间件的 IR 出现次数，整段字节计一次；前端折叠/内联可能使它与源码字面量数量不同。嵌套 const 叶子使用外围位置并明确标记，缺失位置用 null，报告不含明文或解码密钥。细则见 [package 文档](../dm-offline/dm/packages/dm_constant_obfuscation/README.md#常量审计报告)。

`pipeline` 按 package 再按程序隔离，不混入日志、临时文件、分析或符号。manifest 的 `pipeline_files` 记录相对输出根目录的文件路径及 SHA-256。同名程序重建先清除该程序各 package 的旧物料，即使扩展已关闭；其他程序物料保留。失败后可能留有已完成中间阶段的报告，仅成功 manifest 能将报告与最终产物关联。`dmr test` 的套件报告位于各 `suites/<测试文件键>/aot/pipeline/`，参与缓存完整性校验，命中时复用，重建时替换。


公共 `package:dm/build.dart` API 独立于命令解析，支持无 pubspec 源文件/已链接 Kernel、typed defines/experiments/verbosity/depfile/recordedUses。`dmr` 仍按原工程规则选择入口。depfile/recorded uses 经 -kflags 传入时只由最终前端输出，多 executables 按程序名拆分，depfile 指向最终产物并包含 runtime/原生输入，不保留已删除 work 依赖。

独立程序支持逗号分隔的 `DART_VM_OPTIONS`；Profile 可使用 `--enable-vm-service=0/127.0.0.1,--write-service-info=/path/service.json` 启用观测。业务 argv 不作为 VM flags 消费。Release 不提供 VM Service，冲突调试设置明确拒绝。更多行为组合见 [公开 API](BUILD-BEHAVIOR-API.md)。

## 还原 Dart 堆栈

```sh
# 符号文件的确切名称可从 <输出>/<程序>.manifest.json 的 symbol_files.dart 查到
dmr symbolize -d build/symbols/dart/app-macos-arm64-release.dmsym -i crash.log
# 位置参数文件、stdin 和直接文本输入
dmr symbolize -d app.dmsym crash.log -o build/restored.log
cat crash.log | dmr symbolize -d app.dmsym
dmr symbolize -d app.dmsym -text "$(cat crash.log)"
# 保留终端输出，诊断信息单独写入 stderr
dmr symbolize -d app.dmsym -i - -o - -v
```

| 选项 | 默认值 / 行为 |
|---|---|
| `-d file.dmsym` | 必填；同次构建生成的 Dart 符号包（不接受独立 DWARF 或 JSON） |
| `-i file` | 堆栈或完整日志文件；省略或 `-` 表示 stdin；也可用一个位置参数指定 |
| `-text text` | 直接传入堆栈文本；与 `-i`、位置参数互斥 |
| `-o file` | 省略或 `-` 表示 stdout；文件输出创建父目录，成功后替换旧文件 |
| `-internal-frames` | 默认关闭；额外输出 Dart VM 内部帧 |
| `-v` | 默认关闭；向 stderr 输出符号、输入、输出和内部帧配置，stdout 只保留还原内容 |
| `-help` / `-h` | 查看帮助；也支持 `dmr help symbolize` |

选项支持 `-name value` / `-name=value`，不接受双减号选项；`--` 可终止选项解析。`dm run symbolize` 为同一入口，不要求当前目录含 Dart 工程，不调用编译器、目标工具链或外部解码程序。

命令直接链接锁定 Dart 源码中的官方 `native_stack_traces` 解码库，处理 macOS、Android、iOS、iOS Simulator、OHOS 的 Dart AOT 调试信息。命令只接受 `.dmsym` 符号包，读取和解压均在内存中完成。包内 `program.dwarf` 使用 ELF 调试信息格式，与最终程序是 Mach-O 还是 ELF 无关。可还原原函数名、源码文件/行号及内联帧；DWARF 本身包含还原所需的名称信息，混淆 JSON 则保留额外的名称映射。这里还原的是 Dart 地址堆栈，原生 C/C++ 崩溃需使用单独的 `.dSYM`/`.sym` 及对应平台工具。

`.dmsym` v1 使用标准 ZIP32 容器（默认 Deflate 压缩，也接受 Stored），固定内容如下：

```text
<程序>-<目标>-<档位>.dmsym
  manifest.json       格式版本、目标、runtime 档位、Dart revision、program ID、
                      runtime build ID、最终产物 SHA-256、DWARF build ID、成员大小与 SHA-256
  program.dwarf       必需；Dart AOT 调试信息
  obfuscation.json    开启混淆时必需，否则不存在
```

符号包不包含源码或原生 C/C++ 符号。读取时校验版本、必需成员、CRC、长度、SHA-256 及内部 build ID；缺件、重复/未知成员、损坏或不支持的版本均报错。校验和用于完整性检查，不是数字签名。v1 不支持 ZIP64、加密、多卷、数据描述符或 ZIP 注释，单成员及 ZIP32 偏移需小于 4 GiB。

`dmr build` 和公开 API 默认将原始 DWARF/JSON 放在 `work/<程序>/dart-symbols/`，完成后打包，只登记 `.dmsym`；成功清理 work，失败保留。`-debug-info dir` 改为选择符号包输出目录。未混淆但显式要求调试信息时生成仅含 DWARF 的符号包。现有输出目录中的旧 `.dwarf`/JSON 或用户文件不自动删除，以当前 manifest 索引为准。

官方 `dart compile exe --save-debugging-info`、`gen_snapshot` 等工具仍保持原始输出契约。公共 `BuildRequest.dartSymbolFormat` 默认 `DartSymbolFormat.bundle`；兼容调用可选择 `DartSymbolFormat.raw` 并使用原有 `debugInfoFile` / `obfuscationMapFile` 精确路径。原始文件不能直接传给 `dmr symbolize`。

输入和输出为 UTF-8，按行处理并输出 LF，保留普通日志和无法解析的帧，支持一份日志中的多段堆栈。需保留完整堆栈头（架构、指令基址等）；只有地址、缺少上下文的残缺日志可能无法还原。可用时检查根 isolate 的 build ID，不匹配则报错；无 ID 时无法自动确认匹配，用户仍需提供同次构建的符号。仅包含普通日志或未识别帧的输入会原样逐行通过，成功退出不保证每个地址均已还原。

还原细节取决于该地址的调试信息；函数序言等位置可能只有函数名，没有源码行号。

参数错误退出 64，读写、无效符号、已识别的 build ID 不匹配等错误退出 1，成功退出 0；错误和详细配置写入 stderr。文件输出先在目标目录旁的临时目录中写入，成功后替换目标并清理临时文件；失败保留原目标。拒绝覆盖输入或符号文件（含符号链接/硬链接别名）。stdout 为流式输出，后续解码失败时可能已经输出部分日志。

## gen_snapshot 的两条入口

`dm gen_snapshot ...` 默认采用原版（legacy）行为：直接调用 macOS arm64 Release 官方 CLI，不消费 dm 专属参数，不附加帮助内容，参数校验与退出行为交给上游。SDK 的 bin/utils/gen_snapshot 同样走此路径。

多后端选择只属于 `dmr gen_snapshot ...`（等价 `dm run gen_snapshot ...`）。此入口识别 `--target` 和 `--runtime-mode`，其余参数传给所选官方后端；默认 macos-arm64/release。

```sh
dm gen_snapshot --snapshot_kind=app-aot-elf --elf=app.aot app.dill
dmr gen_snapshot --target=android-arm64 --runtime-mode=release \
  --snapshot_kind=app-aot-assembly --assembly=app.S app.dill
```

## 原工具兼容范围

集成原工具必须保留锁定上游的选项、默认行为、参数边界、标准输入输出、退出码和产物语义。SDK 脚本负责原样转发，标准服务 snapshot 的分派同样受此要求约束。禁止内嵌工具可执行文件后解包启动；工具实现由 dm 链接或直接调用。内部复用 BuildRequest、Project、Compiler 时不能继承 dm 专属策略。没有目标 Debug runtime 不等于没有宿主 JIT 或 Dart 断言能力；具体区分见[能力边界](ORIGINAL-TOOL-CONTRACT.md)。

Dart 入口使用官方 dartdev 的全局参数、帮助、analytics 生命周期和命令流程。已接入 pub、format、analyze、create、fix、migrate、doc、info、test、build cli、install、installed、uninstall、七组开发服务、文件/Kernel 运行，以及 compile exe/aot-snapshot/jit-snapshot/kernel/js/wasm（含隐藏的 js-dev）。analyze 使用官方 LSP 分析流程；run 支持工程默认入口、包名/可执行名、官方缓存和 resident compiler。`dm dart2js`、`dm dart2wasm` 提供底层编译器入口；raw dart2js 保留上游快照的 invoker 检查（默认推荐 `dm dart compile js`），不会擅自标记为 dart_cli；`dart compile wasm` 用标准 `-o 输出 输入`，底层 dart2wasm 用两个位置参数。

底层 `dm dart2wasm` 仅在调用方未提供 `--platform` 和 `--libraries-spec` 时补 SDK 的默认 platform。显式提供任一项时保留原参数；两项同时提供仍按上游互斥规则报错，重复同项仍由上游决定最后值。标准 `dm dart compile wasm` 与上游一样主动选择普通或 `--standalone` platform；额外 `-E--platform=...` 可覆盖它，`-E--libraries-spec=...` 会与已选 platform 冲突。此规则已在 R06 维护源码修复，已发布 SDK 尚未更新。

最小 bootstrap 提供 `dm run build`（仅 macOS arm64 release、exe）、gen_kernel 和 macOS release gen_snapshot。构建接口及 flags 规则与完整 SDK 相同，原生后端集合不同。

## 工具链自动发现

以下是 macOS ARM64 构建宿主上 dmr / 公开构建 API 的规则。只检查当前目标所需的工具链；切换 exe / c-archive 或 Profile / Release 不改变查找顺序。`dmr test` 构建宿主 AOT 程序时沿用 Apple 查找规则，`dmr gen_snapshot` 仅生成快照，不查找 NDK / Xcode。

### Android NDK

按以下顺序查找，使用第一套完整安装：

1. `ANDROID_NDK_HOME` 指向的 NDK 版本目录。
2. `ANDROID_NDK_ROOT` 指向的 NDK 版本目录。
3. `ANDROID_HOME/ndk/` 下已安装的版本。
4. `ANDROID_SDK_ROOT/ndk/` 下已安装的版本。
5. `$HOME/Library/Android/sdk/ndk/` 下已安装的版本。

每个 SDK 根目录内按 `source.properties` 的 `Pkg.Revision` 数字版本降序检查；不是按路径字符串排序。空环境变量忽略，无效或不完整的候选继续回退。完整安装需有 `source.properties` 和 `toolchains/llvm/prebuilt/darwin-x86_64/bin/` 下的 `clang`、`clang++`、`llvm-ar`、`llvm-nm`、`llvm-strip`、`llvm-objcopy`。目录名 `darwin-x86_64` 是 NDK 的标准宿主工具目录名，在 macOS ARM64 主机上也使用该位置。

找不到时，错误会列出搜索路径，提示在 Android Studio → SDK Manager → SDK Tools 安装 **NDK (Side by side)**。自定义安装可设置上述环境变量；不需要传命令行路径。

### OHOS Native SDK

按以下顺序查找：

1. `OHOS_NATIVE_HOME`。
2. `OHOS_NDK_HOME`。
3. `/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native`。

对于每个候选，依次检查目录本身、其 `native/` 子目录、其 `openharmony/native/` 子目录。环境变量因此既可指向 Native SDK 本身，也可指向包含它的上层 SDK 目录。空值忽略，失效或不完整的路径继续回退。

完整安装需有 `llvm/bin/` 下的 `clang`、`clang++`、`llvm-ar`、`llvm-nm`，以及 `sysroot/usr/lib/aarch64-linux-ohos/libc.so`。全部不可用时报错，列出候选路径，并提示在 **DevEco Studio → SDK Manager** 安装 Native SDK，或设置上述环境变量。

### macOS / iOS / iOS Simulator

通过 `/usr/bin/xcrun` 查找 SDK、编译器和归档工具，遵循 Apple 的选择规则：设置 `DEVELOPER_DIR` 时使用该 Developer 目录，否则使用 `xcode-select` 当前选择。

| 目标 | xcrun SDK |
|---|---|
| `macos-arm64` | `macosx` |
| `ios-arm64` | `iphoneos` |
| `ios-simulator-arm64` | `iphonesimulator` |

macOS 构建可使用包含 macOS SDK 的 Command Line Tools 或完整 Xcode；iOS 两个目标需要完整 Xcode 和相应平台 SDK。缺少时保留 `xcrun` 的错误诊断。可通过 `xcode-select --print-path` 查看当前选择；安装完整 Xcode 后，用 `sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer` 选择，并完成首次启动及许可确认。

自定义安装示例（均非必填）：

```sh
ANDROID_NDK_HOME=/opt/android-ndk dmr build -target android-arm64
OHOS_NATIVE_HOME=/opt/ohos-sdk/native dmr build -target ohos-arm64
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer dmr build -target macos-arm64
```

本节针对 SDK 用户的 dmr 命令。离线源码维护入口 `build.sh` 的宿主预检和维护专用选项另见[离线工程 README](../dm-offline/dm/README.md)，原版 SDK 工具的选项继续保持上游行为。

## 测试

`dart test` 保留官方 JIT 测试流程。`dmr test` 使用工程已解析的 `package:test` 发现、调度和报告测试；
每个测试文件编译为独立 AOT 可执行文件，缓存有效时直接复用，然后运行该文件，通过本机 socket 与调度器通信。
调度器以 JIT 运行，测试套件主体在 AOT 程序中运行；`spawnHybrid*` 等由调度器执行的辅助代码仍可能使用 JIT。
先由用户执行 `dart pub get`，工具不修改 pubspec，也不自动下载测试依赖。

```sh
dmr test
dmr test --name='my test' --reporter=expanded test/unit_test.dart
dmr test -C /path/to/project -o ./build/tests -mode profile -v --tags=fast
dmr test -pipeline=+constant-obfuscation test/unit_test.dart
dmr test -h       # dm 专属选项
dmr test --help   # package:test 选项
```

默认 `-C` 为当前目录，默认输出根目录为 `<工程>/build/dmr-test/`；
显式 `-o` 相对调用目录解析，`-C` 不修改调用者的 PWD。
`current/` 只保留最近一次 runner、配置和 run.json；`suites/<测试URI哈希>/` 按测试文件保存
bootstrap、AOT 程序、原生符号、编译日志及缓存记录，每个文件只保留一个编译版本。
相同源码、传递依赖、包配置、SDK/工具链、runtime 档位和 pipeline 有效开关时复用程序，但仍重新执行测试；
名称/标签/报告筛选以及 `-v` 不触发重编译。内容哈希校验不依赖文件修改时间。
输入变化或产物损坏会删除旧版本并重编译；编译失败不会回退执行旧程序。
切换 Profile/Release 时替换该文件已有版本，删除测试文件后自动回收对应缓存。
旧版已识别的 `run-*` 历史目录会自动清理；其他文件不删除。
同一输出根目录的并发调用通过文件锁串行执行；过滤执行不会清空其他仍存在的测试缓存。
`current/run.json` 记录 `cache_hits/cache_builds`，`-v` 额外显示缓存命中/重编译。
临时文件仅在 `current/tmp/` 存放，结束时删除；重复执行覆盖最近日志，不累积历史副本。
典型输出布局如下；目录名称固定，不按运行次数新增副本：

```text
<工程>/build/dmr-test/
  dmr-test.json              # 输出目录归属
  test.lock                  # 并发锁文件，运行结束后保留
  current/
    runner.dart
    request.json
    run.json                 # 最新运行结果与缓存统计
    tmp/                     # 运行结束后删除
  suites/<测试URI哈希>/
    bootstrap.dart
    suite.json
    cache.json
    cache-use.json
    compile.log              # 最新编译/缓存日志
    aot/                     # 程序、符号、manifest、依赖与阶段日志
```

停止使用该目录的测试进程后，可以删除整个输出目录以清空缓存。不提供跨输出目录的全局缓存。
默认 release，`-mode profile` 可切换 runtime；`-v` 将真实编译阶段日志输出到 stderr。
package:test 选项保留原版拼写，stdout 用于测试报告，包括 JSON 报告。
支持测试发现、名称/标签筛选、分组、异步、setUp/tearDown、跳过、并发、配置文件及原版退出码。

当前只在宿主 macOS arm64 执行，不提供设备部署或跨平台测试。
遵循项目 AOT 规则，Dart `assert` 关闭，`expect` 等测试断言正常执行；依赖 assert 的测试需调整预期。
不支持浏览器、JIT/source 编译器、断点调试、coverage、预编译输入和 Native Assets hooks。
测试入口调用 `exit` 或启动失败会报告套件加载失败，不会一直等待握手。

`dm/test/verify_build.dart` 校验默认配置、引号/空格/重复 flags、实际前后端和 clang++ 透传、-v 日志、路径基准和错误拒绝，以及两档 runtime 的条件导入签名、程序参数、异步退出和 Dart 堆栈格式，纳入默认 tools 组。verify_tools 同时覆盖原版 gen_snapshot 不解析专属参数及专属入口后端选择；smoke 和多平台 AOT 测试均使用新 build 入口。


## 官方 executable 命令

`dm dart compile exe [原版选项] <入口>`（或 SDK 的 `dart compile exe`）复用共享编译器的原版工具内部入口；公共 dm build API 的产品策略单独保留。
保留官方双减号、`-o/--output` 文件路径、`-S/--save-debugging-info` 精确文件路径、`-D`、包配置、实验、depfile、recorded uses 和额外前后端参数；默认输出 `<入口去扩展名>.exe`。成功删除临时构建目录，失败保存诊断路径。命令行使用 Release，Profile 仍通过 dmr/API 选择。

当前实现缺口：exe 仅具备 macOS/Android arm64 所需的后端、runtime 和链接支持，其他 OS/架构缺失对应物料或链接支持。R04 已将 hooks 策略与 dm 专属检查隔离，原版入口沿用上游依赖图和资产处理；R02 已隔离额外参数/define 的产品禁令，R03 已恢复原版 AOT 的 --enable-asserts。剩余目标能力缺口见 R12，不能作为原工具的产品豁免。原版自身的 AOT、快照格式、ABI 与目标匹配校验仍保留；新增后端能力不由本约定自动授权。R02/R03/R04 修复及测试见问题列表。

## 工程与源码命令

以下命令已接入锁定 Dart 3.14.2 的实现；兼容目标是保留原选项、模板、诊断与退出码。当前剩余差异见复核列表，不能将“已接入”视为整条流程等价：

```sh
dart create --template=package my_package
dart fix --dry-run
dart fix --apply --code=unused_import
dart migrate --dry-run --target-sdk=3.13.0
dart migrate --apply --target-sdk=3.13.0 --step=prepare,bump
dart doc --output=doc/api
dart info
dart info record-performance --help
dart test --reporter=expanded
dart test --name='my test'
```

这里的 `dart` 均等价于 `dm dart`。`create` 默认执行 pub get，可用 `--no-pub` 跳过。
当前 `migrate` 用于迁移到更新 SDK 的语法和约束，采用本版本上游实现。
`info` 保留 dump 和 record-performance 子命令，默认隐藏工程路径。

`fix`/`migrate` 通过 LSP 启动同一个 dm 的内部 analysis-server 入口；分析服务代码编进 dm。
`doc` 使用 SDK 的 bin/resources/dartdoc/resources 静态资源，等待生成完成并返回结果。
`test` 解析用户工程自己的 package:test，保留上游依赖准备、编译缓存、参数透传和执行结果；没有固定内嵌某个 test runner 版本。
测试所需前端服务也编进 dm。bin/snapshots/frontend_server_aot.dart.snapshot 是明确的 shell 转发文件，供现有 frontend_server_client 的标准路径检查兼容使用；bin/dartaotruntime 仅对该 SDK 自有入口转到 dm internal frontend-server，普通用户 AOT 快照仍交给原生运行器。R01 已在维护源码修复：frontend 不覆盖调用者的 platform、mirrors 或 product，仅在缺少 sdk-root 时补可移动 SDK 位置；resident 保留上游请求处理，工具修复尚未进入已发布 SDK。
不执行或解包独立工具二进制。原版 `dart test` 不继承 `dmr test` 的 AOT/hooks 策略；R04 已保留其原版 hooks 开关及资产构建/加载流程；宿主 JIT 的源码前端/调试能力与验证范围见 R11。测试其他平台/编译器所需的真实工具链能力单独核对。

`dm/test/verify_dartdev.dart` 纳入默认 tools 验收，覆盖模板、修复/迁移实际编辑与 dry-run、HTML/资源、info、工程 test 解析、异步/断言/多套件/过滤、报告、缓存和失败退出码。测试工程与缓存只生成到 build/。


`dart compile` 的格式入口已补齐：

| 子命令 | 产物与执行方式 |
| --- | --- |
| `kernel` | 默认 `<入口去掉.dart>.dill`；`dart run 文件.dill`；支持 packages、defines、实验、depfile、link-platform、embed-sources 和额外前端选项 |
| `jit-snapshot` | 默认 `<入口去掉.dart>.jit`；实际执行一次训练，入口后的 argv 原样传递；`dart run 文件.jit`；可启用断言 |
| `aot-snapshot` | 默认 `<入口去掉.dart或.dill>.aot`；`dartaotruntime 文件.aot`；macOS/Android/iOS/Linux arm64 Release，原生 ELF snapshot，不包含 runtime |
| `exe` | 独立可执行文件；使用公共构建 API，和匹配 runtime 静态链接 |
| `js` / `wasm` | 官方编译器；Wasm 默认优化调用进程内 Binaryen，显式指定优化器路径时调用该程序 |
| `js-dev`（隐藏） | 官方 DDC，缺省发现 SDK 自带 outline/libraries；显式 summary 按原规则推导 libraries，保留 worker/batch 参数 |

`compile` 子命令直接复用锁定上游的 parser、帮助、参数默认值和 UsageException。kernel 完整保留原命令流程；0010 patch 仅把内部编译器启动替换为同一 dm 的 gen_kernel 子进程，保留参数生成、输出捕获和错误处理。exe/aot-snapshot/wasm 的 recorded-uses 前置校验调用上游 handleRecordedUses，JS 保留其原版预检；当前 Dart 版本已默认启用 record-use，不额外要求实验开关。Wasm 编译成功输出原版 Generated 信息，standalone 另输出使用说明；dry-run 或失败不输出成功信息。

JIT snapshot 恢复上游训练流程，源码直接由宿主 JIT 内嵌的原版 Kernel service 编译，不再手工预编译临时 Kernel 或合并依赖文件。depfile 由训练 VM 在成功结束时写出；训练失败保留既有文件，路径转义/Kernel 输入/诊断遵循原实现。训练进程仍为同一 dm 的链接 JIT，不释放独立 VM 工具。运行时 .dart isolate 与调试能力见 R11。

`dart compile --help`、`dart help compile` 和 `dart help compile <格式>` 均可使用。缺少格式、未知格式或适配器参数错误返回 64；缺失源文件/不可写输出返回 255；Kernel/AOT 编译错误返回 254，JIT 训练退出码由 VM 保留。普通快照输出不会自动创建父目录。

目标选项的缺省值与重复值按锁定上游规则解析：未指定的 OS/arch 使用当前宿主，重复项取最后值。R12 已分开快照与可执行文件的资源需求：`aot-snapshot --target-os=linux --target-arch=arm64` 可直接使用已有的 Linux 后端，无需 Linux runtime；Android/iOS 使用已有后端作为 dm 扩展。exe/build cli/install 则要求精确匹配的 Release runtime 与链接支持，能力不足时返回 128 并保留既有输出。当前缺少 Linux glibc runtime、x64/ARM32/RISC-V 等后端以及 sanitizer 归档，未宣称完整覆盖原版所有交叉编译目标；新增这些资源需要单独评估。跨平台 snapshot 本轮仅验编译和 ELF/架构，执行必须使用匹配平台的 runtime。

AOT snapshot 是原版格式产物，与 `dmr build -buildmode c-archive` 的完整业务/runtime 静态库不同，不能将它作为独立 C ABI 库。当前 compile 使用 Release 后端，Profile 由 dmr/API 选择；JIT 训练支持 Dart 断言。R02 已取消原版 compile 的额外参数/define 禁令与强制 no-support-mirrors，AOT/mirrors 组合由上游 CFE 判断；R03 已恢复 exe/aot-snapshot/build cli 的 --enable-asserts，默认关闭；R04 已恢复 hooks 的逐命令上游规则：kernel/JIT 编译不运行 hooks，exe/aot-snapshot 对 bin 入口仍保留上游 build-hooks 拒绝条件。原版 AOT 使用同一 dm 程序子进程中的已链接原版 gen_snapshot CLI，保留原生 parser、默认值和诊断；dm 专属 API 继续使用可返回的进程内后端。仅 Product platform 默认值本身不构成回归，因为上游 compile kernel 默认也采用此配置；应逐命令保留上游实际语义。

Wasm 的 verbose、dry-run、CFE 崩溃诊断及退出码沿用锁定上游入口。默认优化使用内置 Binaryen，不查找 PATH 中的 wasm-opt；`dm dart2wasm --wasm-opt=<路径>` 或 `dart compile wasm -E--wasm-opt=<路径>` 则按上游方式执行指定程序，保留相对/绝对/文件 URI、重复选项的最后值和失败信息，不将无效路径回退为内置工具。`--wasm-opt-process-limit`（标准 CLI 使用 `-E` 转发）控制显式外部优化器的多模块并发，`-1` 不设上限；不运行 opt 阶段时不调用优化器。默认内置调用仍在当前进程执行。

隐藏 `js-dev` 保留 DDC 本身的参数行为，包括帮助需要同时提供 `-o <路径>`；未知参数的处理由原编译器负责。

JIT snapshot 与生成时的 VM 构建配置绑定。非 Product 宿主会恢复训练 isolate 中的断言状态；使用 --enable-asserts 训练的快照无需再指定该参数即可加载并保留断言。其他真实不兼容情形保留 VM 原诊断。

## SDK 开发服务

以下命令复用锁定 Dart SDK 的官方参数解析与服务实现，`dart` 是 `dm dart` 的脚本入口：

| 命令 | 实现及传输 |
|---|---|
| `dart language-server` | Analysis Server，默认 LSP；保留 `--protocol` 和 `--no-use-aot-snapshot` |
| `dart debug-adapter` | DAP stdio；保留 `debug_adapter` 别名与 `--test` |
| `dart devtools` | DevTools HTTP 服务及完整离线 Web 界面（2.61.0） |
| `dart development-service` | DDS，连接目标 VM Service |
| `dart tooling-daemon` | DTD，WebSocket/SSE 与官方 machine 模式 |
| `dart mcp-server` | 内置 dart_mcp_server 1.2.2，stdio MCP |
| `dart compilation-server start/shutdown` | 常驻前端启动、复用与关闭，保留 info-file 选项 |

服务的 Dart 实现编译进同一个 dm；前端、Analysis Server 和 DDS 的进程隔离使用同一个 dm 的内部入口。DevTools/DDS 托管的 DTD 使用同程序 isolate 入口，不加载外置 snapshot。`bin/snapshots/` 对应路径是明确标注的 shell 转发脚本，供官方调用方和 IDE 的 SDK 路径约定使用。SDK 的 `dart` / `dartaotruntime` 只对本 SDK 的这些路径做服务分派，外部同名文件仍交给原运行逻辑。

`language-server` 的 AOT / 非 AOT snapshot 选择均进入同一个已链接的官方 Driver，协议与分析功能一致；本 SDK 不另交付服务 JIT snapshot。

本版本官方 `mcp-server` 优先运行 SDK 随附的 snapshot，缺失时回退解析并运行 Pub 上的 `dart_mcp_server@`。dm 使用内置 1.2.2 及其依赖，对应前一种离线集成路径；更新随 SDK 构建进行，无需首次启动下载。MCP 工具中的在线包搜索等功能仍需网络。

DAP、DDS、DevTools 和 MCP 保留其官方服务功能，实际可用的调试/分析操作取决于目标 VM。dm 的业务 Profile AOT 支持 VM Service 与性能分析；业务 runtime 不增加断点调试、热重载、反射能力，Release 业务 runtime 不提供 VM Service。


## CLI 应用构建与全局安装

`dart build cli`、`dart install`、`dart installed`、`dart uninstall` 使用锁定官方版本的命令与参数解析。它们属于 `dm dart ...` 命名空间，`dmr build` 仍是独立的项目构建接口。

```sh
dart build cli --target bin/tool.dart -o build/cli-output
dart install ./path/to/package
dart install 'package_name@^1.0.0'
dart installed --all
dart uninstall package_name
```

`build cli` 保留默认 bin/ 单入口查找、显式 --target、--packages、--root-package、--depfile、--verbosity、--target-os/--target-arch 与输出保护；产物为 `<output>/bundle/bin/<入口名称>` 与 `bundle/lib/`。复用共享编译器的原版内部入口，AOT 与匹配的 Release runtime 静态链接，原生符号文件保留在产物旁。macOS/Android arm64 可构建独立程序；目标预检根据 SDK 的 Release 后端、精确 ABI 的 runtime 及现有可执行链接能力判断，在删除输出前完成。Linux arm64 仅有快照后端，没有对应 libdm_runtime.a，不能使用 OHOS musl runtime 代替；不下载缺失资源。锁定上游在 macOS 仅允许 sanitizer=none，其他值保留原 parser 的错误/退出码。`--enable-asserts` 同步传入前端和 gen_snapshot；现有 Release runtime 能执行主 isolate/子 isolate 的断言，无需运行时额外开关。dm 专属构建和 public build() 保持断言关闭。

`install` 保留官方的本地路径、Git、托管包与 descriptor 解析、Pub 依赖解析、executables 映射、多入口构建、升级和 --overwrite 冲突处理。按照本锁定版本的实际实现，安装包必须声明非空 pubspec.executables，不会自行推断 bin/ 全部入口。安装到官方 Dart 数据目录的 install/bin 与 install/app-bundles；可用 DART_DATA_HOME 显式指定根目录。安装后的命令为独立可执行文件，不需要原工程或 SDK 才能运行。`installed`/`--all` 与 `uninstall` 复用官方的活动状态、版本、来源和链接归属管理。

原版 `build cli` / `install` 已恢复锁定上游的 hooks、原生资产构建与打包流程：按根包及 dev-dependency 规则选图，执行 build hook，CFE 生成 recorded uses 后执行 link hook，再将资产映射加入 AOT 并打包动态库/数据。多入口共享链接结果；`--root-package` 上下文直接传给上游资产构建器，显式值优先于入口所属包。按上游路径文本规则判断所选根包的 bin/lib 入口并排除 dev 依赖；test/ 和包外入口包含该根包的 dev 依赖。该路径判断不解析符号链接的物理归属。source-only 编译器只消费 package_config，不重新选 hooks 图。保留上游对静态链接 CodeAsset 的拒绝。dm 专属构建/API 继续拒绝 hooks。

`verify_cli_bundles.dart` 纳入 tools 默认验收，覆盖实际 macOS bundle 执行、Android arm64 交叉构建及符号输出、参数与退出码、依赖文件、输出替换/保护、hooks 执行及错误传播、本地/Git/托管安装、版本升级、多入口、名称冲突、活动状态和卸载。测试安装根、Pub 缓存与本地 registry 都位于指定 build/ 测试目录内。


## run、analyze 与全局选项

`dart run` 复用官方 dartdev 的入口解析：不传入口时运行 `bin/<包名>.dart`，支持文件、文件 URI、`包名`、`包名:可执行名`、`:可执行名`，以及远程包描述符。远程包构建沿用 install 和 dm 的 AOT/runtime 输出。`--eval`/`-e` 使用官方依赖解析；应用入口后的参数原样交给程序。直接文件与原版认可的 URI 入口按锁定 native driver 判断，原始 argv 整体交给 VM，不再额外进入 Dartdev 的 telemetry/环境生命周期。data URI 由 `dartvm` 支持；本锁定版本的 `dart` 驱动将其当作未知命令，保持该诊断。

普通包执行复用 `.dart_tool/dartdev/bin/` 中的官方 snapshot/depfile/元数据缓存；元数据使用 `dm-linked-jit-v3` 宿主标记，防止与同版本标准 SDK 或旧强制 Product 前端策略的缓存混用。前端由同一个 dm 的 internal frontend-server 进程执行。defines/assertions 等影响编译的参数显式绕过普通缓存，交给链接前端处理，避免读取不匹配的常量或断言结果。`run --resident`/`-r` 则使用官方常驻前端协议与缓存，支持 `--resident-compiler-info-file`、配置变化、源码增量和服务复用；用 `dart compilation-server shutdown` 关闭。

R13 按锁定版本 `runtime/bin/dartdev_options.cc` 分配参数，不再把所有顶层选项当作 Dartdev globals 或编译器选项。顶层 `-D` 属于执行 VM，不变成 compile 的 define；编译常量应写在叶子命令后，例如 `dart compile kernel -Dkey=value main.dart`。顶层 `--packages=...` 按原驱动紧接命令转发，放在 `compile` 前会产生原版 compile 组的用法错误，不能静默忽略或自动移入 kernel 子命令。顶层实验开关用于原 Dartdev 的能力/合法性判断，不额外注入 compile/analyze 叶子。`run` 的 VM 参数按原驱动的参数表、脚本边界和顺序收集；空格形式的裸 `--define`/`--packages` 不改写，保留该版本 JIT 的拒绝。`-e`/`-P` 的分离值和 `run --` 则按上游专门处理。宿主 JIT 现使用优化的非 Product 配置，原版 VM 处理 observe、VM Service、暂停、profiler/timeline 等选项，并提供运行时源码编译、反射和热重载。R04 的 hooks/Native Assets 流程保留；dartvm/直接源码加载遵循原版 Kernel service 规则。移动端业务 runtime 的 Release/Profile 配置不变，实际测试范围见 [JIT 状态](JIT-CAPABILITY-STATUS.md)。

`dart analyze` 使用同一程序内置的 analysis-server，通过官方 LSP 协议分析；支持默认目录、多个文件/目录、default/machine/json 输出、memory、plugins、packages、cache、实验选项及 fatal-warnings/fatal-infos。保留官方退出码：成功 0、info 1、warning 2、error 3、分析服务失败 4、用法错误 64；fatal 开关可改变 info/warning 是否令命令失败。

分流后的命令选项继续使用官方 dartdev parser 和 analytics 实现，包括 `--verbose`/`-v`、`--diagnostics`、`--enable-analytics`、`--disable-analytics`、`--suppress-analytics`、兼容的 `--[no-]analytics`，以及 native driver 的 `--disable-telemetry` 持久关闭兼容别名。持久偏好沿用官方用户配置位置；`DASH__SUPPRESS_ANALYTICS` 和 CI 自动抑制遵循上游规则。环境更新通过官方 VM-host 协议落实到进程，采用上游非覆盖语义。调用者已有的 `DART_ROOT` 保留；Dartdev 仅在未设置时补 SDK 根目录，直接 VM 文件入口不补该值。程序与子服务继承相应环境。测试使用独立 HOME，避免修改用户偏好。

## OHOS ARM64 静态嵌入

`./build.sh` 默认构建和发布 `ohos-arm64` 的 Profile/Release runtime 及对应编译后端，无需启用选项或传工具链路径。
业务使用 `dmr build -target ohos-arm64 -buildmode c-archive`；
CLI 和公共 API 默认从 OHOS_NATIVE_HOME/OHOS_NDK_HOME、DevEco 默认目录自动查找工具链；均找不到时报错。该目标使用 Linux ARM64 代码生成与 OHOS ABI，
不使用 Android runtime。exe 支持 macOS、Android、OHOS arm64；完整构建和验收说明见 [OHOS.md](OHOS.md)。

## gen_kernel 批处理

`dm gen_kernel` 与 SDK `bin/utils/gen_kernel` 在参数末尾为 `--batch` 时采用锁定上游的批处理协议：从 stdin 逐行读取编译参数，输出 `>>> BATCH START`、每项 `>>> TEST PASS/FAIL/CRASH` 及 stderr 的 `>>> EOF STDERR`。空行结束批次并输出汇总；直接 EOF 不补汇总。上游按空白分词，不解析 shell 引号；可用相对路径处理工作目录含空格的情况。每次正常返回（包括编译/用法错误）后重建 AST 调试名字表；发生异常后继续下一项。内部构建 API 的单次 Kernel 编译及扩展管线不进入 stdin batch 循环。
