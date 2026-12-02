# 编译 pipeline：使用与中间件开发

编译 pipeline 在 Dart 前端与 AOT 后端之间提供内存 Kernel IR 扩展点。中间件接收 `Component`，分析或修改后返回 `Component`，可以另行输出报告。它适用于可执行文件和静态嵌入构建，共用同一套接口。

本文先介绍命令行使用，再说明如何编写、注册和验证中间件。入口行为与产物生成的扩展见 [构建行为 API](BUILD-BEHAVIOR-API.md)，内置常量转换的完整边界见 [dm_constant_obfuscation](../dm-offline/dm/packages/dm_constant_obfuscation/README.md)。

## 使用内置扩展

在已执行 `dart pub get` 的业务工程中运行：

```sh
# 启用字符串、字节序列常量混淆，输出到当前目录的 build/
dmr build -pipeline=+constant-obfuscation

# 同时输出各编译阶段的详细日志和耗时
dmr build -pipeline=+constant-obfuscation -v

# 静态库与 AOT 测试也支持相同的选择器
dmr build -buildmode c-archive -pipeline=+constant-obfuscation
dmr test -pipeline=+constant-obfuscation --reporter=expanded

# 关闭；同名扩展以后一次设置为准
dmr build -pipeline=constant-obfuscation -pipeline=-constant-obfuscation

dmr help build
dmr help test
```

`-pipeline` 可重复，也可一次传入逗号分隔的选择器：裸名称和 `+name` 表示开启，`-name` 表示关闭。未知名称、空名称都报错，包括尝试关闭未知扩展。选择器的先后只决定开关状态；执行顺序由内置注册表决定。

当前只有内置扩展 `constant-obfuscation`，Release、Profile 均默认关闭。它与后端的方法名混淆 `-obfuscate` 独立：后者默认在 Release 开启、Profile 关闭。开启其中一个不会自动开启另一个。

这些选择器属于 `dmr build/test`；官方兼容入口 `dart compile`、`dart run/test` 和 legacy `gen_snapshot` 不应用它们。`-pipeline` 只选择已编入工具的扩展，不接受 Dart 文件路径、package 路径或网络插件地址。

## 执行位置与数据流

```mermaid
flowchart TD
    A[源码与依赖] --> B[CFE：常量求值、模块级转换]
    B --> C[内存 Component]
    K[已链接 Kernel 输入] --> C
    C --> D[中间件 1 → 结构验证]
    D --> E[中间件 2 → 结构验证]
    E --> F[VM 全局转换、TFA、裁剪]
    F --> G[最终 Kernel 序列化]
    G --> H[gen_snapshot：优化、名称混淆、机器码]
    H --> I[生成 exe 或合并静态库]
```

这里的 IR 是 Kernel AST 的内存对象图，不是源码 AST。CFE 已完成常量求值和模块级转换，普通字符串可能表现为 `ConstantExpression(StringConstant)`，而非 `StringLiteral`。输入若是已链接 Kernel，也不能恢复它先前已经折叠或裁掉的信息。目前没有常量求值之前的 hook。

每个程序在最终编译时执行一轮 pipeline；最初的签名探测不执行。多个程序分别执行，不能把一次回调当作整个工程构建的唯一回调。

同一轮中，各阶段串行执行，上一阶段返回的对象直接交给下一阶段，中间不做序列化。回调可以同步或异步，可以修改并返回原对象，也可以返回正确维护引用关系的新对象。后续官方分析使用转换后的 IR 重新建立分析信息。

## 公共 API

从 `package:dm/build.dart` 导入构建和 pipeline 接口；它也导出 `Component`。需要更多 Kernel 节点、visitor 或类型工具时，再导入锁定版本的 `package:kernel`。

```dart
typedef KernelTransformCallback = FutureOr<Component> Function(
  Component input,
  KernelTransformContext context,
);

// 注册描述：KernelTransform(name: ..., transform: ...)
// 有序管线：KernelPipeline(stages: [...])
// 构建入口：build(request, behavior: ..., emitter: ..., pipeline: ...)
```

`KernelPipeline.stages` 为不可变列表。阶段名称须非空、单行、不含 NUL，且整条管线唯一。建议用能说明用途的名称，例如 `my-package:inspect`；阶段名称不要求与 package 名相同。

