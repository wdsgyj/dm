# 来源与版本基线

固定版本与来源说明保存在 `dm-offline/required/metadata/upstream.json`；完整构建使用的提交、来源URL、归档路径和SHA256保存在同工程 `required/sources.lock.json`。工程只依赖自身源码与宿主平台工具链，不需要外部源码检出。

当前Dart3.14.2，revision `00891b1a251ec6b56a9819c6e2fedad7a9de5372`；Binaryen133，revision `1c0c9f3836e858e01c4f94ac2e5a936d16a6ba1d`。另有29份DEPS依赖，共30份依赖源码归档。Dart SDK真实Git身份独立归档，供上游构建生成版本/快照身份。

3.14.2 相比 3.14.1 修改了版本、CHANGELOG、macOS 子进程路径解析及其 Dart API 注释，并新增上游回归测试，共 5 个文件。DEPS、编译器包、VM 快照格式相关源码和现有 patch 的 12 个目标文件均未变化；六份 Dart patch 的内容及输入/输出哈希保持不变，只更新组件基线提交。121 个依赖包的原始 vendor 索引和第三方依赖锁继续适用。升级时已从新源码重建 runtime 与原生命令，记录在 `build/metadata/distributions/2026-12-02_12-44-09-792/source-build.json`（相对 `dm-offline/`）；后续续建可复用同一新源码锁下的校验产物，不能使用旧版本缓存代替升级验证。最新发布与复用范围见 [当前上下文](CONTEXT.md#最新发布与验证范围)。

`test/verify_process_paths.dart` 在 JIT、Release AOT、Profile AOT 中分别检查 18 项子进程路径行为。当前宿主为 macOS 27.2.1；这些回归验证不能代替上游问题所涉及的 macOS 26 之前系统上的验证。移动平台另外通过 Android ARM64 与 iOS ARM64 模拟器的双档应用运行测试；iOS 真机未在线，OHOS 默认验收为交叉构建及链接，不代表本次升级已做真机运行验证。

Dart SDK受控源码未原地修改。Binaryen仅有一份成功退出改返回的patch，集中在patches/；基线、hunk、patch和输入/输出哈希严格校验，应用到构建副本。独立桥接、GN扩展、符号隔离、私有API适配升级清单见patches/README.md。

121个Dart依赖包的lib/bin及所需资源从锁定源码归档还原到build/vendor/；metadata/vendor.json将每包映射到原始归档及内部路径。pubspec被整理为离线元数据，根工程使用path overrides。test/source_integrity.py校验原始归档的逐文件哈希和包索引，再通过required/patches的正式补丁生成适配副本。归档和vendor不含本项目测试结果。

Flutter对应Dart版本、FFIgen/JNIgen的来源元数据只作参考，未加入当前构建；不保留这些参考仓库检出。当前AOT流程无Flutter依赖，字节码后置。更新版本需审查上游私有API/GN接口和patch，完整源码构建并重新执行test/中的校验，再更新bootstrap输入与种子。

开发服务新增离线依赖使用同一 SDK/DEPS 的 dds、dap_adapters、dap、dds_service_extensions、dtd_impl、browser_launcher、extension_discovery、shelf_proxy、sse、process、stream_transform、lints。DevTools 的 devtools_shared 和完整 Web 资源取自 SDK DEPS 锁定的 CIPD revision `85f945ac99379d64d4df6f67d9b011e4cc418e7e`（界面 2.61.0），选取原始文件后确定性重打包，sources.lock 记录下载归档和选取归档的 SHA256。dart_mcp_server 固定为 Pub 1.2.2，dart_mcp 固定为 0.5.2，原始 Pub 归档和校验值均保存在 required/sources 与 sources.lock 中。所有新增包和静态资源都纳入 vendor 文件哈希索引。

OHOS 支持新增 `dart-runtime` 补丁组件，与 Dart 工具补丁分开，基线仍是同一 Dart SDK 提交。
`0005-ohos-linux-arm64-toolchain.patch` 只修改三个 GN 文件，配置 macOS 宿主/Linux ARM64 生成后端和 OHOS sysroot/PIC/musl libc++；
VM 的 C++ 执行逻辑与依赖源码不新增补丁。OHOS Native SDK 使用宿主安装版本，不加入 required 源码或工具归档。
