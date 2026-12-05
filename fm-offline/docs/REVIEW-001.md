# REVIEW-001：Dart 3.14.2 的 VM 初始化和快照接口

状态：用户已批准 Flutter 侧适配，已应用并验证最小相关范围；此项不再等待 review。dm runtime 的架构、实现和已发布归档均未修改。后续新的实际源码或工具行为变更仍须先 review。

## 原因与上游来源

Flutter 3.44.9 使用 Dart 3.12.2 的初始化契约；dm 锁定 Dart 3.14.2。旧代码向 `Dart_InitializeParams.vm_snapshot_data` / `vm_snapshot_instructions` 赋值，在新版头文件下无法编译。

Dart 上游迁移不只是符号改名：

- d36adbacafee01d9852cf8e960cf2d8654d91e7e（2026-05-18 UTC）移除 VM isolate，将有关状态移至 isolate group；新快照符号为 kDartSnapshotData / kDartSnapshotText，短期保留旧接口过渡。
- 546bf07f7d9072cbf3213f733b4e742937e6bc9a（2026-06-02 UTC）删除过渡字段、别名和旧输出选项，初始化参数版本从 0xA 升至 0xB。3.12.0 有旧字段，3.13.0 已移除。
- Flutter 上游 [0d806c9be54b1d4d917cdd13e933ed3fcc917b89 / PR #187013](https://github.com/flutter/flutter/commit/0d806c9be54b1d4d917cdd13e933ed3fcc917b89) 已实施相应迁移，作为本次最小适配的来源。

## 已批准并应用的改动

`required/patches/0005-dart-isolate-group-snapshots.patch` 包含 Android/iOS 及共享 Engine/构建路径所需的 13 个文件，不引入无关的 Fuchsia 或其他平台功能：

1. Dart_Initialize 不再设置被移除的字段；Flutter 继续负责自己的 VM 生命周期和 isolate group 创建。
2. 现有快照包装器改为读取新 data/text 符号；不恢复独立 VM snapshot，不初始化另一 VM。
3. gen_snapshot 输出参数改为 --snapshot_data / --snapshot_text，ELF 加载采用锁定 Dart 3.14.2 的 Dart_LoadELF 两输出参数接口，并同步符号导出（上游迁移曾使用过渡名 Dart_LoadELF2，锁定版本已无此符号）。沿用上游迁移用的空旧名构建文件；这些兼容构建文件不表示仍有旧 VM snapshot。

`0006` / `0007` 是后续构建和打包路径补丁：目标 Engine 的 libdart 依赖替换成现成 dm Release runtime 归档，原 Dart 源码 VM 不再进入目标链接闭包；gen_snapshot 使用 dm 的集成 CLI，保留官方产物目录契约，不另建或 lipo 各平台工具可执行文件。

`0008` / `0009` 将官方 prebuilt Dart SDK 路径指向已验证成品，并将旧 copy_trees 构建模板调用适配为新版 copy_tree；不会另行创建 Dart SDK。

## SDK 提供者与已验证范围

最新要求已落实：只使用 `dm-offline/dist` 中已发布、验证完整且 Dart revision 匹配的 SDK。当前选中 `2026-12-02_13-57-47-501/dart-sdk`；bin/dm、bin/dart、API 头、SDK 元数据和两个 Release runtime 均按 package.json / sdk.json 校验。缺输入直接失败，绝不自动构建 dm，也不回退到只能暴露 macOS 后端的 bootstrap 种子。

目标快照命令为 `dm run gen_snapshot --target=android-arm64 --runtime-mode=release` 和 iOS 等价命令。该入口在启动 dm host VM 前分派目标原生 CLI。此项证明了所用入口与后端，不等于已经证明主机二进制只包含一套实现。

禁网验证已通过：三组 GN 配置；Android/iOS 各四个 dart_vm、dart_snapshot、dart_isolate、dart_vm_data 对象；Android Flutter platform Kernel；两个目标的集成快照工具生成 ELF / Mach-O AOT。Engine 使用 dm 对应的非压缩指针 ABI。目标 GN 链接闭包只含选定 runtime，归档中的关键 VM API 各定义一次。

证据在 build/metadata/dm-inputs.json、compiler-packages.json、snapshot-api-compilation.json、runtime-link-closure.json、runtime-archive-symbols.json，及 build/tests/snapshot-tools/result.json。生成目录仅供本地复查，不纳入维护物料。

完整 Engine 首轮链接暴露 libc++ 重复提供与 ABI namespace 差异，构建补丁已调整，最终链接尚未通过；新增前端 platform 行为差异见 REVIEW-002，当前停止等待 review。Flutter SDK 打包、APK/AAB、iOS 真机运行和最终单 VM 生命周期验收尚未完成，sdk_complete 保持 false。