每次回调收到的 `KernelTransformContext` 提供：

| 成员 | 含义 |
|---|---|
| `programName` | 当前程序名，作为报告目录的最后一级 |
| `target` | 目标平台，例如 `macos-arm64`、`android-arm64` |
| `runtimeMode` | `release` 或 `profile` |
| `inputKernel` | 此次输入是否为已链接 Kernel |
| `pipelineOutputDirectory` | 构建提供的绝对 pipeline 根目录 |
| `outputDirectoryForPackage(name)` | 创建并返回当前 package、当前程序的报告目录 |

通过 `BuildRequest(pipelineExtensions: ['+constant-obfuscation'])` 也可启用内置项。共同构建流程先执行启用的内置阶段，再执行显式 `pipeline.stages`，合并后重名会报错。关闭内置项不会删除调用者自行传入的阶段。要调整常量转换的参数或排列顺序，应关闭内置项并用 package API 自行注册。

## 编写一个独立中间件 package

推荐将 IR 操作放在独立 package，尽量只依赖 `kernel`；由构建驱动适配 dm 的上下文和文件输出。现有 [dm_constant_obfuscation](../dm-offline/dm/packages/dm_constant_obfuscation/README.md) 就采用这一结构。

在本离线工程中，新 package 放入 `dm-offline/dm/packages/<package>/`，并加入 `dm/pubspec.yaml` 的 `workspace`。例如：

```yaml
name: my_kernel_middleware
publish_to: none
environment:
  sdk: ^3.14.0
resolution: workspace
dependencies:
  kernel: any
```

这里的 `kernel: any` 由离线 workspace 的 override 解析到锁定 SDK 的源码，不表示可随意换用任意版本。使用现有离线构建流程准备依赖；不要把其他 SDK 的 Kernel package 混入。

下面是可放入 `lib/my_kernel_middleware.dart` 的最小分析中间件。它统计非 SDK 库的顶层过程与类，不修改程序：

```dart
import 'package:kernel/ast.dart';

Component inspectKernel(
  Component input, {
  void Function(Map<String, Object?> report)? onReport,
}) {
  final libraries = input.libraries
      .where((library) => library.importUri.scheme != 'dart')
      .toList();
  onReport?.call({
    'libraries': libraries.length,
    'top_level_procedures': libraries.fold<int>(
      0, (count, library) => count + library.procedures.length),
    'classes': libraries.fold<int>(
      0, (count, library) => count + library.classes.length),
  });
  return input;
}
```

计数针对进入本阶段的 IR，可能包括构建生成的桥接库及随后被裁剪的成员。需要只分析业务库时，应按 `Library.importUri` 筛选业务及其依赖，而非假设 `Component` 只包含当前工程。

## 接入构建驱动

驱动声明对 `dm`、中间件 package 的依赖后，组合公共 API。以下函数接收调用方已经配置好的请求和资源：

```dart
import 'dart:convert';
import 'dart:io';

import 'package:dm/build.dart';
import 'package:my_kernel_middleware/my_kernel_middleware.dart';

Future<BuildResult> buildWithAudit(
  BuildRequest request, {
  required Resources resources,
}) {
  return build(
    request,
    resources: resources,
    behavior: MainBehavior(),
    emitter: ExecutableEmitter(),
    pipeline: KernelPipeline(stages: [
      KernelTransform(
        name: 'my-kernel-middleware:inspect',
        transform: (input, context) {
          final directory = context.outputDirectoryForPackage(
            'my_kernel_middleware');
          return inspectKernel(input, onReport: (report) {
            File('${directory.path}/report.json').writeAsStringSync(
              '${const JsonEncoder.withIndent('  ').convert(report)}\n');
          });
        },
      ),
    ]),
  );
}
```

`resources` 由调用方打开并负责关闭。`MainBehavior + ExecutableEmitter` 构建标准 main 程序；换成 `ExportBehavior + ArchiveEmitter` 可构建 pubspec 路由的静态嵌入产物，pipeline 的注册方式不变。

自定义驱动需要维护端的源码 workspace 和匹配资源；发布的 SDK 不承诺附带可直接 `pub add` 的 `package:dm`。如果将驱动本身编译为独立 AOT 可执行文件，还需通过 `BuildRequest.nativeLibraries` / `exportSymbols` 链接所需原生后端入口。维护端后端归档不在产品 SDK 中重复分发。完整构建并执行驱动的写法见 [verify_kernel_pipeline.dart](../dm-offline/dm/test/verify_kernel_pipeline.dart)。中间件回调会随驱动一起编译成 AOT，无需运行时加载源码。

