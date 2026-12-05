# 定制 Dart 与 Flutter 的单 VM 集成

状态：已按用户 review 结果应用 Flutter 侧快照 API 迁移，直接复用已发布 dm SDK；libc++ ABI 已回写 dm 离线构建。2026-12-04 已采用最新八组验收通过的 dm dist，旧前端覆盖问题已解决；[REVIEW-003](REVIEW-003.md) 的 Tools 源码兼容已批准并回移，Kernel 编译与 31 项专项/上游回归通过；完整 SDK 的本地缓存、依赖求解与打包仍待完成。Android Release JAR 和 iOS 真机 Release Framework/XCFramework 的 Engine 构建与前端验收分别记录，不能代替完整 SDK 和设备验证。

## 替换边界

FM 以 dm 锁定的 Dart 3.14.2 替换官方 Flutter 3.44.9 的 Dart 3.12.2。目标为 Android arm64-v8a 与 iOS 真机 arm64，仅 Release。Flutter 独有依赖采用已导入参考固定版本；Dart 和共享依赖只用 dm 的版本和单份归档，全过程不联网，普通构建不读取参考工程。

目标 Engine 链接 dm-offline/dist 已发布 SDK 中对应 Release 的 libdm_runtime.a，移除原 Dart 源码 VM 依赖。每个 App 进程只允许一份 VM 实现和一套进程级 VM 生命周期；FlutterEngine/isolate 共享这一实现。禁止并列加入原 VM、通过隐藏符号容纳第二 VM或回退旧 Dart。

dm 静态库已有所需 VM 对象；归档包含独立宿主对象并不意味着它们会自动初始化 VM。FM 保留 Flutter 的 Dart_Initialize / isolate group / Dart_Cleanup 路径，不接入 dm session 的初始化和 root isolate 宿主路径。当前没有修改、拆分或重新编译 dm runtime，也没有往 Flutter 加入 dm_session API。

GN 只引用选定归档尚不足以证明最终链接正确。必须在真正链接后检查归档成员抽取、link map、可见及隐藏 VM 符号、配置、快照身份和设备生命周期。现阶段不能宣称已有 runtime 已完成直接替换验收。

## 成品 SDK 与主机工具

`tools/dm_inputs.py` 从相邻 dm-offline/dist 按发布目录顺序选择最新可用 SDK：验证 Dart revision、package verification、bin/dm、bin/dart、API 头、SDK 元数据、两端 Release runtime 和目标集成 CLI 元数据。配置不比较与本次消费无关的维护脚本路径，不触发 dm 构建。缺失或不匹配就报错；不使用 bootstrap 种子替代成品。

Flutter 的 tools/sdks/dart-sdk 自举路径指向该成品。构建 Flutter 自己的 platform 编译工具不等于重新构建 dm SDK。编译器 package map 根据 dm 的 vendor 元数据选择 vm/front_end/frontend_server 的 50 个传递依赖，使用恢复的锁定源码，不求解整个 Dart 开发 workspace 的 Pub 依赖，也不借用全局缓存。

目标 gen_snapshot 使用：

```sh
dm run gen_snapshot --target=android-arm64 --runtime-mode=release <原始参数>
dm run gen_snapshot --target=ios-arm64 --runtime-mode=release <原始参数>
```

不能使用不解析目标选择器的默认 `dm gen_snapshot`，也不另建独立平台 gen_snapshot。包装脚本保留官方 universal/gen_snapshot 等构建产物路径。最终 SDK 打包还需将提供者和包装路径整理成可移动布局，不能把当前 workspace 绝对路径作为交付方案。

dm 的原生 CLI 在启动 host VM 前选择目标后端，已实际生成 Android ELF 和 iOS Mach-O AOT。现有 dm 可执行文件包含集成后端；不能据此宣称主机二进制严格实现数量已核验。目标 Engine 的单 VM 证明和主机工具分派事实分别记录，禁止夸大证据。

## API 与构建补丁

