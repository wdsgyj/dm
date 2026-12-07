# FM 离线 Flutter SDK

以 Flutter 3.44.9 为基线，使用 dm 锁定的定制 Dart 3.14.2 替换原 Dart；目标为 Android arm64-v8a、iOS 真机 arm64 和 iOS 模拟器 arm64，仅 Release，每个进程只允许一份 VM 实现。

2026-12-05，标准 Flutter iOS arm64 模拟器 Release 端到端验收已通过：离线创建/Pub、`flutter build ios --release --simulator`、`flutter run --release`，以及 XCTest 计数器点击 0→1、后台恢复保持 1、进程重启回 0。候选 SDK 位于 `build/sdk/flutter`，iOS 缓存的 XCFramework 同时包含真机和模拟器 arm64。0024–0026 保存 Tools 模拟器开启、SwiftPM 离线配置和本机模拟器 SDK 最低系统版本适配；138 项 Tools 回归通过。复验入口与证据见 [iOS 模拟器 Release](docs/IOS-SIMULATOR-RELEASE.md)。

Android arm64 Release 已通过标准 APK/AAB 打包、空 Gradle 缓存禁网重建和 Android36 arm64 模拟器交互/生命周期验收。iOS 真机签名与运行、完整 native 空缓存重建仍未验收；模拟器通过不替代这些检查。

当前复用相邻 dm-offline/dist 中已发布并验证的 dm SDK，FM 不构建 dm。2026-12-04 已切换到通过八组默认验收的 `2026-12-04_18-09-26-322/dart-sdk`，libc++ ABI 仍为 Flutter 的 `__fl`。旧 [REVIEW-002](docs/REVIEW-002.md) 的 frontend platform 覆盖问题已由 dm R01 修复，新成品已通过 Android/iOS 的最小 dart:ui 前端编译。[REVIEW-003](docs/REVIEW-003.md) 的三类 API 不兼容已获批准，按新版 Flutter 对应修改逐项回移为 0015–0017；Tools Kernel 编译和 31 项 Dart 回归测试通过。Android APK/AAB 与 arm64 模拟器现已通过；iOS 模拟器标准 App 打包与运行已通过，真机验收仍未完成。

2026-12-04 已使用上述新 dm dist 重建两端 Engine，Android embedding JAR 和 iOS 真机 Framework/XCFramework 均通过校验，三个关键 VM API 在各二进制中各定义一次，链接图排除目标源码 VM 和重复 C++ 实现；两端 dart:ui 前端到目标 AOT 生成均通过。产物位于 `build/artifacts/fm_android_release_arm64/`、`build/artifacts/fm_ios_release_arm64/`，各目录 manifest.json 记录文件哈希；本轮汇总见 `build/metadata/fm-resume-2026-12-04.json`。已删除完成构建的 Ninja 输出和对象缓存，保留后续 SDK 对接需要的展开源码/工具目录。SDK 内的 gen_snapshot 包装器通过相对路径使用集成 dm，候选移动验证通过，但完整应用验收尚未完成；上游归档中的 darwin-x64 文件名也不表示支持 x64 宿主。`build.sh clean` 会删除这些构建产物。

## 版本与物料规则

- Flutter 独有依赖采用参考工程已经固定的版本。HarfBuzz 固定为 6f4c5cec306d31e6822303f5ba248a14293d588e，其提交说明为 13.2.1；不再下载原 Flutter DEPS 的另一版本。
- Dart 和所有 dm 依赖统一采用相邻 dm-offline 的 sources.lock.json、patches/manifest.json；共享路径指向同一展开副本，不在 FM 保存旧版本或重复归档。
- Flutter 基线 tag/revision/tree 已用参考归档中的 Git 对象核验，未独立联网核验。基线为 6b182d2c7585eba26d4edce0f97630effd256c33，未应用旧融合定制 patch。
- 普通入口通过系统 sandbox-exec 禁网，移除代理环境，不查询版本、不下载；缺输入失败。仅维护导入工具接受显式参考路径，普通恢复和构建配置不读取 flutter-offline-build。
- 原始归档不改写。已批准的 Flutter VM snapshot 接口迁移，以及依赖、工具和 Apple 工具链适配见 required/patches/manifest.json，按顺序和输入/输出哈希应用。后续新增实际源码/工具行为变化时仍需先 review。

## 生成可交付 SDK

