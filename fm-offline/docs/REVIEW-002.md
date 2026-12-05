# REVIEW-002：dm 集成前端覆盖 Flutter platform

状态：已由用户授权的 dm R01 修复，并随 `2026-12-04_18-09-26-322/dart-sdk` 发布。FM 继续构建时已在禁网环境复验 Android/iOS 的显式 Flutter platform，最小 dart:ui 程序均编译成功；记录 `build/tests/fm-resume-frontend/result.json`。后续同提供者 Engine platform + AOT 复验入口为 `./build.sh frontend --target all`。完整 SDK、App 和设备验收仍未完成，新 Tools 源码兼容问题见 [REVIEW-003](REVIEW-003.md)。

以下为原始故障与方案的历史记录；旧版提供者路径不再是当前构建依赖。

## 故障与证据

复现时提供者是 dm-offline/dist/2026-12-02_13-57-47-501/dart-sdk。使用其标准 frontend 分派入口编译最小 Flutter 程序：

```dart
import 'dart:ui' as ui;
void main() { print(ui.Color(0xff112233)); }
```

调用已指定 Flutter patched SDK、--platform=platform_strong.dill、--target=flutter、--target-os=android、--aot 和 --tfa，仍以退出码 1 失败，报告 Null check operator used on a null value。

对照验证：通过现有发布 SDK 的 bin/dart 执行同版本前端源码的诊断入口并保留 Flutter platform，退出码为 0，成功生成 app.dill；再显式改回 dm 的 vm_platform_product.dill，则复现同一错误。栈指向 package:front_end/src/dill/dill_loader.dart:112，Flutter 所需 dart:ui 未出现在独立 VM platform 中。这项对照不是完整 Flutter Tools 或发布 SDK 验收。

生成证据位于 build/tests/flutter-frontend/result.json、frontend.log、trace.log、forced-platform.log、trace.dart 和 app.dill；这些临时证据不纳入维护物料。验证没有重新构建 dm。

## 原因与范围

dm-offline/dm/lib/src/dartdev_tools.dart:99–112 的 frontend-server 分支，在调用者参数之后追加独立 VM 的 --platform；resident 回调还强制追加 dm --sdk-root。因此显式传入的 Flutter platform 被后面的默认值覆盖。当前维护文件与发布 package.json 记录的 SHA256 均为 c09950f167dffaa01676c965b51c6a3e968c7dfa5f151d88e814eaccfdd68f34。

独立 dm 的平台默认值适合其自身编译，不能覆盖 Flutter 的 dart:ui platform。这是编译工具的实际行为差异，不是 libc++ 链接或 snapshot 符号问题。修改 libc++ 构建配置不会解决此故障。

## 可 review 的方案

A. 在 dm 的前端集成中，仅在调用者未指定时补默认值；首次启动与 resident 回调使用一致规则，同时识别 --platform=value / --platform value 和 sdk-root 的两种形式。概念变化如下，尚未实施：

```dart
[
  ...callerOptions,
  if (!hasExplicitPlatform(callerOptions)) dmDefaultPlatform,
  if (resident && !hasExplicitSdkRoot(callerOptions)) dmDefaultSdkRoot,
  // 保留现有 product、mirrors 默认行为；另行验证 Flutter 参数兼容性。
]
```

无参数时保留原独立 dm 默认行为，显式 Flutter 参数优先。此方案需要后续修改并发布 dm SDK，当前“只消费 dist 成品、不重建 dm”的约束下不能直接实施，也不会就地修改已有成品。

B. 保持 dm 成品不变，FM 使用已有 bin/dart 和锁定的前端源码生成/运行 Flutter 自己的前端入口，保留 Flutter platform。诊断入口已证明该版本编译器可编译最小 dart:ui 程序；正式 FlutterTarget、resident 协议、产物命名和可移动 SDK 布局仍需适配与验证。这会增加 FM 前端入口适配，须先 review，但不要求重新构建 dm。

若继续严格使用当前 dist 成品，优先评估 B；若希望所有产品统一使用集成前端，A 应作为独立的 dm 修复和发布任务授权。两种方案均不能借用旧 Dart、引入第二份目标 VM 或绕过离线要求。

## 通过条件

- 最小 dart:ui AOT 编译及最终 Flutter APK/AAB、iOS release 编译通过。
- 初次启动与 resident 请求均保留显式 Flutter platform/sdk-root；覆盖参数两种形式，缺参给出正常诊断。
- 独立 dm 的默认 frontend 编译和已有测试保持有效（若采用 A）。
- 只使用声明的本地 SDK/源码/依赖；发布 SDK 不被原地写入。
- 完成 Flutter Tools 协议、SDK 打包可移动性和单 VM 验收；不能以最小诊断程序成功代替产品验收。

## R01 后续（2026-12-04）

用户已授权先修复 dm 原工具 frontend/resident 参数覆盖并添加测试。维护源码已修复，见 [R01 记录](../../docs/ORIGINAL-TOOL-ISSUES.md#r01-修复2026-12-04)；本地测试使用现有 Flutter patched SDK 验证 dart:ui Release AOT 编译。正式 FM 构建仍应使用后续通过发布验收的 dm dist，不能把 build 内候选工具当作已发布 SDK，也不能据此前端验证宣称 APK/设备链路完成。
