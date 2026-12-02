# dm_constant_obfuscation

独立的 Kernel IR 转换 package，接在 CFE 常量求值/模块转换之后、TFA/裁剪和 gen_snapshot 混淆之前。输入和输出为内存 `Component`，只依赖锁定 SDK 的 `kernel` 包，不依赖 dm、Flutter、原生库或平台 wrapper。没有运行时 package 依赖：恢复逻辑以 Kernel 节点注入本次程序，随后一起编译成 AOT。

## 使用

通用接口、独立中间件开发、构建驱动接入和报告目录约定见 [编译 pipeline 专题](../../../../docs/BUILD-PIPELINE.md)。

默认不会自动启用。dmr build/test 可用 `-pipeline=+constant-obfuscation` 开启默认配置，用 `-pipeline=-constant-obfuscation` 关闭；这与后端 `-obfuscate` 独立。自定义构建驱动也可设置 `BuildRequest.pipelineExtensions`，或按下面方式注册精细配置：

```dart
import 'package:dm/build.dart';
import 'package:dm_constant_obfuscation/dm_constant_obfuscation.dart';

final constants = ConstantObfuscator(
  // 不指定时处理所有非 dart: 库；可只选择业务工程和指定依赖。
  includeLibrary: (library) => library.importUri == entryUri ||
      library.importUri.scheme == 'package' &&
      library.importUri.path.startsWith('my_business/'),
  onReport: (report) => print(report.toJson()),
);

await build(request,
  behavior: MainBehavior(),
  emitter: ExecutableEmitter(), // ArchiveEmitter 同样适用。
  pipeline: KernelPipeline(stages: [
    KernelTransform(name: 'obfuscate-constants',
      transform: (component, context) => constants.transform(component)),
  ]));
```

`strings` / `bytes` 分别控制字符串与字节序列，默认均为 true。`minimumStringLength` 按 UTF-16 code unit 计数，`minimumByteLength` 按元素计数，均默认为 1；空值不转换。`seed` 默认使用编译宿主的 `Random.secure()` 为每个载荷生成非零 32 位 seed；显式指定整数时使用确定性的伪随机源，便于同一锁定 SDK 下重现转换。固定 seed 不代表整个构建可以逐字节重现。

同一个 pass 对象可用于多次构建，每次调用独立创建编译状态；同一 Component 重复应用会报错。`onReport` 返回 `ConstantObfuscationReport`：保留字符串、只读/可变字节序列、缓存项与保留上下文计数，增加逐项 `entries`、覆盖比例、`toJson()` 和 `toText()`。回调捕获的外部状态由调用者管理。package 本身不写文件；dm 的内置适配器保存报告到 `<输出>/pipeline/dm_constant_obfuscation/<程序>/report.json` 与 `report.txt`。自定义适配器可以用 `context.outputDirectoryForPackage('dm_constant_obfuscation')` 获取目录，并在回调中保存报告。

## 常量审计报告

每项记录源码 URI、1 起始的行/列、`kind`、`status`（converted/skipped）、稳定的原因代码 `reason` 和中文 `reason_text`。转换原因是 `runtime_recovery`；保留原因包括参数默认值、注解、const 构造器/实例字段、switch 标签、常量模式、嵌套 const 内容、不支持的类型、超出字节范围、关闭某类转换、长度不足及库筛选。SDK `dart:` 库、生成的恢复代码不纳入审计；`includeLibrary` 排除的非 SDK 库仍记录为 `library_excluded`。

`summary.total/converted/skipped` 以转换前、TFA 前的 **IR 出现次数** 统计；`converted_percent = converted / total × 100`。每个字符串、普通标量或整段整数序列记一次，序列中的整数字节不重复计数；其他 const 对象/集合按叶子值记，空或不可展开的常量记一次。相同值在不同 IR 位置出现多次就计多次，缓存合并不改变这个计数。`target_constants` 只统计字符串与整数序列，另给出 `target_converted_percent`；超范围或长度不足的整数序列也留在这个分母内。分母为零时比例为 0。`skipped_by_reason` 汇总未转换原因。

前端已折叠/内联的内容无法重建为源码字面量计数；此时仍存在但稍后被 TFA 裁掉的表达式也会计入。构建工具生成的非 SDK 桥接代码同样属于输入，可能记录 `work/` 下的临时源码 URI，该临时源码在构建成功后按规则删除。`location_precision` 为 exact/enclosing/unknown：嵌套常量 DAG 的元素已无独立位置，用外围表达式的位置和 `constant_path` 区分；节点无偏移时使用外围位置；映射缺失时行列为 null，不虚构位置。此报告描述转换覆盖，并非最终机器码明文残留扫描或安全证明。

报告不包含常量明文、编码载荷、随机 seed 或恢复密钥；源码路径仍会保留。

## 转换与恢复

- 字符串字面量和已求值的 `StringConstant`：编码 UTF-16 code units，保留 NUL、代理对及孤立代理项。
- `const List<int>`，且每个元素都在 0..255：恢复成共享的只读列表，修改或增删仍报错。
- 全部元素是字面整数的可变 `List<int>`：包括 VM 模块转换后的小列表工厂调用；共享恢复缓存，每次表达式求值复制出新的可增长列表。`Uint8List.fromList([...])` 等调用的输入字面量也覆盖，typed data 的构造和可变性沿用原程序。
- 简单 const 字段/局部声明如仍存在于 IR，且初始化表达式被改写，则在 CFE 常量求值完成后降为 final；已经内联的引用分别改写。const 构造器及其相关实例字段初始化保持原状。

相同内容、相同种类的字符串/只读字节序列共享一个 isolate 内的惰性 static final 缓存，首次使用按长度线性恢复，之后直接取缓存。可变列表每次仍须分配和复制，其成本随长度增长。每个 isolate 各自初始化缓存，不保留跨 isolate 可变状态。

载荷以逐元素 XOR 与 xorshift32 派生掩码保存，seed 随载荷进入产物。恢复函数标记 `vm:never-inline`，避免优化器在调用点重新折叠出明文。编译测试同时检查实际 AOT 行为及最终机器码文件中的指定明文哨兵。注入库具备显式 import 关系；生成的恢复代码使用合成的 `org-dartlang-sdk:///dm_constant_obfuscation/generated.dart` 源位置，不引入虚假磁盘依赖。

## 语义与边界

这是可逆混淆：恢复逻辑和 seed 都存在于程序中，运行时内存仍有明文。首次恢复有计算和分配成本，不能把任意载荷的开销视为零。

值相等和上述可变性保持；转换值之间按内容共享缓存，但不保证与未转换的 canonical 常量 `identical`，不能据此保留 identity map/set 的全部行为。只应为接受此约束的库启用转换。

注解、可选/命名参数默认值、switch case 标签、常量模式、const 构造器及相关实例字段、Symbol、任意 const 对象/集合的嵌套内容均保留。仅因值在代码中出现，不代表所有副本都能消除；保留上下文或未选择库中的同值仍可能以明文进入产物。包名、方法名、源码 URI 等元数据也不在处理范围内，方法名混淆仍由 gen_snapshot 负责。

转换发生在 CFE 折叠之后，例如仅用于计算长度的字符串可能已经变成整数，不会尝试还原其源码形式。编译中间文件、源文件、符号包和日志仍按原规则管理；此 package 不加密整个构建目录。适配和测试基于离线工程锁定的 Dart 3.14.2，升级 SDK 时需复核 Kernel API、VM 小列表降级形式和优化后产物。