在本目录运行 `./build.sh`（等价于 `./build.sh build`）：校验和恢复离线物料，构建 Android/iOS 真机/iOS 模拟器 arm64 Release Engine，编译并测试 Flutter Tools，组装完整 SDK，再验证并输出 `dist/<构建日期时间>/fm-sdk/`。FM 只使用 dm-offline/dist 中已发布、通过校验的 dm SDK，不构建 dm；缺少合适的 dm 成品会直接失败。

已有本工程保留的原生构建产物时，可执行 `./build.sh --reuse-native`。它校验 Engine 的成功记录、原始 GN 配置、源码/工具/补丁身份、单 VM 检查和逐文件哈希，并复用匹配的宿主工具；仍重新编译/测试 Tools 和组装、验证交付 SDK。仅追加的 Tools/Pub 适配不要求重建 Engine；原生物料变更或产物损坏会拒绝复用，需运行普通完整构建。

交付目录的 `bin/flutter`、`bin/dart`、`bin/dm` 和 `bin/dmr` 共用 `bin/cache/dart-sdk` 内的一份完整 dm SDK；保留其原始文件和 package 身份，不裁减 dm 自身的 JIT/工具/runtime 能力。整目录可移到其他位置并将 bin 加入 PATH，无需相邻 dm-offline、build 或参考工程。宿主仍需 macOS arm64、Xcode，以及 Android 构建所用 Android SDK/NDK/JDK；这些系统工具链不打入 FM SDK。Flutter 产品仍只有 Release/arm64，dm 自身的能力遵循其原有约定。

输出前在 `dist` 暂存目录运行独立检查：禁止外部网络及读取 FM 的 build/workspace、build/resources、build/sdk、required 和整个 dm-offline，使用 SDK 默认内置 Pub 缓存，执行版本/dm/dmr/集成 gen_snapshot/缓存检查、标准项目离线创建与求解、analyze，以及完整 iOS 模拟器 Release 构建。只有通过后才以最终时间目录发布；失败清理半成品并保留测试日志，不影响旧 dist。package.json 保存全部交付文件哈希/权限和验证范围，FM-SDK.md 保存安装与使用说明。

编译、Tools 和应用进程分别置于禁网沙箱；协调脚本只调度进程、复制和校验本地文件。独立交付检查使用额外禁止读取维护物料的单层沙箱，避免 macOS 嵌套更严格沙箱失败。检查临时应用和 Xcode 缓存自动删除，目录复制使用 APFS clone；默认不额外生成压缩包。日志位于 build/logs 和 build/tests/distribution，最新交付记录在 build/metadata/sdk-distribution.json。clean 删除全部 build 内容，保留 dist 中已交付的 SDK。

## 当前入口

分阶段维护和验收入口仍然保留；其中 sdk 仅组装 build/sdk/flutter 候选，不执行完整构建或交付。

```sh
./build.sh
./build.sh --reuse-native
./build.sh verify
./build.sh prepare
./build.sh configure --target all
./build.sh engine --target all
./build.sh frontend --target all
./build.sh tools
./build.sh sdk
./build.sh acceptance
./build.sh acceptance --target android
./build.sh acceptance --target ios-simulator
./build.sh clean
```

verify 校验 FM/dm 元数据、归档和 patch；prepare 从本地材料恢复 workspace；configure 校验并复用 dm-offline/dist 下匹配锁定 Dart revision 的最新可用 SDK，生成 host、Android、iOS 真机及模拟器 Release 配置，也可分别选择目标。缺少或校验失败时直接报错，不回退 bootstrap 种子，不自动构建 dm。engine 支持 android、ios、ios-simulator 或 all，先恢复和配置，再构建所选移动端 Release Engine、检查库/JAR/Framework 和关键 VM 符号，将输出整理到 build/artifacts 后自动删除对应 Ninja 对象缓存；失败保留现场。默认命令为完整 build；configure 只生成配置。sdk 消费已经验证的 Engine 和 Tools 产物，组装候选 SDK 并构建/验证必要主机工具；通过后签发真实 font-subset stamp，不再构建 const_finder。acceptance 独立探测 CLI、移动目录、缓存和 Pub；应用前置条件成功后才尝试 APK/AAB/iOS 编译。记录在 build/tests/end-to-end/result.json；完整双平台入口当前仍非零退出。`acceptance --target android` 单独清空 Android 应用和验收 Gradle 缓存、离线创建/Pub 求解并构建 APK/AAB，通过时返回零；不重编 Engine 或 dm。`acceptance --target ios-simulator` 冷建标准 iOS 模拟器 Release 应用，设备运行另用 `tools/verify_ios_device.py --device <UDID>`。configure/engine 的 all 包含三个移动目标；frontend 的 all 仍检验 Android 和 iOS 真机，模拟器 AOT 由标准应用验收覆盖。clean 删除全部 build 内容，保留 required 和 dist。