[REVIEW-001](REVIEW-001.md) 已获用户批准。Dart 上游删除 VM isolate 后，原 VM snapshot 初始化字段及旧 gen_snapshot 输出接口失效。Flutter 上游 0d806c9be54b1d4d917cdd13e933ed3fcc917b89 已有迁移，FM 采用 Android/iOS 及共享路径最小范围。

| 补丁 | 用途 |
| --- | --- |
| 0001 | Dart 与共享依赖版本和路径统一到 dm |
| 0002–0004 | 固定 HarfBuzz、Python 和声明的 Apple 工具链 |
| 0005 | 已批准的初始化、快照符号/输出及 ELF API 迁移 |
| 0006 | 使用现成 dm runtime 与集成快照 CLI，替换目标源码 VM |
| 0007 | 保留官方快照工具产物路径，复制包装器而非 lipo 独立工具 |
| 0008–0009 | 主机/打包使用已发布 SDK，适配新版 copy_tree 构建模板 |
| 0010 | 保留已发布前端服务入口的 canonical 路径身份 |
| 0011 | 目标 Engine 仅使用 dm 归档内的 libc++/libc++abi，移除默认重复对象 |
| 0012 | BoringSSL 仅由 dm runtime 提供，保留 Engine 公共头配置 |
| 0013 | 显式链接固定 Android NDK 的 arm64 libunwind |
| 0014 | Python 移除 pipes 后，Java 构建错误格式化改用等价 shlex.quote |
| 0015 | 回移新版 NetworkInterface 的 InterfaceAddress 返回类型 |
| 0016 | 回移 DevTools FileSystemExtension.devToolsDir 入口 |
| 0017 | 回移 Flutter 自有 Native Assets 清单和路径类型，保留 3.44.9 hooks 调度与架构枚举 |

补丁顺序、基线、来源及输入/输出 SHA256 均记录于 required/patches/manifest.json；原归档不改写，dm 正式补丁仍由 dm 的 manifest 管理。目标使用 dart_use_compressed_pointers=false，以匹配现成 dm runtime 和 gen_snapshot 的 ABI。

后续如需新增实际源码、编译语义或工具行为变更，仍先给出错误、原因、影响范围和方案，等待用户 review。版本、路径及不改变语义的构建脚本调整可以直接改并保存 patch。此次批准不能扩展为任意源码修复授权。

## libc++ 提供者与 ABI

旧发布 SDK 的 Android/iOS libdm_runtime.a 各包含 70 个 libc++/libc++abi 对象。Flutter 默认再次加入实现导致重复符号；0011 保留 dm 归档作为唯一 bundled C++ 提供者。旧 dm 配置使用 _d，Flutter 使用 __fl，首轮链接因此还暴露命名空间不兼容。

用户随后明确选择统一采用 Flutter 的 __fl。逐项比较两份 __config_site，除 namespace、注释及空行外配置相同，ABI_VERSION 均为 1。原先让 Flutter 改用 _d 的临时 0012-dm-cxx-abi-config-path.patch 已撤除，Flutter 恢复原配置。dm 新增正式 0007-flutter-libcxx-abi-namespace.patch，只将 bundled libc++ namespace 改为 __fl；应用到正常离线原生构建，也校验 reuse-native 的配置一致性。

新 SDK 的 bundled_cxx_abi 记录 namespace/version/config SHA256。FM 拒绝缺失或不为 __fl/v1 的旧成品；仍只消费已验证 dist SDK，不自动重建 dm。本次单独执行 dm 离线构建是用户选择 ABI 变更所必需的新产品生成，不是 FM 构建过程的隐式依赖。历史 _d 编译探针只证明旧配置，不能用于新配置验收；本次原生全量重建、SDK 生成及默认八组验收全部通过，新成品为 dm-offline/dist/2026-12-03_21-59-27-991/dart-sdk。Android/iOS/OHOS Release 发布 runtime 已验证含 std::__fl 定义且无 std::_d 定义。FM 三组 GN 已重新生成，Android/iOS Release Engine 动态库均成功链接。系统 libc++ 不按 bundled 配置改名。

