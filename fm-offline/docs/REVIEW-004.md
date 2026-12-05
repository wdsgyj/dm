# REVIEW-004：完整 SDK 验收遇到的下一组问题

2026-12-04。用户要求以端到端验收为目标继续推进；本报告记录实际检查结果。用户随后明确授权尝试回移 const_finder 的新版适配，A 项已完成为 0018 补丁；用户随后要求固定 Release 与 arm64 检查，B 项已完成为 0019 补丁；用户随后授权更新 Pub，C 项已完成为 0020 和独立 metadata 补丁。新的构建/分析阻塞见 REVIEW-005。

## 已完成

- 增加 `./build.sh sdk` 和 `./build.sh acceptance`。两个入口仍由统一 sandbox 禁网，只消费 FM/dm 输入，移除代理；没有读取参考工程、个人 Pub/Gradle 缓存或重建 dm/移动端 Engine。
- 将已验证 dm SDK、两端 Release Engine、Tools Kernel、字体、Gradle wrapper、USB 辅助物料组装到 `build/sdk/flutter`。使用 APFS clone，不用可写硬链接连接输入文件；没有新增原始依赖归档或旧版本共享依赖。
- 根据保留的 Engine 二进制、构建指纹、基线提交和 dm 包身份写入本地 Engine 信息；原始入口不再为 `engine_stamp.json` 尝试下载。Maven 版本沿用实际本地产物中的提交标识。
- 原版 `bin/flutter --version --machine`、`--help` 禁网执行退出 0，报告 Flutter 3.44.9 / Dart 3.14.2。
- 移动整个候选 SDK 后，版本入口报告新根目录；Android/iOS 的相对路径 `gen_snapshot` 包装器均退出 0。此项只验证启动与工具定位，不代表应用构建的可移动性已经通过。
- 主机 arm64 的 `impellerc`、`font-subset` 和 `sky_engine` 构建通过。用实际 MaterialIcons 字体裁出 1040 bytes 的单图标字体；使用原版 `ink_sparkle.frag` 分别编译 Android 和 iOS runtime stages 成功。保留 `shader_lib`。
- 主机原生产物约 20 MB 保存在 `build/artifacts/fm_host_tools_arm64`，清除约 2.8 GB 的已完成主机 Ninja 输出。失败的 Dart 编译日志和源码仍在。

SDK 当前是候选目录，尚未形成可交付通过验收的完整 SDK。

## A：const_finder 引用 Dart 已移除的库（已授权回移并验证）

原版 `engine/src/flutter/tools/const_finder/bin/main.dart:9`：

```dart
import 'package:kernel/const_finder.dart';
```

dm 固定 Dart 源码不存在 `pkg/kernel/lib/const_finder.dart`，编译报缺少该文件和 `ConstFinder`。已先修复 Engine action 缺 package_config 的构建配置问题，再以同一 dm 编译器和有效 package_config 单独复现；不是漏装 Pub 包、找错 Dart 或原生字体裁剪二进制失败。

影响：Flutter 用该工具分析应用 Kernel 中可静态确定的 `IconData`，供字体 tree shaking 使用。完整 Release 构建工具集缺少这一项。当前没有关闭图标裁剪来声称标准流程通过。

已核对并回移以下上游迁移（2026-12-04）：