frontend 使用当前 dm dist 和同一提供者构建的 Engine platform，编译最小 dart:ui 程序并调用集成 gen_snapshot 生成对应 Android ELF/iOS 真机 Mach-O AOT 产物；结果写入 `build/tests/flutter-frontend-release/`。tools 应用已验证的兼容补丁，使用 `required/packages.lock.json` 指定的本地依赖编译 Flutter Tools，并运行专项及上游清单、Apple 路径和 I/O 测试；目前编译及 138 项回归均通过，日志在 `build/tests/flutter-tools/`。补丁应用器与 Pub 元数据隔离、SDK 完整性等另有 27 项测试，可执行 `python3 -B -m unittest discover -s test -p "*_test.py"`。这两个入口均通过统一禁网入口执行，不等同完整 SDK 或设备验收。

Flutter Tools 新增离线包由维护导入器 `tools/import_pub.py --archive <参考归档>` 一次性导入：只保留 22 个 Flutter 独有包，复用 77 个 dm 包和现有 archive 源码；测试额外复用同份 dm 源码中的 test、node_preamble，不新增归档。归档约 2.8 MB，构建只读取 FM/dm 下的输入。显式 package_config 用于检验源码兼容性，原工具显式包映射与应用 Pub 求解分别验收；0020 已将 SDK 共享包精确约束对齐 dm，标准应用的离线 Pub 求解和锁文件复验通过。

应用 Pub 物料见 `required/app-packages.lock.json` / `sources/flutter-app-pub.tar.gz`：只新增 characters 1.4.1、material_color_utilities 0.13.0、flutter_lints 6.0.0、cupertino_icons 1.0.8（约 3 MB），共享包复用 dm。维护导入器 `tools/import_app_pub.py --reference-pub <参考归档> --fetch-missing` 仅按固定版本导入缺包；普通构建不调用该入口。SDK 默认使用自身 `bin/cache/fm-pub-cache`，保留显式 PUB_CACHE 覆盖；metadata patch 只改 SDK 中的 flutter_lints/leak_tracker 拷贝。标准模板、framework/test/localizations/driver 的禁网 Pub 求解、锁文件复验及移动 SDK 后默认缓存求解通过，不依赖个人缓存。完整 Flutter 开发 workspace 的所有 dev 包未进行整体 Pub 求解。

标准模板在两端的 Release Dart AOT/资源组装和 widget test Kernel 编译已通过；完整 APK/AAB 已通过 Gradle9.1.0 冷缓存禁网打包，iOS 模拟器 Runner 已完成离线构建与 XCTest 端到端运行，SwiftPM 嵌套沙箱通过仅作用于离线构建的配置解决，analyze 初始化 JSON 异常已由 0021 修复，标准模板和 Unicode 路径的真实分析验证通过，详见 [REVIEW-005](docs/REVIEW-005.md)。

Android应用Gradle分发固定为9.1.0-all，归档及官方SHA256见 `required/gradle.lock.json`；232,491,070bytes归档由Git LFS管理。维护下载入口 `python3 -B tools/import_gradle.py --fetch`（可选 `--mirror tencent`）不被build.sh调用。SDK打包展开并核验分发文件，默认GRADLE_USER_HOME指向SDK内部，验收预置独立Wrapper缓存，不读取个人Gradle缓存。模板原始distributionUrl保持不变；Engine自己的Gradle8.11.1物料仍保留。构建沙箱允许Gradle本机IPC，禁止外部TCP/UDP出站。Maven 离线闭包已通过标准模板冷缓存禁网构建验证。

