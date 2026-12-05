# REVIEW-005：Pub 闭包完成后的验收阻塞

2026-12-04。用户授权更新缺少或版本不一致的 Pub 依赖。该项已完成：0020 调整 Flutter SDK 包约束，独立 Pub metadata patch 只作用于打包副本，新增四个 Flutter 独有离线包；未修改 dm 源码、原始输入归档或 native Engine。

## 已通过的依赖与编译验证

- 清空应用目录和测试 Pub cache 后，以 FM 自带种子缓存创建标准模板（包含 cupertino_icons、flutter_test、flutter_lints），禁网 `flutter pub get --offline` 成功；`--enforce-lockfile` 复验成功，无应用 dependency_overrides。
- 最小 framework 及包含 flutter_localizations、flutter_driver、flutter_test 的项目分别禁网求解成功。
- 候选 SDK 移动目录后，移除 PUB_CACHE 环境变量，使用自身默认缓存求解成功；没有引用旧 SDK 路径或个人 Pub cache。
- Android 执行 Gradle 实际使用的 `android_aot_bundle_release_android-arm64`，生成应用 ELF AOT 和资源；iOS 执行 `release_ios_bundle_flutter_assets`，生成真机 App.framework 和资源。真实 MaterialIcons 字体裁至 1368 bytes。
- 标准模板的 widget test 使用相同 Product platform 成功编译为 Kernel。此项证明 flutter_test/test_api 等源码兼容，不代表运行 widget tests 或提供 Debug Engine。

这些探针不能代替 APK/AAB/iOS App 的完整打包和设备运行。

## A：Android 编码、离线闭包与端到端验收已完成

用户授权下载补齐 Gradle。现已导入模板指定的 `gradle-9.1.0-all.zip`（232,491,070 bytes），SHA256 为 `b84e04fa845fecba48551f425957641074fcc00a88a84d2aae5808743b35fc85`，与 services.gradle.org 官方 checksum 一致。官方分发慢，最终从腾讯镜像取得相同字节，来源固定于 required/gradle.lock.json。归档配置 Git LFS；维护入口 `python3 -B tools/import_gradle.py --fetch [--mirror tencent]` 不由普通构建调用。

SDK 从该归档展开 Wrapper 所需目录，按原始分发 URL 的 MD5/base36 规则定位缓存，保存全文件哈希、权限和 .ok 标记。默认 GRADLE_USER_HOME 指向 SDK 内 fm-gradle-home，保留显式覆盖；验收缓存由 SDK 的已核验副本以 APFS clone 预置。普通构建不下载、模板版本和 distributionUrl 不改动，原有 Engine 构建使用的 Gradle8.11.1 未替换。

验证：原始应用 gradlew --version --offline --no-daemon 成功，输出 Gradle9.1.0；SDK默认缓存及移动SDK后的默认缓存启动成功。16项Python测试通过，覆盖归档损坏、路径穿越、SDK篡改、隔离cache多余JAR、缓存幂等及沙箱网络边界。普通入口验证71项FM/dm输入。

首次打包在 Gradle FileLockContentionHandler 的本机 UDP socket 遇到沙箱限制。仅构建脚本沙箱调整为允许本机绑定/监听及loopback出站，外部TCP/UDP出站仍禁用，并用真实socket回归验证。未修改Gradle源码或应用模板。

此前 APK/AAB 在 android/settings.gradle.kts 的 Flutter 插件 includeBuild 处失败。原因已核对：local.properties 的 flutter.sdk 为UTF-8中文路径，而模板 `inputStream().use { properties.load(it) }` 使用Java Properties的Latin-1解码，路径变为 `AIå·¥ä½...`，因此报告 included build does not exist。

用户要求继续 Android 端到端后，0022-gradle-local-properties-utf8.patch 将 app settings Kotlin 模板、module settings Groovy 模板及 FlutterAppPluginLoaderPlugin 的属性读取统一为 UTF-8 Reader。其他读取点已使用 UTF-8，无须更改。没有改变属性写入格式。

新增回归实际编译/执行三个入口提取出的 Kotlin/Groovy 读取语句，读入包含中文与 emoji 的 SDK 路径；原实现三处均失败，修复后三处均通过。补丁新目录重放、workspace 身份校验及幂等通过。禁网 Tools Kernel 编译、119 项 Tools 测试、8 项真实字体测试通过；17 项 Python 回归通过。

已补齐并封存应用的 Maven 闭包：1075 文件，归档 412262825 bytes，SHA256 `62712d97e2e650ee26846d6ac17e413b107847ef06a52203364a370d8f605d12`，来源和逐文件哈希见 required/android-maven.lock.json。维护时使用官方 Google/Plugin Portal/Maven Central，Central 大文件超时后可通过 Aliyun 镜像取得同版字节；已有 sidecar checksum 在封存时校验。普通构建使用 SDK 自带文件仓库和 offline 模式，不运行维护 HTTP 服务、不读取个人依赖缓存。定制 Engine embedding/arm64 JAR 与 POM 从已核验产物生成独立本地仓库，官方仓库排除 io.flutter。

AGP9.0.1 应用默认还需要 Build Tools36.0.0 和 CMake3.22.1，已导入官方 ZIP 并对照 repository2-3.xml 的大小/SHA1 校验，另存 SHA256。原有36.1.0和 Engine Gradle8.11.1不改写。0023 仅调整 Gradle NDK ABI filter，从上游三种 ABI 收窄为 arm64，与已批准的产品范围一致；不修改 VM/Engine 实现。

