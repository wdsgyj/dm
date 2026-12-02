# 构建分析物料

`dmr build` 在 exe 和 c-archive 模式下默认保留分析资料，支持全部已支持目标及 Profile/Release。它们用于后续体积归因及 crash 符号还原；本阶段尚未提供分析命令。

## 保存位置与用途

`-o` 指定整个输出根目录；默认是调用目录下的 `./build`，不随 `-C` 改变。构建开始会输出各类文件的保存位置。

```text
<输出根目录>/
  <程序> / lib<包名>.a          最终可执行文件或完整静态库
  <程序>.manifest.json         构建配置、输入身份、最终产物及物料哈希
  analysis/<程序>/            长期分析资料，同名程序重建时替换
    index.json                物料索引、路径基准、最终产物身份
    instructions.json         Dart AOT 函数/桩代码大小
    inputs.json               runtime/原生归档成员及哈希、生成对象身份、工具链版本
    symbols.txt               strip 前的最终映像符号；静态库则为归档符号
    link.map                  仅 exe：最终链接映射，Apple ld64 或 ELF lld 格式
    archive-members.txt       仅 c-archive：最终归档成员目录
  symbols/
    native/<程序>.dSYM/       macOS exe：配套 C/C++ 符号
    native/<程序>.sym         Android/OHOS exe：配套 C/C++ 符号
    dart/<程序>-<目标>-<档位>.dmsym  Dart DWARF＋可选混淆映射符号包
  pipeline/<package>/<程序>/  编译中间件持久物料，同名程序重建替换
    report.json / report.txt  dm_constant_obfuscation：位置、转换/保留原因及比例
  logs/                       阶段命令、输出、耗时和诊断，可清理
  work/<程序>/                临时 Kernel、汇编、对象和链接归档
```

`work/` 在成功后删除，失败时保留以便排查。`logs/` 与长期分析/符号资料隔离；不需要诊断历史时可以删除。同一个输出目录和程序名重复构建会替换物料及同名日志，不增加时间戳副本。请为不同目标和 runtime 档位指定不同 `-o`，不要并发写入同一输出目录。

最终产物、manifest、`analysis/`、`symbols/`、`pipeline/` 应作为一组保留或归档。不要把另一轮构建的符号用于旧产物。`-debug-info dir` 仍尊重显式位置；指定输出目录之外的符号目录时，归档和搬移时也要保留对应文件与路径关系。

Release 默认开启混淆，Profile 默认关闭；`-obfuscate` / `-no-obfuscate` 可覆盖。默认 Release 的 `.dmsym` 符号包（DWARF＋混淆映射）保存在 `symbols/dart/`，还原堆栈时需使用同次构建的符号。

符号索引只收录本轮实际生成的精确文件，不按文件名前缀扫描共享目录；关闭混淆且仍要求调试信息时，同名符号包替换为不含映射的版本；旧零散符号不会被登记成新产物的配套资料。用户目录中的其他文件仍保留，以当前索引确定有效的配套符号。

还原原生地址时，向符号化工具指定实际 `.sym` 或 `.dSYM` 路径。ELF 的 `.gnu_debuglink` 只记录符号文件名；符号已分目录保存，使用调试器自动查找时需将 `symbols/native/` 加入其符号搜索目录。

静态库保留自身和 runtime 的原生 DWARF，不额外复制整个 runtime 或所有对象。它尚未进行宿主最终链接，因此没有最终链接映射和独立的最终映像符号包；接入 Kotlin/Swift/C 等宿主时，需要在宿主链接阶段另外生成 link map，并在 strip 前提取最终符号。

## 索引与解释

中间件的文件独立登记在 manifest 的 `pipeline_files`，不进入 `analysis_files` 或 `symbol_files`；路径相对于输出根目录。失败构建的报告仅说明中间阶段执行过。

`analysis/<程序>/index.json` 在成功取得最终产物后写入，包含最终文件 SHA-256、大小、目标、runtime 模式、program ID、runtime build ID，以及各项物料和符号哈希。缺少索引的目录可能是失败构建的未完成资料，不应视为完整分析包。manifest 的 `analysis_files` 还包含索引本身的哈希。

索引中的 `link_map`、`symbols`、`instruction_sizes`、`inputs` 相对于索引目录；`build_output_directory` 给出索引到输出根目录的相对路径。`artifact`、`files` 的键和原生/Dart 符号路径默认相对于输出根目录，分别由对应的 `*_relative_to` 字段说明；显式外部符号路径可能含 `..`。输入来源和原始 link map 中的路径描述构建时的输入身份，其中临时对象可能已经删除，不代表它们仍可打开。分析所需的成员、符号、地址和哈希保存在长期资料中。

`instructions.json` 是 gen_snapshot 原生输出，记录库 URI、类、函数/桩名称及快照指令大小（`l/c/n/s`）。它不是完整文件大小清单，不能直接当作最终 text section 大小：原生代码、链接裁剪、对齐、数据段和容器开销需要结合 link map 与最终文件分析。混淆构建中的名称以编译器输出为准，保留包含匹配混淆映射的 `.dmsym` 符号包供还原。

用户经 `-ldflags` 指定 link map 时继续尊重原目标位置，同时将该映射保存到 `analysis/<程序>/link.map`，保证标准分析包完整。默认生成的 map 使用独立 linker 参数传递路径，支持空格、逗号和中文。AOT 指令大小输出位置由构建流程管理，不能经 `-sflags` 覆盖。

## 公共 API 与官方兼容入口

`BuildRequest.retainAnalysis` 默认 `true`；`BuildArtifact.analysisFiles` 返回相对于输出根目录的物料路径及 SHA-256。自定义 emitter 可通过 `CompiledProgram.analysisDirectory` 写入最终映像 map/符号；未提供时索引对应字段为空，不伪造最终链接资料。自定义 emitter 应在 strip 前保存符号，并在返回前完成最终签名。

官方 `dart compile exe` 和 `dart build cli` 适配器使用临时构建目录，显式关闭长期分析输出，保留原有输出契约：配套原生符号仍位于指定的可执行文件旁。它们与 `dmr build` 的目录型输出不同。官方 `dart compile exe --save-debugging-info` 保留原始 DWARF 输出；公共 API 默认 `DartSymbolFormat.bundle`，显式 `DartSymbolFormat.raw` 可保留原始 DWARF/JSON 输出契约。

SDK 自身的构建分析保存在离线工程的 `build/metadata/` 组装记录中，不复制进 SDK。其索引通过 `sdk-directory` 明确引用伴随记录的 SDK 中的 `bin/dm` 与 `symbols/dm.dSYM` 及 `symbols/dart/*.dmsym`，避免引用已经清理的编译目录。发布后仍以配套 layout/package 元数据和哈希确定 SDK 身份。
