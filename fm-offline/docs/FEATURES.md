# 原 Flutter 定制能力与迁移选择

状态：2026-12-03 的来源审阅。用户已确定分两阶段：先以官方原版 Flutter 3.44.9 接入 dm 定制 Dart，完成 Android/iOS Release 基础 SDK；通过验收后再选定并移植其他定制功能。下表的建议不是已经执行的移植或裁剪；第二阶段暂缓的功能不代表永久放弃。

来源是材料清单中锁定的 legacy-flutter-offline-build：融合 Flutter 补丁包含 1693 个外层文件段，其内嵌 Dart 补丁涉及 120 个文件。这里按产品能力归为 30 组，不把文件数或历史回移数当成功能数/验收通过数。

## 功能清单

| ID | 功能或交付能力 | 实现层与主要来源入口 | 迁移关系与建议 |
| --- | --- | --- | --- |
| F01 | 自建 Flutter SDK、缓存身份、源码与产物校验，缺 Engine 不回退官方下载 | 原 builder；dev/codeffect_sdk 的 build/package/verify 与 Tools artifact cache | 基础必需；重写为 dm 权威 Dart + 单 VM + Android/iOS Release 契约 |
| F02 | standard/dynamic Engine 独立产物、显式选择和严格匹配 | dev/codeffect_sdk/engine.go；Tools engine mode；GN dart_dynamic_modules | 待选；不把旧工程默认 dynamic 当作新需求。动态模块语义与 framework 动态链接不是同一个开关 |
| F03 | Release 体积优化、AOT/原生 strip 与可追溯调试信息 | Engine GN、SDK package；原 README 的优化策略 | 保留 Release 所需的正确优化和匹配符号；具体优化参数需新版 Dart/Flutter 回归，不沿用旧 Debug 规则 |
| F04 | 组合 flavor 与按平台、模式、Engine 模式选择资源，图片整组覆盖与冲突诊断 | Tools codeffect_flavor/asset 管线；FLAVOR_ASSETS.zh-CN.md | 可相对独立移植，主要在构建期；不依赖字节码 VM。可作为低耦合候选 |
| F05 | flavorSet、hasFlavor/hasAnyFlavor/hasAllFlavors 业务查询 | packages/codeffect_ext/lib/flavor.dart，基于官方 appFlavor | 可独立保留或由 App 实现；不是新增 VM 能力 |
| F06 | 内嵌文件收集、条件选择、JSON/YAML/TOML 合并、加密入宿主、Dart/Kotlin/Swift 读取 | Tools codeffect_embedded、Android 生成器/JNI、Apple ObjC 提供者；EMBEDDED_FILES.zh-CN.md | 可与代码热更新分开选择，但涉及 Tools、原生构建及读端；不是不可提取的秘密存储 |
| F07 | C/C++ Native Channel ABI、Method/Basic/Event Channel、Codec、注册/注销和生命周期 | engine/src/flutter/codeffect/public、runtime、bridge；各平台 FlutterEngine.registerNativeModule | 独立候选；不是 dm 的 C ABI。原记录 Android/iOS 主要为编译验证，不能当成已完成新 SDK 移动运行验收 |
| F08 | Engine 内置 ping/traceroute，IPv4/IPv6、流式事件和取消 | engine codeffect/net；codeffect_ext/net.dart | 可放弃或替换为插件；原实现依赖 F07 的桥接及移动网络/权限验证 |
| F09 | SDK 内的 codeffect_ext 扩展包与 sdk:flutter 解析 | packages/codeffect_ext；Pub/Tools SDK package 支持 | 由实际选择的 flavor/net/patch/capability/embedded API 决定最小导出；只复制 Dart 包不会获得 native 能力 |
| F10 | d：Android SO 代码及资源 Patch，apkd/appbundled，拒绝字节码与能力包 | Tools d coordinator、Android 启动信任、双 SO hook、Engine package strategy | 高耦合、待选；不需要 a/x 的字节码 keep，但依赖 F16/F17/F18 和 Android 早期启动验证 |
| F11 | x：固定部分 AOT、默认业务字节码，apkx/appbundlex/ipax | Tools bytecode_app/启动投影；Dart dart2bytecode、VM；Engine 入口 | 高成本、待选；依赖 F13/F14/F16/F18，必须重基到 dm 的 Dart，而不是把旧 VM 一起带入 |
| F12 | a：默认业务 AOT、保留可更新入口，apka/appbundlea/ipaa | 与 x 共用入口/权限/keep；retain_default_bodies 与 startup wrapper | 依赖 F11 的共用基础和 F14；不能只改 App 构建命令即获得支持 |
| F13 | 全 SDK public API keep、五类权限、语义依赖闭包、有限自动修复、实际宿主 AOT 引用校验和原因报告 | Tools keep/host-reference；Dart compiler_extensions 与最终 AOT 索引 | 主要服务 a/x/动态能力；无相应功能时可不移植。普通 Release AOT 不自动需要该体系 |
| F14 | Dart 前端/VM 的动态分派、TFA、record 与混淆、startup 和资源策略定制 | 内嵌 dart-custom-sdk.patch，CFX-COMP-001～005 等登记 | 必须按所选语义拆解并检查 3.14.2 是否已有实现；所需通用变更归 dm 权威维护体系 |
| F15 | 独立动态能力包：安装、创建实例、run/release 与 SDK API 引用 | Tools build capability；codeffect_ext/capability.dart；Dart bytecode 与 Engine | 依赖 a/x 的冻结接口、权限和运行时；d 明确不支持。若不需要动态扩展可整组不选 |
| F16 | 统一 flutter build patch、宿主契约、代码差异、Ed25519 签名及原宿主公钥绑定 | Tools patch 构建；Engine 原生包解析/存储；DYNAMIC_DELIVERY.zh-CN.md | 由 d/a/x 自动选择 SO 或字节码格式，当前契约绑定特殊宿主；不作为普通构建默认行为迁入 |
| F17 | 纯资源或代码+资源 Patch、资源基线/差分/安装事务 | Tools 资源差分与包构建；Engine 资源事务 | 概念上可独立于字节码，但旧实现依赖 F16 的特殊宿主契约；若只需资源更新须另定最小契约 |
| F18 | Patch 冷启动激活、候选崩溃隔离/回退、失败冻结、CallbackHandle/后台 isolate 与公钥稳定 | Engine startup/patch store、Dart 启动适配及设备驱动 | 是所选更新路线的正确性要求，不应在保留热更新时单独省略；业务异常不等同回退条件 |
| F19 | iOS 静态 Engine、Flutter 插件静态适配与符号保留 | iOS static engine 构建、Tools bin/static_engine、CocoaPods 脚本 | 独立待选；与单 VM 不矛盾，也与 standard/dynamic 模块配置不同。需要真实链接和正式签名验证 |
| F20 | 平台边界与模板：iOS 最低版本、Pods/SPM 策略及工程生成 | Tools 模板、pubspec Flutter config、Xcode/CocoaPods helpers | 适配 Android/iOS Release 必需部分；原默认 SPM=false、iOS 15.0 不视为用户新要求，版本政策待确定 |
| F21 | Watch/Widget 等非 Flutter target 隔离、按插件选择静态链接、转换清单 | Apple host phase、static_engine pods/configure；CFX-FIX-005/006 | 保留相关 Apple 集成时必须连同边界修复移植，不能把 Flutter 链接设置传播到附属 target |
| F22 | Add-to-app：AAR、iOS XCFramework、内嵌文件提供者和最终原生宿主身份 | Tools aar/ios-framework、CodeffectEmbeddedFiles.xcframework、宿主贡献者 | 普通 App 为当前主要验收入口，附加导出验收范围待定；本阶段 iOS 目标为真机 arm64，Simulator slice 不在当前范围 |
| F23 | 内容指纹续建、冻结产物交接、失败保留旧成功产物、中断恢复与空间保护 | 外层 builder 工作区/产物事务；Tools build sessions | 建议保留机制并改写新边界；不能照搬包含旧平台/模式/引擎数量的缓存身份 |
| F24 | SDK/Engine/Dart 编译器身份、UUID/build ID、全平台符号及源码追踪 | SDK/Engine manifests、符号清单、strip 前归档 | 对 Release 诊断和单 VM/快照一致性很重要；裁剪成实际交付目标。原格式不等于 dm 的 .dmsym 已自动接入 |
| F25 | Android Maven 发布、符号上传/恢复、内容比对和拒绝覆盖 | SDK publisher、Maven/符号 manifests | 发布渠道待选；不能迁入旧固定代理、私人仓库地址或凭据；构建不自动发布 |
| F26 | 212 条历史上游修复登记：Framework、Tools、Android/Apple、渲染/依赖等 | MERGED_UPSTREAM_PATCHES.zh-CN.md 逐项 PR/SHA；融合补丁 | 需按实际目标和新基线逐条去重审查；212 是历史登记数，不是 212 个必须移植且已验证的有效补丁 |
| F27 | 功能/设备矩阵、签名、负例、来源绑定和 pending 审计 | builder/current_sdk_acceptance.py、testing、源码 dev/codeffect_sdk/testing | 按选定功能重建 Android/iOS Release 验收；旧三平台/三模式计数和历史通过记录不能直接复用 |
| F28 | 在线维护：Flutter/BoringSSL 更新检查、下载工具与同版本候选迁移 | SDK updates/support/download 与 MAINTENANCE.zh-CN.md | 与常规离线构建分开；版本由 dm/目标锁决定，不自动跟最新，不保留原 lock 中的本地代理 |
| F29 | 产品 Debug/Profile、服务协议、热重载/重启及相应验收 | 原多模式 Engine/Tools/测试矩阵 | 用户已排除产品 Debug/Profile；不能据此误删主机编译工具，或把主机的 frontend/JIT 与 App 模式混为一谈 |
| F30 | macOS App 与其他平台产品、预览/内部 Web 相关交付 | 原 macOS family、widget preview、DevTools/内部 Web 路径 | 用户已限定 Android/iOS；其他产品不移植。主机 macOS 以及确有依赖的通用源码/工具仍按闭包处理 |

