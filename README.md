# Dart C SDK / 移动嵌入

Dart SDK 的维护工程是 [dm-offline](dm-offline/dm/README.md)，设计和决策保存在 [docs](docs/CONTEXT.md)。无需外部源码检出或单独 Dart SDK；平台工具链由构建主机提供。

[fm-offline](fm-offline/README.md) 基于 Flutter 3.44.9 集成定制 Dart 3.14.2，复用 dm-offline/dist 的已验证 SDK/runtime，保持单 VM 实现。Android arm64 Release APK/AAB 和 iOS arm64 模拟器 Release 标准工程端到端已通过。在 fm-offline 运行 `./build.sh` 生成 `dist/<时间>/fm-sdk`，已有原生构建物时可用 `--reuse-native`；交付内含同一份 dm SDK，提供 flutter/dart/dm/dmr。iOS 真机运行和完整 native 空缓存重建仍待验收。

```sh
cd dm-offline
./build.sh
```

基于官方 Dart 3.14.2（ABI 8 / protocol 4）：统一 C API、macOS/Android/iOS/OHOS arm64 的 Profile/Release runtime、Dart 实现并自举的 dm 工具。iOS Simulator 使用独立链接 ABI。业务静态库包含 AOT、匹配 runtime、统一 C 核心和必要 C++ 支持；`-buildmode exe` 支持 macOS/Android/OHOS arm64。OHOS runtime 与编译后端默认随 SDK 交付，无需启用参数。

C++ 工具真正静态链接、Dart 工具直接调用；不解包可执行工具。SDK 产品读取相邻标准库/runtime 等数据，bootstrap 种子携带自举输入。runtime 两档均优化并保留原生 DWARF，业务混淆及 Dart debug info 可独立选择。

所有测试和最终产物验证脚本位于 [test/](dm-offline/dm/test/README.md)。原示例已转为测试用例；没有单独示例目录。构建中间文件、临时文件和测试结果统一放在离线工程 build/，不随源码导出。默认构建通过全部校验后，最终 SDK 发布到 `dm-offline/dist/<构建日期时间>/dart-sdk/`，入口为其中的 `bin/dm`。

截至 2026-12-02，最新已发布 SDK 为 `dm-offline/dist/2026-12-02_13-57-47-501/dart-sdk/`，默认八组验收均通过；发布身份及设备验证范围见 [当前上下文](docs/CONTEXT.md#最新发布与验证范围)。构建中断后可用 `./build.sh --resume` 续建；完全离线时增加 `--skip-version-check`。默认稳定版本查询仅提示，不切换源码。

| 内容 | 位置 |
| --- | --- |
| 架构、类型、生命周期 | [C API 设计](docs/C-SDK-DESIGN.md)、[类型化调用](docs/AOT-TYPED-CALLS.md) |
| 构建和工具边界 | [离线自举](docs/BOOTSTRAP-SDK.md)、[工具范围](docs/OFFLINE-AND-SDK-TOOLS.md) |
| 构建阶段复用与失败恢复 | [断点续建](docs/BUILD-RESUME.md) |
| 与官方 exe 的差异及补齐建议 | [可执行文件能力审计](docs/EXE-CAPABILITY-AUDIT.md) |
| exe 与静态嵌入的扩展接口 | [编译与宿主行为 API 设计](docs/BUILD-BEHAVIOR-API.md) |
| 构建分析资料与符号的保存规则 | [构建分析物料](docs/BUILD-ANALYSIS.md) |
| Kernel 管线、内置常量混淆与中间件开发 | [编译 pipeline](docs/BUILD-PIPELINE.md) |
| 上游版本与输入锁 | [来源元数据](dm-offline/required/metadata/upstream.json)、[源码锁](dm-offline/required/sources.lock.json) |
| 集中 patch 与升级检查 | [patches/](dm-offline/required/patches/README.md) |
| 仓库文件上限、LFS 与历史检查 | [Git LFS](docs/GIT-LFS.md) |
| 有效决策和继续工作 | [CONTEXT.md](docs/CONTEXT.md) |

dm 专属业务 AOT/runtime 保留普通 FFI，目前不支持 mirrors、Native Assets hooks、热重载和断点调试；这些产品限制不得传播到集成的原版工具。原工具新约定与当前实现缺口见[能力边界](docs/ORIGINAL-TOOL-CONTRACT.md)和[问题列表](docs/ORIGINAL-TOOL-ISSUES.md)。支持同程序 Isolate.spawn/Isolate.run；任意对象/实例/命名参数的 C 调用尚未实现。公开构建 API 可直接选择标准 main 或 C 路由、exe 或静态库；C 宿主只使用统一头文件。Flutter 不作为依赖，字节码后置。宿主自行适配上层语言和事件循环，产品不提供平台语言 wrapper。

命令规范：[dm / dart / dmr](docs/COMMAND-LINE.md)。`dart test` 保留官方 JIT 测试流程；`dmr test` 使用 AOT 套件，未变化时复用编译缓存，重编译覆盖旧版本。默认输出为 `<工程>/build/dmr-test/`，只保留最近运行信息和每个测试文件的一版编译产物。