当前构建主机为 macOS arm64，依赖本机 Python >=3.12、完整 Xcode 和 Ninja。GN 复用 dm 固定工具；Android 使用已导入的固定 LLVM、NDK 28.2.13676358、Android SDK 36、Build Tools 36.1.0、Java/Gradle/embedding 资源。参考 LLVM 的 ld64.lld 无法读取当前 Xcode 27.2 SDK 的 arm64e.x1 TAPI，因此 Apple 编译/链接选择声明的 Xcode 工具链，归档工具仍用固定 LLVM；这项构建路径适配不修改系统 SDK 或运行时源码。

新增超过 50,000,000 bytes 的归档已配置 Git LFS 属性，提交前仍须按仓库标准执行大小检查。当前没有暂存、提交或推送。

构建脚本兼容补丁 0014 将已移除的 Python pipes.quote 替换为等价 shlex.quote，仅影响 Java 构建错误的命令格式化；不修改 Engine/VM 行为。

## 验证范围与剩余工作

FM/dm 归档与补丁校验、主机和三个移动目标 GN 配置已通过。Android/iOS 各四个 VM 初始化、快照和 isolate 接口对象已按 dm 的非压缩指针 ABI 编译成功。主机自举使用已发布 dm 的 bin/dart；编译包映射仅包含 dm 锁定的 50 个编译器依赖，不对完整 Dart 开发 workspace 执行 Pub 解析。

目标 Engine 的 GN 链接闭包仅包含对应 dm Release runtime 归档，已排除原 Dart 源码 VM 目标；实际归档符号和 dm 集成 Android/iOS gen_snapshot 的 AOT 生成也已检查。本次同时通过最终 Engine 链接、JAR 内原生库哈希、独立产物 XCFramework 的真机/模拟器平台匹配，SDK XCFramework 包含两者、Release 标记及关键 VM API 各定义一次检查；Android 模拟器已通过启动、点击、后台恢复与进程重启；iOS 模拟器生命周期已通过，真机运行仍未验收。gen_snapshot 使用 `dm run gen_snapshot --target=<platform>-arm64 --runtime-mode=release`；不会另建各平台 gen_snapshot 可执行文件。

REVIEW-003 的三类兼容修改已通过编译与专项回归。SDK 候选已提供与本地产物对应的 engine_stamp.json 和相对 gen_snapshot 包装器；CLI 启动不再受该信息缓存阻塞，未下载官方 Engine 或回退旧 Dart。REVIEW-004 记录 const_finder 已完成的回移、已完成的 Release/arm64 缓存与命令约束，以及 已完成的 framework/模板 Pub 依赖闭包。新增阻塞见 REVIEW-005；Android Gradle/App 闭包、APK/AAB 和模拟器已通过；iOS 模拟器标准 App 构建和生命周期也已通过，之后仍需 iOS 真机打包、签名和生命周期检查，以及清空 build/caches、禁网和参考目录不可访问的完整重建验收。遇到新的实际源码不兼容时按原约定先 review。

Android 使用 `flutter build apk/appbundle --release`，默认且仅允许 `android-arm64`；iOS 使用 `flutter build ios --release`，模拟器添加 `--simulator`，均仅支持 arm64。0019/0024 补丁固定缓存、命令入口及底层构建检查，Debug/Profile 和其他目标架构会明确拒绝；版本标记仍校验，缺失或过期的受支持物料不会触发官方 Engine 下载。

0027 补丁在 iOS 真机/模拟器 `Flutter.framework/Flutter` 的最终链接阶段隐藏 `Dart_*` 动态导出，与 Android 保持一致。不修改 dm runtime 静态库、Dart API 原型或实现；Engine 内部仍直接链接同一份 VM，原版 DL 继续从 `NativeApi.initializeApiDLData` 取地址。Engine 产物检查同时要求原 API 不对外导出、公共 Flutter 入口保留、关键 VM 定义各一份。`python3 -B tools/verify_ios_simulator_engine.py --device <UDID>` 还会实测原名动态查询失败、DL 初始化、当前 isolate 查询和 DL 端口消息往返，以及 Release 启动/渲染/原生通道。完整 API 扩展表仍处于设计阶段，隐藏导出不代表该扩展已经实现。