## 依赖关系决定移植成本

| 选择 | 必须一起考虑的部分 | 主要验证风险 |
| --- | --- | --- |
| 普通 Android/iOS Release | 满足 F01、Release 对应 F03/F20/F23/F24/F27 的必要能力，按新版需求实现；F26 只纳入已证明必要的兼容修复 | 新 Dart 与 Flutter embedder/前端/包依赖兼容、单 VM 与 Android/iOS 真机所选目标运行 |
| flavor/配置内嵌 | F04/F05；F06 复用资源条件解析并涉及原生读端 | 资源 key/图片覆盖、插件依赖合并、原生 target 和构建缓存 |
| Native Channel/网络 | F07；网络再加 F08/F09 的必要部分 | 线程、生命周期、取消、多 Engine 与移动权限；不等于直接复用 dm C API |
| Android SO 更新 | F10/F16/F17/F18，F06 的早期信任输入或等价机制 | Engine 前验签、候选加载/回退、原 APK 信任根；候选 Engine 是否引入第二份 VM，原机制不可直接迁入 |
| a/x 字节码更新 | F11/F12/F13/F14/F16/F17/F18；能力另加 F15 | 新 Kernel/bytecode/VM 接口、裁剪正确性、ABI/签名、隔离与快照身份 |
| iOS 静态或 Add-to-app | F19/F21 或 F22，按输出组合补齐 F06/F20 | 插件链接、重复符号、附属 target、导出 slices、签名和宿主接入 |