### 从分析扩展到 IR 改写

遍历和修改节点可使用 `package:kernel/visitor.dart` 的 visitor/transformer。以下小型改写展示如何维护 body 的 parent 和偏移；它仅适用于测试中已知的、顶层无参同步 `String payload()`，不适合作为任意函数的通用替换器：

```dart
import 'package:kernel/ast.dart';

Component replacePayload(Component input, Uri libraryUri) {
  final library = input.libraries.singleWhere(
    (library) => library.importUri == libraryUri);
  final member = library.procedures.singleWhere(
    (member) => member.name.text == 'payload');
  final value = StringLiteral('rewritten')..fileOffset = member.fileOffset;
  final body = ReturnStatement(value)..fileOffset = member.fileOffset;
  member.function.body = body..parent = member.function;
  return input;
}
```

在 `KernelTransform.transform` 中返回 `replacePayload(input, sourceUri)` 即可。选择符号时应同时指定库 URI 和成员身份；实际通用转换还应检查签名、过程种类和异步标记。示例是主动构造新的 `StringLiteral`，不是通过只访问 `StringLiteral` 就能覆盖已有的所有字符串常量。

新增库、过程或表达式时，还须正确建立导入、引用、参数和类型关系。转换若依赖已知的业务约束，应显式校验，不满足就报出可定位的错误。

## 文件输出与生命周期

通过 `context.outputDirectoryForPackage('my_kernel_middleware')` 取得目录，不自行拼接其他 package 或程序路径。默认布局如下；`-o` 指定的目录替代这里的 `build/`：

```text
build/
  pipeline/
    my_kernel_middleware/
      app/
        report.json
    dm_constant_obfuscation/
      app/
        report.json
        report.txt
  work/         临时编译文件
  logs/         构建日志
  analysis/     后续分析物料
  symbols/      Dart 和原生符号
```

报告目录接受 `^[a-z_][a-z0-9_]*$` 形式的 package 名，不接受路径；程序名可含中文或空格，但须是单个安全路径分量。目录位置若已是文件或符号链接则报错。同一 package 的多个阶段共享目录，可在其下再分阶段子目录。手动创建 context 而未提供 `pipelineOutputDirectory` 时，请求输出目录会报错。

每个程序开始构建时，清除它在所有 package 下的上一次物料；即使此次关闭扩展，也会清理旧报告。其他程序的报告保留。成功后保留本次报告；失败后保留已写出的诊断。应在回调返回前完成全部写入，异步写入必须 `await`，不能让后台任务继续修改 IR 或报告，也不要并发构建到同一输出根目录。

成功 manifest 的 `pipeline_files` 记录物料相对输出根目录的路径和 SHA-256，`kernel_transforms` 记录实际阶段顺序，`build_options.pipeline_extensions` 记录内置开关。失败时留下的报告不代表已有可用产物，应以成功构建的 manifest 关联最终结果。

`dmr test` 将各套件报告放在 `<测试输出>/suites/<测试文件键>/aot/pipeline/`。有效扩展开关参与缓存键，报告参与完整性校验：命中复用；缺失或被修改则重建；重建替换旧文件；关闭扩展时清除对应旧报告。自定义测试缓存也应纳入中间件实现版本、配置和相关输入。

在离线工程内开发、验证时，所有临时文件、报告和测试产物仍放在 `dm-offline/build/` 下。目录规则详见 [构建分析物料](BUILD-ANALYSIS.md)。

## 常量混淆报告与自定义配置

内置 `constant-obfuscation` 的报告记录源文件 URI、1 起始行列、常量种类、converted/skipped、原因与转换占比。位置缺失用 null，嵌套常量可能只能使用外围位置，并通过 `location_precision` 和 `constant_path` 说明精度。报告不包含常量明文、编码载荷、seed 或恢复密钥。

统计单位是 TFA 前 IR 中的出现次数：整段字节序列计一次，其他复合常量按审计规则展开。它不等同于源码字面量数量，也不表示最终二进制中已完全没有明文。

