# REVIEW-003：Flutter Tools 与 dm 固定依赖的兼容回移

状态：2026-12-04 用户批准“按兼容改动逐项回移”；已保存并应用 0015–0017，Tools Kernel 编译及 31 项 Dart 回归通过。dm 成品和 runtime 未修改，完整 SDK 尚未完成。

## 基线与原始问题

- Flutter：3.44.9，revision `6b182d2c7585eba26d4edce0f97630effd256c33`。
- dm：`dm-offline/dist/2026-12-04_18-09-26-322/dart-sdk`，Dart 3.14.2；八组默认发布验收通过。
- dm 主程序 SHA256：`352e4edeb1bf459b41ca5ccd71d2a9e9d3b1b2d63ae2313d0a3dac03759a9310`。
- 未适配的 Flutter Tools 原先有 99 条编译错误，归为网络接口类型、Native Assets 类型/常量集合、DevTools 路径入口三类。
- 用户先要求遇到实际源码问题停下来 review，随后明确批准按新版 Flutter 的对应兼容改动逐项回移。本授权覆盖下面三类适配，后续新源码/行为问题仍需 review。

## 已落地补丁

| 补丁 | 上游依据 | 回移范围 |
| --- | --- | --- |
| 0015-tools-network-interface-address.patch | [#186131](https://github.com/flutter/flutter/pull/186131)，`625275cfae17b27c9049b0740a9ef67d626b3b1c` | 只回移 dart:io 导入及 `NetworkInterface.addresses` 的 `List<io.InterfaceAddress>` 签名，不包含整个 Dart roll |
| 0016-tools-devtools-directory.patch | [#190360](https://github.com/flutter/flutter/pull/190360)，`24debf8bbfc44134b71dca9739abda02e5e73b93` | 使用 `devtools.FileSystemExtension.devToolsDir` 静态 getter |
| 0017-tools-native-assets-manifest.patch | [#192800](https://github.com/flutter/flutter/pull/192800)，`c4d32e497dda8d49eca70900166223359c2a1807` | Flutter 自有清单/路径类型、OS/Architecture 目标信息、平台库安装和相关上游测试 |

Native Assets 额外按 [#191163](https://github.com/flutter/flutter/pull/191163)（`e003841b2d6c6e740f51e5a6ba6402acb1a5ff78`）删除没有调用方的 `OSArchitectures` 扩展与 `_osTargets` 表，解决新版 Architecture 值相等引发的 const 集合错误；该提交的其他清理不回移。

每份补丁均在 `required/patches/manifest.json` 记录顺序、上游来源、授权范围和逐文件前后 SHA256。新增文件的 before SHA256 为 null，补丁应用器验证文件原先不存在；重复应用只接受完整已验证的补丁边界，拒绝未知修改及符号链接目标。

## Native Assets 的适配边界

最初讨论过引用 `dartdev/src` 内部类型的桥接方案。核对上游后改为采用 Flutter 自有的 `NativeAssetsManifest`、`NativeAssetPath`、`FlutterCodeAssetTargetLocation`，不引入这项内部 API 依赖，也不保留旧 hooks_runner/code_assets 副本。

原版 3.44.9 的 `AndroidArch`、`DarwinArch` 枚举和合并执行 build/link hooks 的流程保持原样；上游已拆分的 hook 调度、新的 CpuArch 重构以及其他框架功能没有回移。冲突按上游提交的前后版本三方合并，再检查最终差异，不整份替换新版 Tools 文件。

清单仍为 Engine 所需的 `format-version: [1, 0, 0]` 和 `native-assets` 结构。Android arm64 将捆绑库复制到 `jniLibs/lib/arm64-v8a/`，运行时按库名定位。Apple 清单区分 framework 的打包路径与 `@rpath` 运行时 install name；同时补入上游清单逻辑需要的 `frameworkInstallName` 小型辅助函数，其值与 3.44.9 已有 install_name_tool 规则一致。add-to-app 的清单读取同步适配路径类型及 `@rpath/` 前缀。

Hooks 缓存按新版上游改存 `os`、`arch` 字段，读写同步修改并验证往返。平台辅助文件属于 Tools 的静态导入图，因此一起适配；这不增加 macOS、模拟器、Debug 或 Profile 产品。

dm 固定 hooks_runner 2.0.0-wip、code_assets 2.1.0、devtools_shared 14.0.1。新版 stable 的依赖版本并不完全相同，因此最终以当前 dm 物料下的实际编译与测试为准。

## 验证与离线约束

`./build.sh tools` 在禁网沙箱中完成：

- 校验 FM/dm 离线输入，按精确哈希应用补丁。
- 使用本地 22 个 Flutter 独有包、已有 archive 源码及 77 个 dm 固定包，编译完整 Tools Kernel；退出 0，无 Error 诊断。
- 测试额外使用同一份 dm 源码中的 test、node_preamble，不增加归档，不读取参考工程或用户 Pub 缓存。
- 运行 FM 专项 8 项、上游清单 3 项、Apple 共享路径 12 项、原版 I/O 8 项，共 31 项通过。覆盖网络地址/子网信息、偏好路径/持久化、Android arm64 文件内容及 JNI 路径、iOS framework 名冲突与 @rpath、四种加载方式、清单及新 hooks 缓存的往返。

另有 5 项补丁应用器回归通过，覆盖新增文件、重复应用、中间边界续接、未知修改、符号链接和补丁校验失败；从 Git 读取干净 3.44.9 对应文件后重新应用三份回移补丁并重复应用也通过。

证据：

- `build/tests/flutter-tools/result.json`、`compile.log`、`flutter_tools.dill`
- `build/tests/flutter-tools/compatibility-result.json`、`compatibility-tests.log`
- `build/tests/flutter-tools/fresh-backport-result.json`
- `build/metadata/review-003-verification.json`

没有重新构建或修改 dm dist，没有重建已经通过的移动端 Engine。本轮没有更改 Engine/VM 源码、ABI 或每进程单 VM 约束。

## 后续 SDK 集成

额外直接启动 Kernel 的 `--help` 探针先后发现缺失 cache 目录和 engine.stamp；使用原版本地 update_engine_version 脚本后，仍缺 `bin/cache/engine_stamp.json`。原版 Tools 尝试获取该信息，被禁网沙箱拦截，没有下载。记录在 `entrypoint-result.json`、`entrypoint.log`。

这是尚未完成的 SDK 缓存/打包工作，不是新的 Dart 编译错误。后续应从本地 Engine 构建身份生成真实元数据并整理缓存，不伪造官方产物身份、下载原版 Engine 或回退旧 Dart。

本轮显式 package_config 用于验证源码兼容性；原版精确 Pub 约束及离线依赖求解尚未完成。标准 Android Release APK/AAB、iOS 真机 Release App、设备运行、可移动 SDK 以及清缓存完整离线重建仍需后续验收。
