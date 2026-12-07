# DM runtime 初始化与退出流程

本文描述 dm 自定义 AOT 宿主的实际调用顺序，与 [审查记录](DM-RUNTIME-INITIALIZATION-AUDIT.md) 配套。公共入口为 `dm_api.h`，SDK 私有调用集中在 `dm_api.cc`。`dart_adapter.cc` 使用公开 DM_* / Dart_*，保留下述工具内部会话策略；旧头文件已移为 internal/dm_session.h。Release/Profile 共用流程，Profile 额外支持 VM Service 和诊断。原版 JIT 工具使用自己的上游宿主，不经过这套启动代码。

公共宿主的直接流程：DM_InitializeEmbedder → DM_ApplyVMDefaults / 宿主生命周期 callbacks → Dart_SetVMFlags / Dart_Initialize → 可选 DM_InitializeVMHooks → 创建 DM native contexts 与 Dart group/isolate → DM_SetupNativeAssets → scope 内 DM_InitializeIsolate / DM_StartMain → 宿主消息循环 → shutdown callback 调 DM_OnIsolateShutdown → cleanup callback 调 DM_OnIsolateCleanup → group callback 调 DM_OnIsolateGroupCleanup → Dart_Cleanup → DM_CleanupEmbedder。初始化前/清理后的错误复用 char* + free，scope 内错误复用 Dart_Handle。完整参数和失败所有权见 [扩展 API](DM-EXTENSION-API-DESIGN.md)。

## 责任边界

| 层级 | 负责的内容 | 生命周期 |
| --- | --- | --- |
| 用户 C 宿主 / `standalone.c` | 配置、事件循环、executor、启动参数、接收事件、最终 shutdown | 宿主决定 |
| `dm_runtime.cc` | 单 VM、同一程序的会话、root isolate、消息通知、子 isolate 关闭协调 | 进程 / 会话 |
| `dart_adapter.cc` | 上游 VM/IO API、标准库 hook、原生资源解析、初始化失败回滚 | 进程 / isolate |
| Dart VM / `dart:io` embedder | GC、VM worker、isolate group、端口、IO/SSL/进程监视 | 由上游实现清理 |

Flutter Engine 继续管理它自己的 VM 初始化和退出，使用自己的 ICU 注册和 isolate 入口。静态库提供 VM 实现，不要求 Flutter 调用 dm 会话宿主；本次补齐不会在 Flutter 中启动第二份 VM，也不改变 Flutter 的符号导出策略。

## 初始化顺序

1. **构建时准备 ICU**：`prepare.dart` 从 DM 已锁定的 `third_party/icu/flutter/icudtl.dat` 生成静态数据对象，16 字节对齐、只读、进程全生命周期有效。独立符号 `dm_runtime_icu_data` 避免与上游 CLI 的 `kIcuData` 重名。数据 SHA-256 记录在 core 输入和 `sdk.json`；`build.sh --reuse-native` 调用的 `rebuild_core.py` 路径同样从已校验离线归档恢复和嵌入。运行时不读取宿主 ICU 文件，不联网，不添加第二份离线依赖库。
2. **配置**：宿主在第一次会话前调用 `dm_runtime_configure()`，参数同步复制。可设置 VM flags、进程身份、包配置、证书和服务等。可选 CLI 宿主显式解析 `DART_VM_OPTIONS`；嵌入 API 不隐式读取它。第一次 VM 尝试后配置锁定。
3. **预留会话与 executor**：`dm_session_open()` 校验 ABI、program/build ID、参数和 executor，保证进程只有一个活动业务会话；绑定 executor，安排启动超时检查。回调与超时分别使用 dm 自己的工作线程。
4. **owner 线程开始启动**：宿主处理 wake token，调用 `dm_executor_pump()`，进入 `Session::Start()`。VM 仅尝试初始化一次，失败不会在同一进程重新初始化。
5. **进程前置设置**：`InitializeProcessSignals()` 查询 SIGPIPE；默认 `SIG_DFL` 改为 `SIG_IGN`，已有忽略或自定义处理器保持。对启动线程阻塞 SIGTTOU，后续 VM/IO 线程继承该 mask。不会安装 SIGSEGV/SIGBUS 崩溃处理器。随后注册已嵌入 ICU，设置 executable、resolved executable 和 argv。进程身份与 argv 缓冲区只写一次，避免子 isolate 并发重写；显式 resolved 路径先于默认路径解析设置。
6. **IO 与 VM**：设置 socket/证书/文件监视等选项；调用 `dart::embedder::InitOnce()` 捕获 cwd、启动 IO/SSL/进程支持。设置 VM flags，填充 `Dart_InitializeParams`：版本、熵源、文件 open/read/write/close、isolate/group 回调，调用 `Dart_Initialize()`。文件回调支持 VM 日志和时间线文件，不只服务于 Dart 的 `File`。
7. **VM 后置设置**：Profile 注册标准流捕获与 embedder 信息回调；需要时由 VM 创建 service isolate。该阶段失败立即回滚，先清 VM，再清 IO。
8. **root isolate 与标准库**：创建 group/root isolate，安装原生资产 resolver、消息通知；进入 scope，按会话设置 `dart:io`、脚本 URI、包配置与 builtin `_Init`。为标准 `main` 或 dm 业务入口设置持久 handle，调用入口并处理微任务，退出 scope/isolate，转为消息驱动。root 创建/标准库初始化失败通过会话错误和关闭流程收尾，已经初始化的 VM 保留到显式 shutdown。
9. **子 isolate**：初始化回调先登记到 group，再设置标准库。失败时撤销登记；正常退出由 shutdown/cleanup 回调移除活动项、减少待清理计数并唤醒宿主。子 isolate 不写进程身份或 argv。