最终 `./build.sh acceptance --target android` 返回0：删除应用产物及隔离 Gradle cache，预置固定 Wrapper、文件仓库配置后，在外部网络禁用的沙箱中创建标准项目、Pub离线求解、APK及AAB Release打包全部通过。CMakeCache只出现arm64-v8a；SDK默认GRADLE_USER_HOME下的APK构建也通过。两种包仅含arm64的libapp.so/libflutter.so，Engine哈希匹配保留的定制Engine stripped产物，链接阶段三个关键VM API各定义一次。

Android36 arm64模拟器成功安装并运行：计数0→1、后台/前台恢复保持1、杀进程重启回到0，应用日志没有VM初始化错误或崩溃。截图和命令记录保留。119项Tools单元、8项字体集成、21项Python回归及76项输入校验通过；dm SDK和两端native Engine没有重编。

复验入口：`./build.sh acceptance --target android`；已有arm64设备可用 `python3 -B tools/verify_android_device.py --adb <adb> --serial <serial>`。设备脚本检查当前APK/AAB哈希与实际UI/进程行为，必须在打包完成后执行。

证据：build/metadata/android-build-acceptance.json、build/tests/android-emulator/result.json、counter-after.png、application.log，以及 build/tests/end-to-end/{android-apk,android-aab,android-default-gradle-apk,gradle-offline-help}.log。
证据：`build/tests/gradle-offline/{before-android-apk,socket-blocked-android-apk}.log`保留前两层失败；当前 `build/tests/end-to-end/{gradle-wrapper-version,bundled-default-gradle,relocated-default-gradle,gradle-offline-help,android-apk,android-aab}.log`。汇总见 `build/metadata/gradle-distribution-verification.json`。

## B：iOS Swift Package Manager 的嵌套沙箱失败（模拟器已解决）

原始 `flutter build ios --release --no-codesign --no-pub` 在 Xcode resolve Swift Package dependencies 阶段报告：

```
sandbox-exec: sandbox_apply: Operation not permitted
```

2026-12-05，0025 仅在 DM_OFFLINE 下给 xcodebuild 传 `-IDEPackageSupportDisableManifestSandbox=YES -disableAutomaticPackageResolution -skipPackageUpdates`，关闭 manifest 内层沙箱，保留外层禁网及默认 SwiftPM；只在实际 build 命令指定项目内 DerivedData，避免无 scheme 的设置探测失败。

0024 开启 arm64 模拟器 Release build/run，0026 按本机模拟器 SDK 最低系统版本提高构建参数（本机 13.0→15.0）。标准 Flutter 模拟器工程的离线创建、Pub、完整 Runner 打包、flutter run 源码构建/安装/启动与 XCTest 交互/生命周期均通过。XCTest 的本机 Unix socket IPC 已加入沙箱允许范围，外部 TCP/UDP 仍拒绝，真实 socket 回归通过。

证据：`build/tests/ios-simulator-end-to-end/{result.json,device-result.json,ui-summary.json,build.log,flutter-run.log,ui-tests.log}`。说明和复验见 [iOS 模拟器 Release](IOS-SIMULATOR-RELEASE.md)。旧真机失败日志 `build/tests/end-to-end/ios-app.log` 为历史记录；真机 Runner 尚未重新打包/签名/运行，不能据此标为真机已通过。

## C：分析服务初始化 JSON 解析失败（已修复并验证）

用户完成原因 review 后明确授权“请修复”。根因位于 Flutter Tools `lib/src/dart/analysis.dart`：LSP 消息头使用 `message.length`（UTF-16 code units），而协议要求 UTF-8 字节数。工作区名称包含中文时，初始化正文为 627 bytes，消息头仅声明 613，导致分析服务收到截断 JSON 并退出 255：

```
FormatException: Unterminated string (at character 600)
..."capabilities":{"window":{"workDoneProg
```

0021-analysis-lsp-utf8-content-length.patch 将正文先编码为 UTF-8，用实际字节数生成消息头，并通过 stdin.add 发送完整字节包。请求、通知和回复均经过这一入口；接收端原本已按字节解析。只修改 Flutter Tools 和新增测试，不修改 dm、VM、Engine 或 Pub 输入。

验证结果：

- ASCII、中文、中文加 emoji 路径三组字节流回归，覆盖 initialize、initialized、自定义 Unicode 请求和 Unicode 请求 ID 的回复；旧实现三组均失败，修复后三组通过。测试加入 `./build.sh tools` 默认回归。
- 禁网 Tools Kernel 编译和 119 项单元回归通过；候选 SDK 重新组装，复用现有 native 产物，8 项真实字体集成通过。
- 标准模板 `flutter analyze --no-pub` 返回 0，显示 No issues found。
- 中文加 emoji 工作目录下，正常源码返回 0；未定义变量返回 undefined_identifier 和退出码 1。该检查加入完整 acceptance 入口，临时源码在 finally 中删除。
- 0021 的两文件补丁原始输入重放、幂等检查和完整 workspace 身份校验通过；10 项 Python 回归及 70 项 FM/dm 输入校验通过。

证据：`build/tests/lsp-fix/{before-tests,after-tests,original-app-analyze}.log`、`build/tests/lsp-fix/patch-replay.json`、`build/tests/end-to-end/{app-analyze,analyze-unicode-clean,analyze-unicode-diagnostics}.log`、`build/metadata/lsp-fix-verification.json`。完整探针状态仍见 `build/tests/end-to-end/result.json`。Android 及 iOS 模拟器的后续通过结果见 A/B；iOS 真机与完整 native 空缓存重建仍未验收。