特别注意 F10：旧 SO Patch 可能包含 Engine 代码，不能因叫“热更新”就允许旧、新 VM 同时驻留或初始化。需要先审查替换/加载模型是否满足用户的单 VM 硬约束；不满足则重设计或不选，不用“只有一个在运行”代替“没有第二份 VM 实现”。

## Dart 编译器补丁的细分

旧 Dart 补丁涉及 120 个文件，完整列表及 3.14.2 的失败适用性检查见 [legacy-dart-patch.json](../required/legacy-dart-patch.json)。按两段路径统计为 dart2bytecode 42、vm 35、runtime/vm 16、front_end 9、frontend_server 4 等，其中包含测试，不能把这些计为全部生产文件。

| 子组 | 作用 | 选择原则 |
| --- | --- | --- |
| startup projection/wrapper/entry 与 retain_default_bodies | a/x 默认入口、稳定包装、回调和预埋载体 | 只有选择相应宿主才适配；重新核对 Flutter 专用前端及 dm pipeline 的顺序 |
| keep/host reference/dynamic partition | 冻结接口、权限与实际 AOT 引用验证 | 与 a/x/能力一起审查，不直接导入旧 YAML/索引格式 |
| CFX-COMP-001 | 动态子类回退查找中需要参数描述符的方法保留 | 只对适用动态模块配置检查新版行为，不能作为普通 AOT 通用补丁强行迁入 |
| CFX-COMP-002/003 | 外部 record 的 TFA 类型流、混淆命名字段 | 对保留的动态入口做正反例；新版可能已有部分实现，需语义比较 |
| CFX-COMP-004 | a 默认 AOT 实现仍保留稳定 external entry | 依赖 a 的完整入口契约；不单独复制一个标记 |
| CFX-COMP-005 及资源/FFI policy | 能力包访问 SDK、资源隔离与边界 | 与能力/字节码编译一起移植；不得扩大任意第三方私有访问 |
| 其余 VM/SDK/runtime 修改 | bytecode loader、snapshot、resolver、FFI 等 | 按文件逐项归因与新版差异审查，不能假定全部只服务同一功能 |

## dm 能力不应误算成旧 Flutter 已有功能

dm 的 Kernel pipeline、常量混淆、统一 C API、.dmsym/堆栈还原等来自本仓库，尚未进入 FM。基于同一 Dart 来源并不会自动让 Flutter 获得这些能力。

Kernel pipeline/常量混淆可作为独立增量候选；接入点必须处于 Flutter 编译链正确阶段。C API 若要与 Flutter 同进程使用，须改为共享唯一 VM 的宿主适配；不能链接独立 dm runtime 再初始化。符号包也需区分 Flutter App AOT、Engine native 与 dm 现有格式。

## 建议的讨论顺序

第一阶段先建立官方 Flutter 3.44.9 + dm 定制 Dart 的普通 Release 链路。用户已确认 Android arm64-v8a 与 iOS 真机 arm64，仅 Release，不含 iOS Simulator；沿用原版 App 构建逻辑，实际代码修改须先 review。定制功能的选择不阻塞第一阶段的物料整理。

第一阶段验收后，再讨论代码热更新/动态能力，以决定旧 Dart 补丁的语义重基范围；随后分别选择 flavor、内嵌文件、Native Channel/网络、iOS 静态 Engine 和 Add-to-app，最后确定发布渠道等配套能力。任何选定方案都必须满足唯一 VM、统一依赖和明确的 Release 产品边界。