- [Flutter #190225](https://github.com/flutter/flutter/pull/190225)，提交 `88b41031482918e316ca513c4647cdd3c3d39208`：将 `IconTreeShaker` 从独立 const_finder 迁移到 `package:record_use`。framework 为 `IconData` 加 `@RecordUse()`，从 foundation 导出注解；AOT KernelSnapshot 始终传 `--recorded-uses=<buildDir>/recorded_uses.json`，声明输出并检查生成结果；Tools 读取 `Recordings` 中的图标实例与参数，再交给原生 font-subset。支持常量实例，以及参数可静态确定的非 const 构造调用；无法静态确定的调用仍报错。
- [Flutter #191291](https://github.com/flutter/flutter/pull/191291)，提交 `df6f47da657ad4a469b82f5ef0692d52521bc156`：改用 `Recordings.operator +` 合并记录。
- [Flutter #191702](https://github.com/flutter/flutter/pull/191702)，提交 `b33c101a402e7e3b25d23c1e292ffa758fe258b8`：删除 Engine const_finder 工程、font_subset bundle 中的 snapshot/构建依赖，以及 `Artifact.constFinder`。因此仅删除旧构建目标并不足以完成迁移，还要先完成前面的生产和消费链路。

本地 dm 已有 `RecordUse`、frontend_server 的 `--recorded-uses` 与记录生成逻辑、`record_use` 的 `Recordings.fromJson` / 实例类型 / `operator +`，复用其固定版本 `1.1.2-wip`。没有新增 Dart/共享包归档或使用上游另一个包版本。

实施：`required/patches/0018-record-use-icon-tree-shaking.patch` 覆盖 27 个文件（含删除旧工具的 14 个文件），manifest 记录逐文件前后 SHA256、上游提交和本次授权。保留 3.44.9 的平台/架构接口，没有回移 Web 编译流水线。SDK 打包同步移除旧 snapshot 编译步骤，复用校验通过的主机原生工具；新增根目录 pubspec/lock/analysis 元数据，供原版 create 读取。Native Engine 与 dm SDK 未修改或重建。

验证（统一禁网）：

- 完整 Flutter Tools Kernel 编译成功，95 项专项及上游单元测试通过。包括 KernelSnapshot 参数/输出、缺失记录文件拒绝、常量/非 const 图标、动态参数、损坏 JSON 和 artifact 定位。
- 8 项真实集成测试通过：Android/iOS 各运行 const、参数固定的非 const、动态参数、包字体四类样例。直接导入当前 framework 的真实 `icon_data.dart` / foundation，用已发布 dm frontend 及对应 Flutter Product platform 生成记录，再用修改后的 IconTreeShaker 调用真实 font-subset。验证未使用静态图标不被记录；正常场景得到 1040 bytes 子集字体，动态参数报错且不生成子集。不是 mock 编译器/字体工具，也没有关闭图标裁剪。
- 集成测试在 `sdk` / `acceptance` 已备齐主机工具和字体后运行；`tools` 只跑单元回归，避免干净构建出现工具依赖环。成功后删除样例 Kernel 和 test runner 缓存，保留源码、记录 JSON、日志和小型字体结果。
- 5 项 Python 补丁回归、27 个原始文件的补丁重新应用/输出哈希校验及重复应用通过。
- SDK 的原版 font-subset 缓存检查已为 up-to-date；Android/iOS 缓存模式缺口和 Pub 依赖问题仍在，不代表 APK/AAB/iOS App 已通过。

证据：`build/tests/flutter-tools/{result,compatibility-result,record-use-integration-result,record-use-fresh-patch}.json`、`build/tests/record-use/`、`build/metadata/sdk-host.json`。历史失败日志 `build/logs/sdk-const-finder.log` 仅用于追溯修复前问题。

## B：仅检查 Release arm64 产品（已授权并验证）

用户明确要求不检查 Profile/Debug、架构只允许 arm64。新增 `0019-release-arm64-product-policy.patch`，以 FM 产品策略固定以下行为：

- `flutter_sdk` 只要求 Product platform；Android snapshot / internal artifacts 只要求 `android-arm64-release`；iOS 只要求 `ios-release`、真机 arm64 Framework 和 snapshot 工具。`includeAllPlatforms` 不扩展这些清单；不注册其他平台 Engine 缓存。
- APK/AAB 默认 `android-arm64`，参数解析拒绝 arm32/x64。build 命令在缓存更新和 Pub 前拒绝 Debug/Profile、iOS 模拟器及范围外产品。assemble 使用实际解码后的 defines 检查模式/架构/SDK，目标清单只暴露受支持规则；底层普通和增量构建同样校验，避免直接调用绕过。
- 保留 Engine revision/stamp 检查，增加关键文件存在性检查。受支持物料缺失或版本过期时提示重新组装 FM SDK，禁止用官方下载修复。打包器在真实移动端文件校验后签发对应缓存 stamp；没有空模式目录或假产物。
- 只重编译 Tools，未修改或重建 dm SDK、Android/iOS Engine 与主机原生工具。

验证：完整 Tools Kernel 编译及 116 项单元回归通过（新增 21 项）；8 项真实 record_use/font-subset 集成回归通过；12 项实际 CLI 拒绝探针通过，覆盖 APK/AAB/iOS 与 assemble 的旧 `-d`、base64 `-D`、模拟器和不匹配目标，并确认未进入 Pub/下载、未创建输出目录。5 项 Python 补丁回归、8 文件补丁重放及幂等检查通过。

候选 SDK 的 flutter_sdk、font-subset、android-sdk、ios-sdk、android-internal-build-artifacts 五组真实缓存检查全部 up-to-date。离线 create 成功；C 项仍阻塞应用 Pub，APK/AAB/iOS App 尚未运行。

证据：`build/tests/end-to-end/{result.json,artifact-cache-layout.log,policy-*.log}`、`build/tests/flutter-tools/{compatibility-result,record-use-integration-result,product-policy-fresh-patch}.json`、`build/metadata/product-policy-verification.json`。

## C：framework / 模板应用 Pub 闭包（已授权更新并验证）

用户授权“可以更新 pub，将缺少的或版本不一致的更新”。新增 0020-authoritative-shared-pub-versions.patch，将 flutter、flutter_test、flutter_localizations 和 flutter_tools 的精确共享依赖约束对齐实际 dm 版本，并重新计算原版 Pubspec checksum。没有伪造旧版本或在应用中加入 dependency_overrides。

主要版本：collection 1.20.0-wip、meta 1.19.0、vector_math 2.4.0-wip、test_api 0.7.14、matcher 0.12.21-wip、path 1.9.2-wip、clock 1.1.3、stack_trace 1.12.2。leak_tracker_flutter_testing 使用 dm 源库的 3.0.3（替换原 Flutter 的 3.0.10），其同仓库 leak_tracker 10.0.4、leak_tracker_testing 3.0.1 同样复用。

新增 FM 独有离线归档约 3 MB，包含 characters 1.4.1、material_color_utilities 0.13.0、flutter_lints 6.0.0、cupertino_icons 1.0.8。前三项由已核验参考 Pub 归档提取；参考中缺少的 cupertino_icons 按 pub.dev 固定 1.0.8 导入并校验服务器提供的 archive SHA256。没有查询或自动追随最新版。普通 build.sh 仍禁网，构建只读 FM/dm 物料。

`required/patches/pub/0001-shared-transitive-constraints.patch` 在 SDK 拷贝上调整 flutter_lints 的 lints 约束至 dm 7.0.0-wip，并将 leak_tracker 的 vm_service 上限扩大到 <16，容纳 dm 15.3.1-wip。两项仅改 pubspec，严格校验补丁及输入/输出哈希，不修改 DM 原始仓库或原始归档。应用包版本仍保留其真实源码版本；定制元数据由独立 manifest 明确记录。

SDK 提供自身 Pub 种子缓存，默认 PUB_CACHE 指向 SDK 内部；显式设置时可使用独立缓存。验收从该种子创建空的隔离缓存，标准模板、framework、localizations/driver/test 均禁网求解成功，锁文件复验成功；SDK 移动目录并移除 PUB_CACHE 后也求解成功。默认模板的 Android/iOS Release AOT 与资源组装、widget test Kernel 编译成功。

完整打包仍有 Gradle、SwiftPM 沙箱和 analyze 协议问题，详见 [REVIEW-005](REVIEW-005.md)。根 Flutter 开发 workspace 的全部 dev/test 包不在本次应用 Pub 闭包验收范围。

证据：`required/app-packages.lock.json`、`build/tests/end-to-end/result.json`、`build/metadata/pub-update-verification.json`。
