# 第一期类型化调用示例

2026-12-07 更新：公共嵌入接口已改为 [dm_api.h](DM-EXTENSION-API-DESIGN.md)，复用 Dart API；下文的旧会话/RPC 接口现为内部实现。归档产物改交付 dm_api.h、Dart 公共头文件及 dm_program.h。

当前为 C ABI 8 / protocol 4，增加运行配置、session上下文/策略和最终清理；protocol4回复包含错误文本与堆栈，替换旧ABI。业务代码不需要 `@pragma`，由工具生成内部入口和静态调用。仍通过统一 `dm_session_send` 调用，没有为每个业务方法生成独立 C 符号。

完整源码：[Dart 函数](../dm-offline/dm/test/fixtures/business/lib/business.dart)、[Pubspec 配置](../dm-offline/dm/test/fixtures/business/pubspec.yaml)、[可运行 C 宿主](../dm-offline/dm/native/test/typed_calls.c)、[公共头文件](../dm-offline/dm/native/runtime/core/include/internal/dm_session.h)。

## 两个位置参数

Dart：

```dart
int add(int a, int b) => a + b;
```

根 `pubspec.yaml`：

```yaml
dart_mobile:
  libraries:
    - library: lib/business.dart
      exports:
        add:
          function: add
```

session 收到 READY 后，C 提交：

```c
DmValue args[] = {dm_value_int64(17), dm_value_int64(25)};
DmStatus status = dm_session_send(session, 1, "add", args, 2);
```

`status == DM_OK` 表示接受请求；随后事件回调收到 `DM_EVENT_REPLY`，`request_id == 1`、`code == DM_OK`、`value.kind == DM_VALUE_INT64`、`value.integer == 42`。回调中的 value/data/message 只借用到回调返回；要跨回调使用需复制。

类的 static 方法使用同一规则，配置额外指定 `class: Calculator`。构建工具生成 `business.Calculator.multiply(...)`，不创建对象、不使用反射。

## 参数和返回值

| Dart 声明 | 推导类型 | C 值构造 |
| --- | --- | --- |
| `bool` | `"bool"` | `dm_value_bool(0或1)` |
| `int` | `"int"` | `dm_value_int64(value)` |
| `double` | `"double"` | `dm_value_double(value)` |
| `String` | `"String"` | `dm_value_utf8(data, byte_count)` |
| `Uint8List` | `"Uint8List"` | `dm_value_bytes(data, byte_count)` |
| 以上可空形式，如 `String?` | `"String?"` 等 | 对应值或 `dm_value_null()` |
| `void`（仅返回） | `"void"` | REPLY 的 value.kind 为 NULL |
| `Future<T>`（仅返回） | 如 `"Future<int>"`、`"Future<String?>"`、`"Future<void>"` | 等待完成后按 T 交付 REPLY |

`int` 按原生 Dart 的 64 位有符号整数处理，不接受 double 隐式转换；double 支持 NaN/Infinity。UTF8 使用显式长度，允许嵌入 NUL，非法 UTF8 返回参数错误。空字符串/空 bytes 与 null 不同。单次最多 32 个位置参数，所有字符串和 bytes 参数合计最多 1 MiB，返回缓冲也最多 1 MiB。

所有参数和缓冲在提交返回前复制；`dm_value_*` 辅助函数本身不分配、不转移所有权。零参数调用：

```c
dm_session_send(session, 2, "answer", NULL, 0);
```

## 省略与 null

Dart：

```dart
String defaults(String prefix, [String? suffix = 'default', int times = 1]) =>
    '$prefix|${suffix ?? "<null>"}|$times';
```

可选参数及默认值从 Dart 声明推导，无需写入 Pubspec。

C：

```c
DmValue args[] = {dm_value_utf8("prefix", 6), dm_value_null()};
dm_session_send(session, 3, "defaults", args, 1); // "prefix|default|1"
dm_session_send(session, 4, "defaults", args, 2); // "prefix|<null>|1"
```

省略只能发生在尾部；数组中的 null 不能用来跳过一个非可空参数。

## 签名检查与错误

配置只填写路由和 Dart 函数名；工具由官方前端生成未优化 Kernel，自动推导参数个数、类型、可空性、可选标记和返回类型，再生成静态分发代码。这不涉及运行时反射。构建产物中的 `bindings.json` 供宿主查看推导结果。

只允许声明在选定 library 中的公开顶层函数/公开非泛型类的 static 方法。命名参数（即使是可选的）、泛型函数/泛型类、构造函数、实例方法和其他对象类型在构建时拒绝；`dynamic`、`Object`、`List`、`Map`、`Stream`、函数类型均未开放。

C 值格式、最大参数数、总大小等无效时同步返回 `DM_INVALID_ARGUMENT`，不产生 REPLY。提交有效、但与导出签名不匹配时返回错误 REPLY/`DM_INVALID_ARGUMENT`，不调用业务函数；未知路由也按此处理。业务函数异常返回 REPLY/`DM_DART_ERROR`，正常业务异常不会关闭 session。

## 全局未处理异常

在传给 dm_session_open 的同一事件回调中接收：

```c
static void on_event(void* context, const DmEvent* event) {
  if (event->kind == DM_EVENT_UNHANDLED_EXCEPTION) {
    // code == DM_DART_ERROR; request_id == 0; session 继续运行。
    fprintf(stderr, "%s\n%s\n", event->message, event->stack_trace);
    // 如需终止：dm_session_close(宿主保存的 session);
  }
}
```

Timer、未等待的 Future、微任务和根 Zone 端口回调的未处理异常会走这个出口。message/stack_trace 只借用到回调返回，需保留时自行复制。没有堆栈时 stack_trace 是空字符串；过长诊断会截断。不要在回调中阻塞等待关闭或其他事件。回调在 SDK 工作者线程上，不保证宿主 UI 线程。

这类事件不取消其他请求，也不会替挂起的请求制造失败回复；无法可靠推断它属于哪次调用。业务已自行处理的异常不会上报。初始化失败等终止性错误仍发送 DM_EVENT_ERROR 并关闭 session。独立命令行宿主选择收到全局异常后报告、关闭并非零退出，这是宿主策略。

ABI 8 / protocol 4 的头文件、runtime 和业务库必须一起重建，不可混用旧ABI产物。

## 查看运行效果

在 `dart-mobile/` 根目录，按下文命令构建并运行样例。

输出：

```text
reply #1  = 42
reply #2  = 42
reply #3  = 425
reply #4  = null / void
reply #5  = "prefix|default|1"
reply #6  = "prefix|<null>|1"
reply #7  = "hello"
reply #8  = null / void
reply #9  = 99
```

样例按顺序展示零参数、多个参数、static、nullable、省略/null、Future 和同 session 的状态保留。重新构建及链接该 C 样例：

```sh
cd dm-offline
./build.sh
DM_SDK="$PWD/dist/<构建日期时间>/dart-sdk"
TMPDIR="$PWD/build/tmp/" "$DM_SDK/bin/dart" run build/workspace/test/run.dart --suite aot --no-cross --out build/tests/typed-calls
```

完整验收使用 `dm-offline/dm/test/verify.dart`。Android 与 iOS 模拟器已完成双档应用沙箱回归，具体运行范围见平台状态。可执行文件交付支持 macOS/Android/OHOS arm64；字节码后置。