SIGPIPE 为进程范围设置，SIGTTOU 为线程范围设置。宿主须在启动期间协调信号配置，避免其他线程同时替换处理器。初始化后这些设置保留；dm 不在退出时覆盖宿主后来设置的新处理器，也不撤销其他线程的 mask。若宿主保留一个自行终止进程的 SIGPIPE 处理器，其行为仍由宿主负责。

## 正常关闭：先会话，再进程

**会话关闭不是 VM 退出。** `dm_session_close()` 请求关闭，宿主继续 pump，直至收到 `DM_EVENT_CLOSED`。

1. 停止接收业务命令并清理队列；从 root 通知注册表移除会话。
2. 在 root owner 线程进入 isolate，将 group 标为 closing，拒绝新子 isolate 并 kill 已登记的子 isolate。
3. 清除 root 消息通知和持久 handle，调用 `Dart_ShutdownIsolate()`。不再使用已释放的 isolate 指针。
4. 等待所有子 isolate 的 cleanup 回调完成；未完成时退出本轮 pump，让宿主继续处理唤醒，不阻塞宿主等子线程。
5. 释放 group，解绑 executor；给未完成请求发送终止回复，再发送 CLOSED。此后可重新打开**同一个程序**的新会话，VM 和 IO 保持。

**进程 VM 退出**由宿主在 CLOSED 后，从事件回调之外的宿主线程调用 `dm_runtime_shutdown()`：

1. 拒绝活动会话和从 dm 回调/超时线程发起的 shutdown，避免线程自 join。标记为终态，阻止新会话/配置；不能再次初始化 VM。
2. 若 VM 初始化成功，调用 `Dart_Cleanup()`：上游负责 service isolate、VM workers、GC、端口和时间线 recorder 的停止与刷盘。成功后才允许销毁 IO。
3. 调用 `dart::embedder::Cleanup()`：清除 Dart 注册的信号监听，并经 `CleanupDartIo()` 停止 IO event handler、子进程退出监视、SSL、Process 和 IOService。子进程监视线程已包含在这里，不应重复实现或遗漏调用。外部进程的生命周期仍由业务/宿主决定。
4. 执行宿主明确配置的临时目录删除；显式 Dart `exit()` 的 depfile/临时目录处理沿用独立的 ExitHook。
5. 取消 dm 启动超时任务并 join 超时线程；排空已排队的事件回调并 join 回调线程。返回后宿主可释放回调 context、程序快照和 executor 关联资源。

重复 shutdown 返回第一次的结果；清理失败不会在第二次调用中伪装成功。VM 清理失败时保留 IO，避免尚存 VM 使用被释放的 IO；此时应按错误处理，不尝试新 VM。线程清理不在持有全局 manager 锁时执行，防止尚在返回的 CLOSED 回调与宿主互相等待。

ICU 常量数据、少量进程配置和已停止的线程控制对象保留至进程结束；它们不持有运行中的 VM/IO 或工作线程。正常 shutdown 不调用全局 ICU `u_cleanup()`，避免破坏同一宿主使用的 ICU。强制 `_Exit`、外部 kill 或崩溃不保证执行正常刷盘/回调流程。

