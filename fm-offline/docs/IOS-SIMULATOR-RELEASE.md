# iOS arm64 模拟器 Release 验收

2026-12-05，标准 Flutter 工程的模拟器 Release 端到端验收通过。基线 Flutter 3.44.9，使用已发布 dm SDK 的 Dart 3.14.2 和模拟器 runtime；未重新构建或修改 dm，未新增 Engine 源码补丁，未下载材料。

## 标准工程端到端

验收使用 `flutter create --offline --no-pub --platforms=ios` 的原始计数器项目，保持 lib/main.dart 不变。清空应用、Pub 和编译缓存后，从 SDK 封存物料预置隔离 Pub cache，在外部网络禁用的沙箱中完成：

1. `flutter pub get --offline`。
2. `flutter build ios --release --simulator --no-pub`。
3. `flutter run --release --no-pub --no-resident -d <UDID>`，由 Flutter Tools 构建、安装和启动。
4. XCTest UI 自动化实际点击 Increment，验证 0→1、后台恢复保持 1、终止进程重启回到 0；1 项测试、0 失败。

运行环境：Xcode 27.2、iOS 27.0 / iPhone 18 Pro arm64 模拟器。Runner、App.framework 和 Flutter.framework 均核验为 arm64 / IOSSIMULATOR；Release 包无 kernel_blob.bin，签名校验通过。普通构建产物与 XCTest 实际运行的产物分别核验，Engine 的所有文件数据节哈希均与已验证的模拟器 Engine 一致。

测试只临时把生成工程的 RunnerTests 转成 UI-test target，并设置测试 scheme 为 Release；结束恢复工程、scheme 和测试源文件。应用 Dart 代码不改动。测试结束卸载应用及测试 runner，保留用户已启动的模拟器。

已有 Engine/Tools 产物时复验：

```sh
./build.sh sdk
./build.sh acceptance --target ios-simulator
python3 -B tools/verify_ios_device.py --device <已启动的arm64模拟器UDID>
```

首次构建所需 Engine：`./build.sh engine --target all`，或单独 `--target ios-simulator`。configure/engine 的 all 现在包含 Android、iOS 真机和 iOS 模拟器；frontend 的 all 仍覆盖原有 Android/iOS 真机，模拟器前端/AOT 由本验收覆盖。SDK 打包必须同时存在三个移动目标的已核验产物。

证据位于 `build/tests/ios-simulator-end-to-end/`：result.json 记录冷构建；device-result.json、ui-summary.json 和 ui-tests.xcresult 记录设备执行；counter-before/after/resumed/restarted.png 为实际 UI 截图；build.log、flutter-run.log、ui-tests.log 和 application.log 保留详细输出。汇总分别为 `build/metadata/ios-simulator-build-acceptance.json`、`ios-simulator-end-to-end.json`。验收结束删除临时 DerivedData、模块缓存和测试 runner 构建物，保留 Runner.app、日志及结果。

## Flutter Tools 补丁

按 manifest 顺序保存，均不要求重建 native Engine，原始源码归档不变：

- **0024-ios-arm64-simulator-release-tools.patch**：开启 Release arm64 模拟器 build/run，底层 AOT 生成传入 Dart 已有的 `--macho-platform-simulated`；只在模拟器使用此参数。默认 arm64，不支持 Debug/Profile/x64，不提供 hot reload/restart。缓存要求模拟器切片，SDK 的 XCFramework 合并真机和模拟器切片，并逐切片校验。
- **0025-offline-swiftpm-manifest-sandbox.patch**：DM_OFFLINE 构建只关闭 SwiftPM manifest 的内层沙箱，保留最外层禁网。禁止自动 package resolution 更新、使用项目内 DerivedData；不更改用户全局 Xcode defaults，也不关闭 SwiftPM。
- **0026-ios-simulator-sdk-deployment-target.patch**：读取当前模拟器 SDKSettings.json 的 MinimumDeploymentTarget，将低于该值的构建目标提高；保留更高的工程设置和真机构建设置。本机 Xcode 27.2 要求至少 15.0，原模板为 13.0。只通过 xcodebuild 参数适配，不改应用模板最低版本。

构建沙箱允许 Gradle loopback 与 XCTest 本机 Unix socket 通信，外部 TCP/UDP 出站仍禁止。真实 socket 回归覆盖允许与拒绝边界。

验证：Tools Kernel 编译、138 项 Tools 单元回归、21 项 Python 回归；0024–0026 在独立目录依次重放并校验每个输入/输出哈希，workspace 幂等；5 组缓存检查及模拟器 Debug/Profile/x64 的真实 CLI 拒绝检查通过。输入归档和补丁共 79 项身份检查通过。

## Engine 与 dm 集成

Flutter 3.44.9 原 GN 支持 `--target-os ios --simulator --simulator-cpu arm64 --runtime-mode release`。本次原生构建共 4216 个任务，离线完成；产物保留在 `build/artifacts/fm_ios_simulator_release_arm64/`，Engine SHA256 为 `5b995b930f667aff241c232d7fe175f269c73b6cb8f13adc5352936309fde5a2`。Ninja 对象在产物检查后已删除。

复用 `dm-offline/dist/2026-12-04_18-09-26-322/dart-sdk` 中的 `runtimes/ios-simulator-arm64/release/libdm_runtime.a`，按 package/sdk 哈希验证和检查 libc++ `__fl` ABI。集成 gen_snapshot 入口为 `dm run gen_snapshot --target=ios-simulator-arm64 --runtime-mode=release`。原 Dart 源码 VM 和重复 C++ 实现从目标链接图排除，三个关键 VM API 各定义一次。

真机与模拟器即使同为 arm64 也使用各自 runtime 和平台标记。模拟器独立 XCFramework 仅含 ios-arm64-simulator / variant=simulator，SDK 缓存同时打包真机和模拟器切片。

此前最小 dart:ui 探针仍可用 `python3 -B tools/verify_ios_simulator_engine.py --device <UDID>` 复验，记录位于 `build/tests/ios-simulator-release/`，覆盖 Dart 3.14.2 AOT、断言关闭、绿色画面与原生通道往返。标准工程端到端是本次新增的完整验证路径。

## 验收边界

已通过标准模板的 iOS 模拟器 Release 和此前 Android arm64 Release APK/AAB/模拟器验收。iOS 真机 Runner 打包、签名、运行及完整 native 空缓存禁网重建仍待验证；不能将模拟器结果认定为第一阶段全部完成。第三方插件、任意业务项目、Debug/Profile、其他架构与热重载未包含在本次范围内。