Android 链接还暴露同版 BoringSSL 实现重复：Engine source_set 对象与 dm runtime 内的对象并存。新增 0012-single-boringssl-provider.patch，只在消费 dm runtime 的目标工具链保留公共头配置并移除重复实现及汇编依赖；实现由同一个 dm 归档提供，主机工具继续原流程。该调整只涉及 GN 构建文件，不修改 BoringSSL 源码或 dm 成品。

Android 的 dm libc++abi 还需要 NDK 的 libunwind，原 Flutter 无异常 libc++abi 路径不自动加入该依赖。0013-dm-android-unwind-link.patch 在 runtime link config 中加入 unwind，与 dm 独立程序现有链接参数保持一致，不改变 C++ 异常语义或 runtime 源码。

## 前端与 SDK 产品要求

Flutter 保留 dart:ui、native resolver、窗口/消息服务、root/background isolate、FlutterEngine 生命周期和事件调度。dm 独立程序的 gen_kernel/默认 platform 不能取代 Flutter patched platform；需要单独验证 FlutterTarget、flutter_frontend_server 与新版 frontend_server 的接口及 Tools 启动协议。

[REVIEW-002](REVIEW-002.md) 记录了原先的阻塞：集成 frontend 在调用者参数后强制加入独立 VM platform，覆盖 Flutter platform 并导致缺失 dart:ui 的编译崩溃。用户后来授权的 dm R01 已修复此行为，2026-12-04 的发布 SDK 已包含修复，FM 最小 dart:ui 编译复验通过。ABI 重建与此修复是不同任务；旧 dist 未就地改写。

dm SDK 的 frontend_server_aot.dart.snapshot 等标准路径是分派脚本，不因同名就视为原版 Flutter 快照。SDK 布局、缓存校验与 precompile 对接仍需逐处验证。App AOT 只打包 Flutter 所需应用产物，不能使用附带独立 dm runtime/C main 的业务 c-archive。

Android 保留官方 `flutter build apk/appbundle --release --target-platform android-arm64`；不传 target-platform 的官方默认仍包含其他架构。iOS 保留 `flutter build ios --release` 真机入口。Simulator、Debug/Profile 和其他平台产品不在范围内，但保留构建图实际需要的主机工具。

## 当前证据与剩余验收

已通过：FM/dm 物料与补丁校验、三组 GN 配置、两端各四个 VM API 对象编译、Android Flutter platform Kernel、集成 Android/iOS AOT CLI。目标 Engine GN 图仅含相应 dm runtime 归档，无目标源码 VM；关键 API 在输入归档各定义一次。本次另外完成 Android/iOS Release 动态库最终链接，三个关键 VM API 在各最终二进制中各定义一次；完整单 VM 生命周期与设备运行仍需验收。

移动端 Engine 已由 `./build.sh engine --target all` 构建，Android JAR、iOS 真机 Framework/XCFramework、平台 Kernel 和目标快照工具包装器保存于 `build/artifacts/fm_*_release_arm64/`，manifest 记录文件身份；构建成功后自动移除对应 Ninja 输出，后续仍保留源码/工具 workspace。JAR 原生库与最终二进制哈希一致；XCFramework 仅包含 ios-arm64。包装器依赖当前 dm 成品路径，尚不是可移动 SDK。

2026-12-04 已切换至通过八组验收的 dm dist `2026-12-04_18-09-26-322/dart-sdk`。此前 frontend platform 覆盖问题已修复并通过最小 dart:ui 编译；Flutter Tools 的三类新依赖 API 编译错误已按上游逐项回移并验证，见 [REVIEW-003](REVIEW-003.md)；保留后续新问题先 review 的约定。

还需完整 SDK 和所需宿主工具编译打包、Tools 接口适配、离线 Pub/Gradle/App 物料闭包、单 VM 生命周期、Android APK/AAB 与 iOS 真机签名运行，以及清空 build/caches、参考目录不可访问、禁网条件下的重建验收。

第一阶段通过后，再按 [FEATURES](FEATURES.md) 选择并逐项迁移热更新、字节码、Native Channel、内嵌文件、静态 Engine 等功能；不整包应用旧融合 patch。dm 的 Kernel pipeline、常量混淆和 C API 也不是共享 Dart 后自动接入的 Flutter 功能。