## 失败收尾

| 失败阶段 | 清理与后续行为 |
| --- | --- |
| ICU/信号/配置检查 | 未启动 VM/IO，直接返回错误；成功设置的进程信号/ICU 保持上述生命周期约定 |
| `InitOnce` 失败 | 上游在 IO 启动前检查 cwd，返回错误；不调用未初始化的 VM cleanup |
| VM flags / `Dart_Initialize` 返回错误 | 清理已启动 IO；不会调用未成功初始化的 VM cleanup |
| VM 后置回调注册失败 | 已初始化 VM 先 cleanup，再清 IO；保留原始错误，回滚失败附加诊断 |
| root/标准库/业务启动失败 | ERROR → 会话关闭，回收 root/children；宿主最终显式 shutdown VM |
| `Dart_Cleanup` 失败 | 不提前销毁 IO；shutdown 返回错误并保持终态 |

## 回归验证与升级检查

`dm/test/verify_runtime_initialization.dart` 已接入默认 tools 套件。也可单独运行：

```sh
<dm-sdk>/bin/dm dart --packages=dm-offline/build/workspace/.dart_tool/package_config.json \
  dm-offline/dm/test/verify_runtime_initialization.dart \
  --resources dm-offline/build/resources/rebuilt \
  --out dm-offline/build/tests/runtime-initialization
```

本轮最终候选：五个平台（macOS、Android、iOS 真机、iOS 模拟器、OHOS）的 Release/Profile 共 10 份静态库交叉编译并校验哈希，macOS arm64 专项 44 项检查全部通过。Dart analyze 无问题，构建续跑回归 23 项（1 项可选真实构建跳过），离线源码完整性随移动测试补齐后为 278 项通过。构建证据在 `dm-offline/build/metadata/runtime-initialization-fixes.json`，运行证据在 `dm-offline/build/tests/runtime-initialization-fixes/verification.json`。既有 dist 未替换，缓存复用分支完成物料恢复验证，但未完整重跑 `--reuse-native` 打包。

测试覆盖 Release/Profile 的独立宿主和纯 C 宿主，动态 Emoji/Letter/Greek/Number 属性正则、真实关闭 stdout 管道、保留宿主 SIGPIPE、SIGTTOU mask、32 个并行 isolate 身份、Profile 时间线真实内容与退出刷盘。另编译测试专用注入对象，验证 VM 前/后失败的清理次数与顺序，以及回调线程排空、超时取消、显式 shutdown 的终态。测试只对临时翻译单元注入失败，生产代码没有测试环境开关。

已有 `native/test/checks.c` 和 `verify_build_api.dart` 继续覆盖活动会话拒绝 shutdown、同程序重新打开、请求终止与存活子 isolate 的关闭。每次升级 Dart 需核对 `runtime/bin/main_impl.cc`、`dart_embedder_api_impl.cc`、`dart_io_api_impl.cc` 以及 Flutter `runtime/dart_vm.cc` 的新增前置/后置要求，并在对应平台运行验证。交叉编译成功不能替代 Android/iOS 设备验收。


## Android / iOS 模拟器复验（2026-12-07）

本轮使用上述候选资源（core SHA256 `61c5b7274fb03062b248ea60a8bb9bfa089004961fc62f690308e576387c28aa`），在 Android 16 / API 36 arm64 模拟器及 iPhone 18 Pro / iOS 27.0 arm64 模拟器实际运行，Release/Profile 四组全部通过。`verification.json` 记录四份候选 runtime 哈希、设备信息以及 182 个成功的构建、部署、运行和结果检查步骤。

- 独立 C 宿主与纯 C 嵌入宿主：四类动态 Unicode 属性、32 个并行子 isolate 身份、存活子 isolate 关闭、真正关闭读端的 stdout 管道、自定义 SIGPIPE 保留与 SIGTTOU mask。
- 两平台两档均完成命令行和应用沙箱内的完整 C 会话测试，均输出 `DM_C_SDK_CHECKS=0`；应用输出 `DM_APP_CHECKS=0`。覆盖请求/异常、取消、事件顺序、close/reopen、存活子 isolate、超时、线程归属与不可逆 VM shutdown。
- 两平台 Profile 均验证时间线文件实际内容及 shutdown 刷盘、VM 前后失败回滚的清理顺序/次数、工作线程排空/join、超时任务取消和未启动 VM 时的 shutdown 终态。

可重复入口（先启动两个 arm64 模拟器，并选用新的输出目录）：