默认参数、注解、const 构造及其他必须保留常量语义的上下文不能简单替换为运行时调用。该转换还涉及 canonical 对象身份的边界。启用前应阅读 [语义与边界](../dm-offline/dm/packages/dm_constant_obfuscation/README.md#语义与边界)。

需要分别控制字符串/字节、最小长度、库筛选或确定性 seed 时，保持内置项关闭，自行构造 `ConstantObfuscator` 并适配为 `KernelTransform`。具体参数和报告回调见 [package 使用说明](../dm-offline/dm/packages/dm_constant_obfuscation/README.md#使用)。

## 验证与错误处理

每阶段结束后，pipeline 调用当前目标的 Kernel verifier。回调抛错或结构验证失败会包装成 `KernelTransformException`，包含阶段名、原始 cause，并保留原始堆栈；后续阶段及 AOT 后端停止执行，work 保留用于诊断。报告写入失败同样应使构建失败。

结构验证不能证明类型和业务语义完全正确。开发时至少关注：

- 正确维护 parent、reference、类型、作用域和源码位置；返回新 `Component` 时保留平台库、入口、canonical names、metadata 和源码映射。
- 保持已声明入口签名、生成的桥接协议、FFI ABI、常量上下文与初始化语义；签名探测先于转换，不能依赖它重新发现被改写的入口。
- 避免随意改变异步、异常、可变性及对象身份语义；构建阶段注入的恢复逻辑应随业务 AOT 一起验证。
- 回调返回后不再修改 IR；共享回调捕获的状态由作者保证并发安全，单轮内串行不代表不同构建间串行。

建议先在小型 fixture 中检查转换前后的 IR 和报告，再真实构建并执行 AOT，验证修改在 TFA/优化后仍生效。覆盖启用/关闭、Release/Profile、依赖库、异常路径和重复构建；面向静态嵌入的转换还应覆盖 archive。源码检查和结构验证不能替代实际运行。

现有测试可作为写法参考，新增 fixture 和验证脚本统一放入 `dm/test/`：

| 测试 | 可参考内容 |
|---|---|
| [verify_kernel_pipeline.dart](../dm-offline/dm/test/verify_kernel_pipeline.dart) | 公共 API、异步顺序、新增调用、替换 Component、已链接 Kernel、失败中止、AOT 构建驱动 |
| [verify_constant_obfuscation.dart](../dm-offline/dm/test/verify_constant_obfuscation.dart) | 独立 package 转换、常量语义、依赖库、实际 AOT 及明文哨兵检查 |
| [verify_pipeline_options.dart](../dm-offline/dm/test/verify_pipeline_options.dart) | 选择器、默认值、阶段冲突、报告位置/统计/哈希和多程序清理 |
| [verify_aot_test.dart](../dm-offline/dm/test/verify_aot_test.dart) | AOT 测试缓存、报告复用/损坏/重建、关闭扩展后的清理 |

运行参数与测试组见 [测试说明](../dm-offline/dm/test/README.md)。排查时先看构建摘要、`-v` 阶段耗时和 manifest；源码位置只在原始 IR 有映射时准确，不要为缺失位置编造行号。

## 将中间件加入内置注册表

要让标准 `dmr build/test -pipeline=+my-extension` 识别新名称，需要修改并重建 dm：

1. 将 package 加入 workspace 和工具依赖，按离线工程规则锁定源码与依赖。
2. 在 [pipeline_extensions.dart](../dm-offline/dm/lib/src/pipeline_extensions.dart) 的 `pipelineExtensionDefaults` 声明名称与默认状态。
3. 在 `configuredKernelPipeline` 注册对应 `KernelTransform`，明确与其他内置阶段的顺序，并使用 package 输出目录。
4. 更新同文件的 `pipelineOptionHelp`、命令使用文档与测试，验证 build/test 的开关、manifest、缓存及清理行为。
5. 更新离线物料哈希，构建并验证新的 dm/SDK；旧二进制不会自动获得新扩展。

Kernel/VM API 随 SDK 锁定版本维护，不能假定跨版本二进制或源码兼容。前端接入补丁为 [0006-kernel-pipeline.patch](../dm-offline/required/patches/dart-sdk/0006-kernel-pipeline.patch)；升级 SDK 时复核 hook 的位置、验证器和官方转换顺序，同时回归各中间件的语义与最终产物。