用户已决定暂缓实施[完整 API 暴露方案](../docs/DM-EMBEDDER-API-EXPORT-DESIGN.md)，仅保留设计文档。后续升级 dm SDK 内置 Dart SDK、切换 FM 的 dm 成品或同步 Dart/Flutter 源码，必须保留上述导出策略：迁移并验证 0027 链接规则，重建后检查两种 iOS 动态库的全部 `Dart_*` 导出为零，并复验公共 Flutter 入口、单 VM、静态库原符号及原版 DL。规则按名称前缀检查，不固定 API 总数；升级新增的同前缀 API 同样隐藏。补丁失配或导出/DL 验收失败时应修复适配，不能通过移除隐藏规则或删除静态库定义绕过；版本同步不自动引入完整 API 桥接实现。

## 来源和设计资料

| 内容 | 位置 |
| --- | --- |
| 已导入 Flutter/独有依赖及哈希 | [sources.lock.json](required/sources.lock.json) |
| 已导入选定编译工具及哈希 | [tools.lock.json](required/tools.lock.json) |
| 构建补丁及应用顺序 | [patch manifest](required/patches/manifest.json) |
| 已批准的快照适配 | [REVIEW-001](docs/REVIEW-001.md) |
| 已修复的前端 platform 行为与复验 | [REVIEW-002](docs/REVIEW-002.md) |
| 已回移并验证的 Flutter Tools API 兼容 | [REVIEW-003](docs/REVIEW-003.md) |
| SDK 候选验收与新的源码/缓存审查点 | [REVIEW-004](docs/REVIEW-004.md) |
| 完整应用构建及分析服务阻塞 | [REVIEW-005](docs/REVIEW-005.md) |
| 应用 Pub 离线包及 metadata patch 身份 | [app-packages.lock.json](required/app-packages.lock.json) |
| Flutter Tools 离线包选择 | [packages.lock.json](required/packages.lock.json) |
| 单 VM 集成设计 | [INTEGRATION.md](docs/INTEGRATION.md) |
| 30 组旧定制功能及第二阶段选择 | [FEATURES.md](docs/FEATURES.md) |
| 需求与阶段状态 | [plan.json](required/plan.json) |
| dm/参考工程来源引用 | [materials.json](required/materials.json) |
| Dart 及依赖的历史比对 | [dependency-audit.json](required/dependency-audit.json) |
| 旧 Dart patch 的适用性检查 | [legacy-dart-patch.json](required/legacy-dart-patch.json) |
| 历史上游回移登记 | [upstream-backports.json](required/upstream-backports.json) |

第一阶段通过后，再选择并逐项迁移热更新、字节码、Native Channel、内嵌文件、静态 Engine 等第二阶段功能；当前不整包继承旧定制。

## Android 离线材料与运行验收

`required/android-maven.lock.json` 固定 1075 个 Maven 文件及来源/SHA256，物料归档为 `required/sources/android-maven.tar.gz`（412262825 bytes，LFS）。SDK 内部 `fm-android-maven` 包含文件仓库；Gradle init 脚本将原 Google/Maven Central/Plugin Portal 仓库映射为本地路径，并强制 offline。`io.flutter` 只从已核验的定制 Engine JAR/POM 生成，不下载官方 Engine。

`required/android-app-tools.lock.json` 固定 Build Tools36.0.0 和 CMake3.22.1 的官方 ZIP、官方 SHA1 与 SHA256。它们补齐原 Android 材料缺少的应用默认工具；原36.1.0不改写。恢复入口按 ZIP 逐文件验证已有安装，缺项从本地归档展开。

维护导入与普通构建分开：`python3 -B tools/import_android_tools.py --fetch`；`python3 -B tools/import_android_maven.py --fetch --task assembleRelease` / `--task bundleRelease`，可用 `--mirror aliyun` 加速 Central，完成后 `--seal` 固定物料。普通 `build.sh` 不调用维护下载器，不读取个人 Gradle/Pub 缓存。显式覆盖 GRADLE_USER_HOME 时，调用 `android_maven.seed_home` 预置对应 init 配置；默认 SDK 缓存已自动配置。

模拟器需事先启动 arm64 镜像，运行 `python3 -B tools/verify_android_device.py --adb <adb路径> --serial <设备序列号>`。该脚本核验 APK/AAB 仅含 arm64、包内 Engine 哈希与单 VM 产物身份，再安装标准计数器 App，检查 0→1、后台恢复和进程重启。打包证据见 `build/metadata/android-build-acceptance.json`，运行证据/截图见 `build/tests/android-emulator/`。这是标准模板的端到端验收，不代表任意第三方插件或 iOS 真机已验收。