```sh
<dm-sdk>/bin/dm dart --packages=dm-offline/build/workspace/.dart_tool/package_config.json \
  dm-offline/dm/test/verify_runtime_mobile.dart \
  --resources dm-offline/build/resources/rebuilt \
  --out dm-offline/build/tests/runtime-initialization-mobile \
  --android-device <adb-serial> --ios-simulator <simulator-udid>
```

测试只调用本机已有 Android SDK/NDK/JDK 和 Xcode，不联网；设备测试需要显式选择，不放进默认无设备的 tools 套件。iOS 模拟器可执行文件仅用于测试自定义宿主，不扩展产品的 `-buildmode exe` 平台范围。ArchiveEmitter 的原始描述符保持嵌入权限；独立宿主测试使用测试侧描述符副本，按独立宿主方式补上 standalone 许可。Android 测试动态库用 `--exclude-libs,ALL` 隐藏归档内部符号，保留测试宿主入口。

证据在 `dm-offline/build/tests/runtime-initialization-mobile/verification.json`、各 target/mode 下的 `app-result.txt` / `app-checks.log`，最终运行日志为 `dm-offline/build/logs/runtime-initialization-mobile-probes.log`。测试应用均已卸载，专用临时 Android AVD 已停止删除；原有 iOS 模拟器保持运行。已删除合并静态归档并裁去 Android 测试程序调试节，保留约 190 MiB 可运行测试产物和日志。本轮未重建 Flutter Engine、未替换既有 dist；iOS 真机/OHOS 的运行验收与完整 `--reuse-native` 重新打包仍不在本次完成范围内。


## 生命周期重构与格式规范（2026-12-07）

移动端首次复验后，进一步整理了 DM 自有 native 实现。公共 C ABI 8 / protocol 4、参数布局、进程单 VM、会话 close/reopen、线程归属和事件顺序保持。原版 VM/第三方代码未改动。

- `dart_adapter.cc` 的协调入口明确列出进程前置设置、身份、IO、VM flags/参数和后置回调。`RollbackInitialization()` 统一保存原始错误与回滚诊断；`InitializationStage` 用 `empty/io_ready/vm_ready` 表达实际资源，逆序清理。
- `dm_runtime.cc` 用 `VMPhase` 的 `not_started/initialization_failed/running/shutdown` 替换初始化/尝试/退出的布尔组合。它负责公开 API 生命周期；adapter 的 stage 负责实际资源，两者分别表达策略与资源所有权。
- `Session::Start()` 中的标准库/业务入口整理为 `StartRootEntry()`；`Finish()` 中 root 的通知、持久 handle 和 isolate 释放整理为 `ShutdownRootIsolate()`。scope/isolate 进入退出边界、等待 children 与 CLOSED 的顺序保留。
- 自有 native 的 30 个 C/C++/Objective-C 文件统一格式；`.clang-format` 和离线 `format_native.py` 提供改写/检查入口。生产实现的结构重构集中在上述两个生命周期文件，其他原有文件与按同一规则格式化的修改前版本逐字相同。详见 [native 结构说明](../dm-offline/dm/native/README.md)。

补充了两类回归：VM cleanup 返回错误时必须保留 IO，随后测试专用 adapter 清理完成且重复清理不重复释放；公开会话的首次 VM 初始化失败后拒绝重新配置、再次会话返回已有失败，最终 shutdown 保持终态。测试专用失败注入没有加入生产开关。

本轮候选 core SHA256 为 `5769fdbb0ace91207fc2fc8ac2a22a922c672cdbbd94c931ebf0332e8d285a5f`。五平台双档共 10 份 core 编译与哈希验证通过；macOS 专项 48 个构建/运行检查步骤通过；Android 16 arm64 与 iOS 27.0 arm64 模拟器 Release/Profile 再次完成独立/嵌入宿主、完整 C 生命周期和应用沙箱验收，共 201 个成功步骤。没有替换既有 dist 或重建 Flutter Engine。

本轮证据位于 `dm-offline/build/tests/native-refactor/`：`build-verification.json` 记录 10 份候选及 core 哈希，`formatting-review.json` 记录纯格式变更比对，`macos/verification.json` 与 `mobile/verification.json` 记录真实运行。日志为 `dm-offline/build/logs/native-refactor-{prepare,macos,mobile}.log`。旧章节保留之前修复与首次模拟器验收记录，其候选哈希/计数属于当时版本。
