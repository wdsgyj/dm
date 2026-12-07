## DM 宿主扩展 API 实现（2026-12-07）

已实现 `dm-offline/dm/native/runtime/core/include/dm_api.h` 与 `src/dm_api.cc`，38 个 DM_* API；公开接口直接复用 dart_api.h/dart_tools_api.h 类型及错误约定：native 返回 char*（NULL 成功，错误由 free 释放），Dart 操作返回 Dart_Handle（Dart_IsError/GetError），callback 维持原版 ABI。没有新增状态码、错误分配器或 last-error。完整说明见 [设计与契约](DM-EXTENSION-API-DESIGN.md)、[Review](DM-EXTENSION-API-REVIEW.md)。

原公开 dm_runtime.h 已删除；session/RPC ABI 8 原样移入 `include/internal/dm_session.h`，作为工具内部策略保留。dart_adapter.cc 不再引用 SDK 私有头文件，基于 DM_* 与 Dart_* 实现原有 root/child、main、服务及退出。c-archive 交付公开头及 dm_program.h 快照声明，不交付内部会话头；完整 SDK 保留内部头用于内置编译器生成程序描述与独立 host。公开 API 宿主链接不会带入 session 实现。

宿主仍负责 Dart_SetVMFlags、Dart_Initialize/Cleanup、调度与 callback data。DM 提供进程/ICU/IO、默认回调、显式 group/isolate context、Native Assets、标准库/builtin、main/微任务、服务、库加载及分阶段清理。child 初始化失败不能自行 shutdown：DM_AbortIsolateInitialization 仅释放尚未发布的 context，VM 外层负责 shutdown。VM cleanup 失败保持 IO，不允许重试擦除失败。五目标 Release/Profile 仍是 AOT 静态库；kernel 服务接口明确返回不支持、对应 capability 关闭，不改变集成原版 JIT 工具的能力。

离线构建的 prepare/reuse/minimal/SDK/header 身份与回归入口已接入；锁定 bootstrap 解包后补充重命名的内部头，保持种子 session ABI 不变。完整 Dart API 动态导出方案继续暂缓，Flutter 符号隐藏/单 VM 约定保持。既有 dist 不覆盖，候选与验证证据在 `dm-offline/build/tests/extension-api-implementation/`。公开 API 回归 120 项（含远端清理）、原初始化回归 49 项通过；macOS/Android/iOS 模拟器真实执行，iOS 真机仅链接；OHOS arm64 模拟器补充普通应用沙箱验证，Release/Profile 各 6 个公开 API 用例通过。另有移动端 203 项、构建 API 35 项和禁网候选 SDK CLI 6 项通过；Dart analyze 无问题，源码完整性 293 个输入通过。汇总见该目录 verification.json。候选 sdk/ 使用本次 runtime/命令程序与匹配符号；未覆盖 dist，未重跑完整 clean bootstrap/发布验收。

## DM Dart 格式与声明留白（2026-12-07）

用户要求继续整理 dm Dart 代码。检查全部 115 个自有 Dart 文件（bin/lib/tool/packages/test，含 fixtures），101 个更新官方格式或声明留白：顶层声明、构造器/方法/访问器、局部辅助函数分隔，数据字段保持分组，注释/注解紧贴声明，import 按 URI scheme 分组；不调整导入顺序，不改第三方依赖，也不改字符串中的生成代码。规则和维护命令加入 dm/README.md。与本轮开始时的快照逐文件比对，除官方 formatter 自动增删的可选尾逗号外，所有代码 token（含字符串）不变，注释内容不变；官方 format 检查 115 文件 0 变化，额外声明留白重复处理稳定。证据 build/tests/dart-formatting/{before,verification.json}。本次仅格式整理，不重建 SDK/VM/Engine，不替换 dist；先前 native 产物与移动端测试仍对应其原始源码指纹，不宣称已基于后续格式变化重建。

## DM native 格式与生命周期重构（2026-12-07）

用户要求整理 native 格式并重构初始化/退出。新增 native/.clang-format、native/tool/format_native.py 和 native/README.md；30 个自有 C/C++/Objective-C 文件统一 Google 基础风格/2 空格/80 列/花括号。使用已有 Xcode clang-format21，检查默认不改写，--write 改写；不引入 SDK 用户构建依赖。与格式化的修改前快照比对，只有 dart_adapter.cc、dm_runtime.cc 两个生产实现有结构变更，其余原有生产文件纯格式化。快照和比对记录在 build/tests/native-refactor/before、formatting-review.json。

dart_adapter::Initialize 分进程信号/ICU/身份、IO、flags/VM、后置回调；RollbackInitialization 统一回滚并保留错误；InitializationStage(empty/io_ready/vm_ready) 表达资源，cleanup 逆序且失败保留 IO。dm_runtime 用 VMPhase(not_started/initialization_failed/running/shutdown) 替换三组布尔状态。Session 拆出 StartRootEntry/ShutdownRootIsolate，保持 Dart scope/isolate、锁、线程、children 等待与 CLOSED 顺序。公共 ABI8/protocol4 不变。未扩展 API 导出/Flutter 宿主，也没有实现新运行能力。

core SHA256 5769fdbb0ace91207fc2fc8ac2a22a922c672cdbbd94c931ebf0332e8d285a5f，五平台 Release/Profile 10 份编译/哈希全过。macOS 专项 48 步通过；Android16 arm64 与 iOS27.0 arm64 模拟器四组再次通过（含应用沙箱），201 个成功步骤。新增 cleanup-failure 注入验证 VM 清理失败保留 IO、后续测试清理与幂等；initialization_failed_session.c 通过公开 API 验证首次失败后配置冻结、后续会话缓存失败和最终 shutdown 终态。证据 build/tests/native-refactor/{build-verification,macos/verification,mobile/verification}.json，日志 build/logs/native-refactor-{prepare,macos,mobile}.log。格式检查30文件、源码完整性282输入、续跑23项（1项可选真实构建跳过）均通过。测试应用已卸载、临时Android AVD已停止删除，原iOS模拟器保留；合并静态归档/ELF调试节已清理，本轮测试证据约286MiB。旧 dist 未替换、VM/Engine 未重建，源码锁与第三方版本保持。

## DM 初始化与退出修复完成（2026-12-07）

用户授权按审查修复启动，并补充核对退出。[流程文档](DM-RUNTIME-INITIALIZATION.md) 新增，覆盖配置→进程信号/ICU/身份→IO→VM→root/children→会话关闭→显式 shutdown 与失败回滚。INIT-01/02/03、W01/W02 已修复：固定 ICU 数据校验/嵌入进入正常 prepare 和 reuse-core 两条离线路径；保留宿主 SIGPIPE handler、阻塞启动线程 SIGTTOU；VM 文件回调补齐；身份/argv 只初始化一次，使用不依赖 Dart scope 的路径解析；VM 后置注册失败先清 VM 再清 IO，空状态重复清理不读已销毁 Process 锁。

退出新增：shutdown 取消超时任务、排空回调并 join dm 工作线程，终态阻止新会话/配置，重复调用返回首次结果，禁止在回调线程自 join。普通会话 close/reopen 语义保留。确认上游 CleanupDartIo 已负责 IO/子进程退出监视/SSL/Process/IOService，不重复实现。Flutter 自有宿主和暂缓的 Dart API 导出方案没有扩展。

五平台 Release/Profile 共 10 份候选静态库交叉编译/哈希校验通过（复用原 VM，仅重编 core）；macOS 44 项动态 ICU/真实断管/自定义信号/身份并发/活子 isolate/时间线刷盘/失败回滚/线程停止/完整 C 会话检查全过。Dart analyze 通过；续跑 23 项回归通过（1 项可选真实构建跳过）；源码完整性随移动测试补齐后为 278 项通过。证据 build/metadata/runtime-initialization-fixes.json、build/tests/runtime-initialization-fixes/verification.json、build/logs/runtime-initialization-{prepare,tests,probes}.log。测试的中间符号和业务静态归档已清理，保留小型产物和日志。旧 dist 未修改，尚未打包新 SDK；完整 --reuse-native 重打包未做，本轮只实跑其 headers/ICU 恢复。随后完成 Android 16/API36 arm64 与 iPhone 18 Pro/iOS27.0 arm64 模拟器 Release/Profile 四组实际运行（182 个成功步骤），覆盖独立/嵌入宿主动态 ICU、身份/信号/断管/活子 isolate，CLI 与应用沙箱完整 C 会话、Profile 时间线刷盘/VM 前后失败回滚/线程退出。证据 build/tests/runtime-initialization-mobile/verification.json、各 target/mode 的 app-result.txt/app-checks.log 与 build/logs/runtime-initialization-mobile-probes.log。新增 verify_runtime_mobile.dart/.py 为显式设备入口；无下载、无 VM/Engine 重建、无 dist 替换。应用已卸载，临时 Android AVD 已停止删除，原有 iOS 模拟器保留，清理大归档及 ELF 调试节后测试证据约 190MiB。iOS 真机和 OHOS 未运行。下面初始化审查节为修复前记录。

## dm 初始化对照审查（2026-12-07）

用户担心 dm 启动遗漏，要求按 Flutter Engine 排查。已对照固定 Flutter 3.44.9、dm Dart 3.14.2 的宿主初始化和 VM 实现，形成 [初始化审查](DM-RUNTIME-INITIALIZATION-AUDIT.md)。本轮只审查/复现，不修改正式 runtime、SDK 或 Engine，修复留待 review。

确认三个遗漏：INIT-01 ICU 数据未注册，当前 SDK 新编 Profile/Release 动态 `RegExp(r'\p{Emoji}', unicode: true)` 报 Invalid property name/255；探针 shim 注册同版本 dm ICU 数据后两档均恢复 true/error=0。INIT-02 未调用 Platform::Initialize，默认信号下关闭 stdout 管道使两档及纯 C 宿主被 SIGPIPE 杀死(-13)，官方宿主正常；宿主预先忽略 SIGPIPE 后同一探针捕获 FileSystemException/0。INIT-03 Dart_InitializeParams 四个 VM 文件回调未填，Profile timeline recorder 警告且不产文件，官方 AOT driver 能写 JSON。原版 compile exe 默认仍使用 dm standalone，因此也会受自定义初始化问题影响；JIT/原生工具和 Flutter 使用不同宿主路径，不能笼统判断同受影响。

另记录 W01：每个子 isolate 重写非原子的进程 executable 名称，有数据竞争风险（32 并行 spawn 功能通过，没有 TSan 验证）；W02：非 Product VM 创建成功后 service callback 注册失败缺少回滚，正常首次启动未触发。普通标准库、IO、print、Uri.base、async/isolate hooks 已经通过上游 SetupCoreLibraries 设置；子 isolate runnable 由 VM 补齐，正常 timer/file/process/socket/watch/signal/deferred/spawn 探针通过。证据及小程序在 dm-offline/build/tests/runtime-initialization-audit，验证后清理大体积 dSYM/分析中间文件。未重建 dm SDK/Engine、未联网下载；此处为修复前记录；Android/iOS 模拟器修复后复验已完成，见上节。

## Dart API 暴露方案暂缓，导出策略持续保留（2026-12-07）

用户决定完整 `Dart_*` API 暴露方案暂不实施，保留 [设计文档](DM-EMBEDDER-API-EXPORT-DESIGN.md) 和 [Review](DM-EMBEDDER-API-EXPORT-REVIEW.md)。不添加新引导入口、完整函数表、后缀跳转函数、缓存或原名客户端适配层；V01 的 fail-fast 策略留待未来恢复实施时讨论。后续 dm SDK 内置 Dart SDK 升级、FM 切换 dm 成品或同步 Dart/Flutter 源码，都要保留以下行为，版本同步不视为恢复实施授权。

- dm runtime 静态库保留已编入的原版 `Dart_*` 定义，宿主可以按原名直接静态链接，仍遵守原 API 的上下文和构建能力限制。
- Android/iOS Flutter 动态库不对外导出 `Dart_*`，iOS 真机/模拟器继续使用 0027 最终链接隐藏规则；不删除内部函数实现或其他 Flutter 公共导出。规则按前缀覆盖新 API，不固定旧版本数量。
- 原版 DL 独立保留；每次相关版本升级后重新核对链接规则并验证导出为零、公共 Flutter 入口、单 VM、静态库符号和真实 DL 调用。不可通过移除隐藏规则或静态库定义绕过失败。升级维护入口已记录在 dm-offline/required/patches/README.md 和 fm-offline/README.md。

本轮 0027 已完成 Android/iOS 真机/iOS 模拟器 arm64 Release 禁网重建：两种 iOS 库各移除 310 个 Dart 动态导出，其他 2,068 个导出逐项一致；全部 310 个内部定义仍保留。dm 成品未重建，两份 iOS runtime archive 哈希不变。模拟器 Release 探针通过原名 dlsym 不可见、全部 41 个 DL 指针初始化、isolate 查询、端口消息、首帧和原生通道。27 项 Python、138 项 Tools、8 项字体集成回归通过。新 SDK：fm-offline/dist/2026-12-07_14-07-05-850332/fm-sdk，独立禁网/禁读维护物料的 CLI/Pub/analyze/标准 iOS 模拟器 Release 构建验收通过；真机尚未运行。对象缓存和临时旧主机产物已清理。

## FM SDK 完整构建/交付入口已完成（2026-12-05）

用户要求改造 build.sh 生成可用的集成 dm SDK 的 FM SDK。fm-offline/./build.sh 默认由 configure 改为完整 build：本地物料校验/恢复→generate all→三个移动端 Engine→Tools编译/回归→SDK/host组装→独立交付验证→dist/<时间>/fm-sdk。保留原各阶段命令；sdk仍只组装build/sdk/flutter候选，clean只删build保留dist。新增--reuse-native（仅build）：检查保留Engine成功记录/原始GN配置/原生输入与文件哈希/单VM记录，匹配的host工具也按输入fingerprint核验；仍编译测试Tools并验证交付。只允许新增的Tools/Pub适配越过旧原生锁记录，原生物料变化拒绝复用。引入原始GN配置随Engine成功记录保存，避免后续configure覆盖后无法检查旧产物。generate all已修复常规dm-inputs.json缺少模拟器提供者的问题，实跑四组GN配置并删除新生成缓存，之后保留产物复验通过。

bin/flutter、bin/dart、bin/dm、bin/dmr共用bin/cache/dart-sdk内的一份完整已发布dm SDK，不裁减或改写其文件/JIT/runtime能力。宿主macOS arm64，Flutter产品仅Android+iOS真机/模拟器arm64 Release；外部Android SDK/NDK/JDK和Xcode仍需安装。SDK不需要相邻dm-offline或FM build/required，内置Pub、Gradle、Maven物料，不额外生成压缩包，APFS clone复制以节省磁盘。

实跑 ./build.sh --reuse-native 成功，交付：fm-offline/dist/2026-12-05_13-01-37-146198/fm-sdk。SDK约4.3GiB（逻辑大小，克隆共享文件数据），package.json索引54257文件的哈希/权限并记录验证范围，FM-SDK.md使用说明。全部1117个dm包成员哈希验证，交付前后dm成品不变。新增6项Python回归覆盖原生输入变化、dm runtime损坏、路径逃逸/外部链接和Git外部对象存储；合计27项Python通过，138项Tools和8项真实字体通过。

独立交付探针在dist暂存位置运行，禁外部网络且禁读build/workspace、build/resources、build/sdk、required及整个dm-offline，实际验证隔离规则生效；使用SDK默认Pub缓存。12项通过：隔离、版本、dart/dm/dmr、两个gen_snapshot入口、缓存、标准工程离线create/pub/analyze、完整iOS模拟器Release构建并比对打包Engine代码节身份。全部通过后才改名为正式日期目录，失败清理半成品不影响旧dist。发布最终路径flutter/dm/dmr再次启动通过；所有交付文件哈希仍匹配。测试临时App/Xcode缓存自动删除；四组GN探测缓存约42MiB已删除。普通编译/应用工具各在单层禁网沙箱；协调器只复制/校验/调度本地文件，独立探针用额外禁读维护物料的单层沙箱，避免macOS嵌套更严格sandbox_apply失败。

证据：build/logs/sdk-build.log、build/logs/sdk-python-regression.log、build/logs/sdk-configure-all.log、build/metadata/sdk-distribution.json、build/tests/distribution/<时间>/{result.json,ios-simulator-build.log,standalone.sb}。新默认完整native链路的GN已实跑，移动Engine此次使用已验证产物未重编；iOS真机运行和完整native空缓存重建仍待验收，不将交付验证当作第一阶段全验收。

## FM 标准 iOS 模拟器 Release 端到端已通过（2026-12-05）

用户要求“开始进行端到端测试”。候选 fm-offline/build/sdk/flutter 已从最小探针扩展为标准 Flutter 工程验收：冷应用/隔离 Pub 缓存，离线 create/pub、flutter build ios --release --simulator、flutter run --release --no-pub --no-resident -d UDID 均通过；XCTest 实际点击计数0→1、后台恢复保持1、终止进程后重启回0，1项通过0失败。lib/main.dart 未修改，只临时替换生成的 RunnerTests 为 UI-test target，结束恢复工程/scheme/测试源文件。iOS27.0 iPhone18Pro arm64 模拟器，UDID E6B177F4-9BDD-4389-B565-C3CF79CB5325；测试卸载App/测试runner，保留原启动模拟器。

0024开启Tools Release arm64模拟器build/run并向gen_snapshot传 --macho-platform-simulated，保留Debug/Profile/x64拒绝及无hot reload/restart；0025仅DM_OFFLINE关闭SwiftPM manifest内层沙箱，外层仍禁网，禁止自动更新package，实际build使用项目内DerivedData；0026读取本机模拟器SDK最低系统版本提高较低项目构建参数（本机13→15），保留高版本和真机设置。构建沙箱增加本机Unix socket IPC供testmanagerd使用，真实socket回归证明外部TCP/UDP仍禁止。没有修改或重建dm/Engine，继续复用2026-12-04_18-09-26-322/dart-sdk。

SDK XCFramework合并真机和模拟器arm64切片。configure/engine all现在包含Android+iOS真机+iOS模拟器；frontend all仍覆盖原两端，模拟器编译由标准应用路径覆盖。SDK/测试中Runner、App、Flutter均arm64/IOSSIMULATOR，两个实际运行包的Engine数据节哈希匹配已核验Engine，关键VM API各一份。Tools Kernel及138回归通过，21 Python回归、79输入校验、0024–26独立重放/身份/幂等、缓存与Debug/Profile/x64 CLI拒绝探针通过。

复验：./build.sh acceptance --target ios-simulator；python3 -B tools/verify_ios_device.py --device <UDID>。证据 fm-offline/build/tests/ios-simulator-end-to-end/{result.json,device-result.json,ui-summary.json,ui-tests.xcresult,counter-after.png}，汇总build/metadata/ios-simulator-end-to-end.json；完整说明docs/IOS-SIMULATOR-RELEASE.md。临时DerivedData/模块缓存/测试runner构建物清理，保留最终App和证据。原iOS真机Runner打包/签名/运行与完整native空缓存禁网重建仍待验证，第一阶段不能标为全部完成。以下旧“Tools仍禁模拟器”“all只有原两端”“SwiftPM未解决”的记录已被本条取代。

## FM iOS arm64 模拟器 Release Engine 已构建并运行（2026-12-04）

用户明确授权“请尝试打开原版工具禁用的 iOS 模拟器的 release 版本 engine”。新增显式 `./build.sh engine --target ios-simulator`，all 仍保留 Android arm64/iOS 真机 arm64。Flutter 3.44.9 原 GN 接受 --simulator --simulator-cpu arm64 --runtime-mode release，无需新增上游 Engine 源码 patch；只调整 FM 构建入口、提供者选择和产物检查。dm 成品已包含 ios-simulator-arm64/release/libdm_runtime.a，按 SDK/package 哈希复用，未重建 dm。模拟器配置与 dm 输入写独立 metadata，不覆盖原产品记录。

4216 个构建任务禁网完成，Framework/XCFramework 校验 IOSSIMULATOR、ios-arm64-simulator、Release，三个关键 VM API 各1份，GN 排除源码 VM/重复 C++ 实现。产物 `fm-offline/build/artifacts/fm_ios_simulator_release_arm64/`，Engine SHA256 5b995b930f667aff241c232d7fe175f269c73b6cb8f13adc5352936309fde5a2。完成即删除 Ninja 对象缓存。

新增 tools/verify_ios_simulator_engine.py 和测试宿主/Dart fixture。探针编译在禁网子沙箱，使用 dm gen_snapshot --macho-platform-simulated（当前 Dart 已支持），宿主/App/Flutter 均核验为模拟器 Mach-O，原生签名后安装。已有 iOS27/iPhone18Pro arm64 模拟器运行通过：Engine run、Dart3.14.2、assertions=false、绿色画面、平台消息往返。Dart print 进入系统统一日志，验证器同时读取 stdio 和 simctl log show；首次仅等 stdio 超时属于验证器采集问题，调整后通过，未修改产品运行时。探针已卸载、用户原启动模拟器保持；测试编译缓存/临时对象删除。21项现有Python回归通过。

证据 engine-build-ios-simulator.json、build/tests/ios-simulator-release/{result.json,application.log,unified.log,frame.png}，文档 docs/IOS-SIMULATOR-RELEASE.md。此项仅 Engine/最小 AOT 宿主验证；候选 SDK 的 flutter build/run simulator Release 仍受原版和 FM0019 限制，标准 CLI 集成需后续 review，不能宣称完整 Flutter SDK 已支持模拟器 Release 或原真机验收完成。

# 当前有效上下文

## FM Android 端到端已跑通（2026-12-04）

当前目标 Android arm64 Release：`./build.sh acceptance --target android` 已返回0；清空应用产物和验收 Gradle cache，在禁网沙箱中创建标准 Flutter 模板、Pub离线求解、APK/AAB打包全部成功。SDK默认Gradle缓存的APK构建同样通过。候选仍为 fm-offline/build/sdk/flutter，复用 dm dist 2026-12-04_18-09-26-322；dm、Android/iOS Engine没有重编。

0022统一三个Gradle属性读取入口为UTF-8，修复中文路径；真实Kotlin/Groovy读取回归原版三处失败、修复后三处通过。0023仅调整Gradle NDK ABI过滤为arm64，消除原版额外arm32/x64 CMake任务；实际冷构建只有arm64-v8a CMakeCache。23个Flutter补丁身份/幂等通过，119项Tools、8项真实字体、21项Python回归通过，76项输入校验通过。

新增required/android-maven.lock.json（1075文件，412262825 bytes归档，SHA256 62712d97e2e650ee26846d6ac17e413b107847ef06a52203364a370d8f605d12）和android-app-tools.lock.json（官方Build Tools36.0.0、CMake3.22.1）。维护下载器与普通构建分开，SDK init将仓库映射为本地文件并强制offline；io.flutter仅使用已核验定制Engine的JAR/POM，SDK包内Engine stripped哈希匹配且关键VM API各定义一次。新增超过50MB的归档配置LFS；未暂存、提交或推送。

Android36 arm64模拟器已安装并运行最终标准APK：页面渲染、点击0→1、后台恢复保持1、杀进程重启回0，日志无VM/应用崩溃。证据 fm-offline/build/metadata/android-build-acceptance.json、build/tests/android-emulator/result.json、counter-after.png；设备复验工具tools/verify_android_device.py要求传--adb和--serial。完整双平台状态仍未完成：iOS Runner的SwiftPM嵌套沙箱问题、签名真机运行及整个native空build重建仍待验收。不要将Android通过扩展为iOS通过。

## FM Gradle 9.1.0 离线分发已补齐（2026-12-04）

用户授权“可以，下载补齐它”。required/tools/gradle-9.1.0-all.zip已下载，232491070bytes，官方SHA256 b84e04fa845fecba48551f425957641074fcc00a88a84d2aae5808743b35fc85，腾讯镜像取得相同内容，gradle.lock.json固定来源/版本/校验；.gitattributes配置LFS。维护import_gradle.py显式--fetch，不参与普通构建。SDK打包全文件哈希/权限验证并预置原始URL的wrapper缓存；默认GRADLE_USER_HOME为SDK内fm-gradle-home，验收APFS clone到独立cache，不使用个人缓存。原Engine Gradle8.11.1未替换。原始Wrapper禁网--version=9.1.0，默认/移动SDK缓存启动通过；16Python回归、71输入验证。新tools/offline.sb允许Gradle UDP锁/TCP daemon本机IPC，禁止外部TCP/UDP出站，真实socket回归通过。

APK/AAB已越过分发缺失和socket限制，当前失败是原模板local.properties编码：Flutter写入UTF-8中文flutter.sdk，settings.gradle.kts用Properties.load(InputStream)按Latin-1读取，路径乱码导致included build does not exist。实际源码修改按用户约定先review，尚未改模板/属性代码。REVIEW-005 A已更新；Maven闭包尚未进入验证，无新增Maven下载，SwiftPM阻塞不变。证据 fm-offline/build/metadata/gradle-distribution-verification.json、build/tests/end-to-end/result.json。dm/Engine/host native未重建。

## FM analyze 初始化 JSON 异常已修复（2026-12-04）

用户 review 根因后授权“请修复”。0021-analysis-lsp-utf8-content-length.patch 修复 Flutter Tools AnalysisServer._writeMessage：UTF-8 编码一次，用字节数生成 Content-Length，通过 stdin.add 发送完整包。中文工作区消息实际627bytes，旧代码声明613，稳定复现 character600 截断；接收端原本按字节，无需修改 dm。新增 ASCII/中文/emoji 三组回归覆盖初始化、通知、请求、回复；旧实现三组失败，新实现通过，加入 build.sh tools 默认套件。

禁网 Kernel 编译及119项单元、8项真实字体集成、10项Python、70输入校验通过；两文件新补丁重放/幂等及完整workspace身份通过。候选SDK已更新，实际标准模板 analyze 返回0/No issues found；Unicode cwd 正常源码返回0，未定义变量返回undefined_identifier/1，后两探针加入 acceptance，临时文件已清理。证据 fm-offline/build/metadata/lsp-fix-verification.json、build/tests/end-to-end/result.json、docs/REVIEW-005.md。原始dm成品、native Engine和host工具复用，无重建。REVIEW-005 C已关闭，A/B（Gradle9.1.0离线分发、SwiftPM嵌套沙箱）仍未解决；APK/AAB/iOS完整应用及设备/单VM生命周期、干净全量禁网重建仍待验收。以下历史条目中的“analyze根因未定位”已由本条取代。

## FM 应用 Pub 闭包已完成（2026-12-04）

用户授权“可以更新 pub，将缺少的或版本不一致的更新”。新增0020-authoritative-shared-pub-versions.patch，修改 flutter/flutter_test/flutter_localizations/flutter_tools 的共享依赖精确版本和原版 checksum；复用 dm 的 WIP 包真实版本。新增4个 Flutter独有离线包 characters1.4.1、material_color_utilities0.13.0、flutter_lints6.0.0、cupertino_icons1.0.8，约3MB归档；前三项来自已核验参考Pub归档，Cupertino按pub.dev固定1.0.8导入并验证archive SHA256。普通构建只使用 FM/dm且禁网，不查询最新版本。

required/app-packages.lock.json及pub metadata patch记录输入/输出身份：SDK副本中的flutter_lints改依赖dm lints7.0.0-wip，leak_tracker允许vm_service<16（dm15.3.1-wip）。dm原始源码/归档/dist均未修改；无需重建Engine或host原生工具。SDK自带Pub种子缓存，默认PUB_CACHE指向内部缓存，允许显式覆盖。共享vector_math、leak_tracker3包、lints均从dm固定源库复用，不保存旧版本共享包。维护import_app_pub入口可显式按固定版本补缺包；普通build.sh不调用维护下载入口。

116项Tools单元回归、8项真实字体集成、10项Python补丁/元数据隔离回归通过；0020的4文件新补丁重放/幂等通过。标准模板（含cupertino_icons）、framework、flutter_test/localizations/driver禁网Pub求解成功，--enforce-lockfile复验成功，移动SDK并移除PUB_CACHE后默认种子求解也通过。Android实际Gradle assemble目标生成arm64 Release AOT和资源；iOS assemble生成真机arm64 App.framework和资源，Material字体裁至1368bytes；标准widget test编译Product Kernel成功（未运行Debug测试）。SDK打包补齐原始dev/examples目录供analyze查找仓库包。

当前新阻塞见fm-offline/docs/REVIEW-005.md：APK/AAB模板需要Gradle9.1.0-all，但已有固定工具为8.11.1且隔离wrapper缓存未接入，下载尝试被禁网拦住；iOS Runner在SwiftPM嵌套sandbox_apply失败；flutter analyze服务初始化JSON报Unterminated string，含中文路径可能相关但未定位根因。未修改这些新源码行为，未关闭外层禁网。APK/AAB/iOS App完整打包、签名/设备和单VM生命周期、干净完整重建仍未通过。旧REVIEW-004 C的Pub缺包状态已被本条取代。证据build/tests/end-to-end/result.json和build/metadata/pub-update-verification.json。

## FM Release / arm64 产品检查已固定（2026-12-04）

用户要求“不检查 profile 和 debug，架构只允许 arm64”。已授权并保存 0019-release-arm64-product-policy.patch（8 文件，逐文件身份与补丁哈希，native_rebuild_required=false），Android arm64 + iOS 真机 arm64、仅 Release。缓存只检查受支持产品和真实文件，保留 revision/stamp 校验，缺失或过期时拒绝官方下载；APK/AAB 默认且只允许 arm64。build 在缓存/Pub 前拒绝其他模式、模拟器及其他平台；assemble 解码真实 defines 并限制目标，普通/增量底层 build 也检查。只重编译 Tools，直接复用 dm dist 和既有 Engine/host 原生工具。

禁网 Tools Kernel 编译、116 项单元回归、8 项真实字体集成、12 项 CLI 拒绝探针、5 项 Python 补丁测试、8 文件新补丁重放和幂等检查均通过。候选 SDK 五组缓存全部 up-to-date、create 成功；没有创建 Debug/Profile 假目录或下载官方 Engine。证据 fm-offline/build/metadata/product-policy-verification.json、build/tests/end-to-end/result.json、build/tests/flutter-tools/product-policy-fresh-patch.json。REVIEW-004 B 已解决，之前等待该授权的状态失效。

完整 SDK 仍未通过应用验收：framework 旧 Pub pins 与 dm 固定版本不一致，Flutter 独有依赖物料未闭合，app-pub 首先报缺 flutter_lints。APK/AAB/iOS App 尚未运行。签名设备运行、单 VM 生命周期和完整干净禁网重建仍待完成，不扩大本次源码授权。

## FM const_finder 上游回移已完成（2026-12-04）

用户授权“可以尝试回移修改”。新增 fm-offline 0018-record-use-icon-tree-shaking.patch，按 Flutter #190225/#191291/#191702 回移：IconData 的 RecordUse 注解/导出、KernelSnapshot 记录输出与校验、Tools 读取记录、删除旧 const_finder/Artifact/GN 注册。复用 dm 固定 record_use 1.1.2-wip，不新增旧 Kernel/共享依赖或另一份 VM；未修改/重建 dm dist、移动 Engine 和主机原生工具。

禁网完整 Tools Kernel 编译、95 项单元回归、Android/iOS 各 4 项真实 frontend→record_use→font-subset 测试（共 8 项）、5 项 Python 补丁测试、27 文件原始输入重放及重复应用通过。实际导入 framework IconData/foundation 与对应 Product platform，正常图标字体裁至 1040 bytes，动态参数拒绝，未引用图标排除。集成回归接入 sdk/acceptance、在主机工具就绪后运行，避免 tools 构建依赖环；完成后删除样例 Kernel/test runner 缓存。SDK 打包补齐根 pubspec/lock/analysis 元数据。原版 font-subset 缓存检查现通过。清空测试应用目录后原版离线 create 成功，app pub get 被缺失 flutter_lints 缓存拦住。

当前仍未完整应用验收：原版 Android 其他架构/Profile 与 iOS Debug/Profile 缓存需求尚待 REVIEW-004 B 授权适配，framework Pub pins/Flutter 独有包物料仍未闭合。A 已解决；原“const_finder 源码修改尚未实施”状态已被本条取代。证据：fm-offline/build/tests/flutter-tools/{result,compatibility-result,record-use-integration-result,record-use-fresh-patch}.json 与 build/tests/end-to-end/result.json。完整 APK/AAB/iOS App、设备和干净禁网重建仍待验收。

## FM SDK 候选与端到端审查点（2026-12-04）

用户要求以端到端验收为目标继续推进。新增 fm-offline `./build.sh sdk` / `acceptance`，仅消费 FM/dm、统一 sandbox 禁网，SDK 候选为 `build/sdk/flutter`。复用同一 Dec4 dm dist 和两端 Engine，没有重建或修改它们。已组装真实本地 Engine 信息和相对 gen_snapshot 包装器；原版 CLI version/help 退出 0，报告 Flutter 3.44.9 / Dart 3.14.2，移动目录后的启动和两端 snapshot --version 通过。主机 impellerc/font-subset/sky_engine 构建完成，真实字体裁剪、Android/iOS ink_sparkle 着色器探针通过；保留约 20 MB 主机原生产物并删除约 2.8 GB 已完成 Ninja 输出。

新阻塞见 fm-offline/docs/REVIEW-004.md：旧 const_finder 导入的 package:kernel/const_finder.dart 在当前 Dart 已移除；原版缓存还整体要求 Android 其他架构/Profile 及 iOS Debug/Profile，与产品范围不符。未实施新的源码行为修改，遵循原用户先 review 的约定。独立 Pub 探针还确认 vector_math/collection/meta 等固定版本未对齐 dm，characters/material_color_utilities/flutter_lints 等 Flutter 独有材料尚未纳入。未伪造旧版本、stamp 或空模式目录，没有联网/访问参考工程。当前 acceptance 预期非零，证据 build/tests/end-to-end/result.json；APK/AAB/iOS App 尚未开始，签名、设备、单 VM 生命周期、完整干净重建都未通过。此前“SDK 未组装 / engine_stamp.json 缺失”的当前状态已被本条取代。

## FM Tools 上游兼容逐项回移（2026-12-04）

用户明确批准按新版 Flutter 的兼容修改逐项回移 REVIEW-003。已保存 0015 NetworkInterface InterfaceAddress（上游 #186131）、0016 DevTools 路径入口（#190360）、0017 Flutter 自有 NativeAssetsManifest/路径类型（#192800，另按 #191163 删除未使用架构表）。保留 3.44.9 AndroidArch/DarwinArch 和原有合并 hooks 流程，没有整体替换新版 Tools 或引用 dartdev 内部类型。补丁含逐文件输入/输出哈希与新增文件 null 身份，应用器增加缺文件/重复边界校验。

禁网下完整 Tools Kernel 编译退出 0，31 项 Dart 回归及 5 项 Python 补丁测试通过，干净 3.44.9 对应文件重新应用和重复应用通过。来源、范围和证据见 fm-offline/docs/REVIEW-003.md、build/tests/flutter-tools/{result,compatibility-result,fresh-backport-result}.json 与 build/metadata/review-003-verification.json。测试只额外复用同份 dm 的 test/node_preamble，没有新增归档、访问参考工程或重建 dm/移动 Engine。

源码兼容审查门已解除这三项；后续新源码问题仍按原约定先 review。完整 SDK 尚需本地缓存/真实 Engine 信息、Pub 精确约束及离线求解、Gradle/App 闭包和标准构建/设备验收。直接 Kernel --help 探针因尚未准备 engine_stamp.json 尝试网络获取并被禁网拦截；不得把 Kernel/31 项测试通过描述为完整 SDK 启动或 App 构建通过。当前仍用 2026-12-04_18-09-26-322 dm dist，目标 Android arm64 + iOS 真机 arm64，仅 Release，每进程一份 VM。

更新：2026-12-04。本文汇总当前源码、最新发布和现存验收记录；功能细节以链接的专题及实现为准。构建与测试记录均为可删除产物，清理后不要求保留历史副本。

## FM 继续构建与 REVIEW-003（2026-12-04）

用户要求继续 FM。已发现并复用用户新发布、八组默认验收通过的 dm SDK `dm-offline/dist/2026-12-04_18-09-26-322/dart-sdk`，主程序 SHA256 `352e4edeb1bf459b41ca5ccd71d2a9e9d3b1b2d63ae2313d0a3dac03759a9310`。本轮不重编 dm，也不改写 dist。刷新 FM 对 dm patch/offline 元数据的哈希引用，修复已有 Dart patch 缓存从已验证归档升级及已删除旧 dist 的 bootstrap 链接更新逻辑。

通过 FM 禁网入口重建 Android arm64 Release Engine/JAR 和 iOS 真机 arm64 Release Framework/XCFramework，两端关键 VM API 各定义一次，链接闭包无重复目标源码 VM/C++ 实现；完成后自动删除两端 Ninja 对象目录。两端均用新成品前端保留 Flutter platform，最小 dart:ui Kernel 与对应 ELF/Mach-O AOT 生成通过，旧 REVIEW-002 不再阻塞。新增 `./build.sh frontend --target all` 与 `./build.sh tools`。

为 Tools 一次性从已登记哈希的参考 Pub 归档导入 22 个 Flutter 独有包（约 2.8 MB），复用现有 archive 源码和 77 个 dm 固定包；构建只读取 FM/dm 输入。新包锁为 `fm-offline/required/packages.lock.json`。原版 Flutter Tools 编译退出 254，99 条错误归为 NetworkInterface 新 InterfaceAddress 返回类型、Native Assets KernelAsset/Target 类型迁移及 Architecture 常量集合、DevTools 路径 API 三类。未修改相关 Tools 源码，`git diff --exit-code -- packages/flutter_tools` 通过；按用户“实际代码修改先 review”的约定暂停适配，见 [REVIEW-003](../fm-offline/docs/REVIEW-003.md)。显式 package_config 只验证源码兼容，不代表原版 Pub 版本约束已调整并通过求解。

本轮汇总 `fm-offline/build/metadata/fm-resume-2026-12-04.json`；Engine 产物在 `fm-offline/build/artifacts/`，前端/AOT 记录在 `build/tests/flutter-frontend-release/`，Tools 日志与机器记录在 `build/tests/flutter-tools/`。61 项输入记录、Python 语法、YAML helper 静态分析与 diff 检查通过，最终重新校验消费的 dm dist 文件。两端对象缓存及重复初步 Kernel 已删除；构建目录约 9.8 GiB。没有完整 Flutter SDK 发布、标准 APK/AAB/iOS App、设备执行或干净缓存完整重建验收；adb 当前设备 unauthorized，无可用已连接模拟器。后续先 review 三类 Tools 兼容适配，保持不增加旧版本共享依赖和第二份 VM。

## R15 默认验收补正（2026-12-04）

用户完整离线构建暴露 verify_tools 的 bare run --define/--packages 成功旧断言。已恢复锁定 native driver 的 255 拒绝，并增加等号形式实际运行正例；继续完整 tools 复核时另修顶层 verbose 隐藏帮助和 exe optimization_counter_threshold 应拒绝这两条旧预期。新增原生驱动源码对照、直接后端/可执行产物比较与真正未知选项负例，不修改工具实现。原生驱动 237、exe 130；全部 33 tools 子组和 82 条直接检查共 2404 条记录通过，采用同一 SDK 的分段/并行执行，不是一次不中断的全组运行。静态分析、264 输入完整性和 diff 检查通过。

当前候选为用户此次构建的 build/sdk/bin/dm，SHA256 352e4edeb1bf459b41ca5ccd71d2a9e9d3b1b2d63ae2313d0a3dac03759a9310；汇总 build/tests/r15-tools-followup/verification.json。未重编 SDK/runtime、未发布 dist 或跑全部八组/Flutter 设备构建。维护输入哈希已更新，正式构建可用 ./build.sh --resume --skip-version-check 继续。

## R15 测试基线修复（2026-12-04）

用户授权修复 R15 并补防回归。新增 prepare_original_tool_baseline.py 从校验后的离线归档恢复 138 份未经补丁修改的 Dartdev/formatter lib 文件；独立 package_config 编译参考入口，记录归档/逐文件哈希。verify_original_baselines.dart 纳入默认 tools，精确比较 analyze/format 的退出码、两路输出、stdin 与文件变化及 compile/build 参数校验。别名报告仅声明自身路由/产品一致性，进程观察与断言分开；compile/CLI bundle 报告为产物执行，现有 x64/Linux 等缺失不当作上游禁令。基线仍共用 VM、analysis 服务与 SDK 资源，不声称独立官方 SDK 二进制全量等价。

最终同一 R14 候选通过 426 项：上游基线 45、alias 44、compile 69、CLI bundle 71、AOT 断言 90、目标能力 107。共享 format 注入错误 stderr 后四条 dm 路由仍相同，新基线则正确失败。静态分析及 264 输入完整性通过；十份 runtime 与 dist 1117 文件哈希保持一致。本项只改测试/文档/输入哈希，不重编 SDK，不发布 dist；汇总 build/tests/r15-maintenance/verification.json。R01–R15 已完成各自修复/回归，R12 底层物料缺口与设备验证范围继续保留，尚未重跑全部默认组或 Flutter 全流程。

## R14 工具细节修复（2026-12-04）

用户授权修复 R14 并补防回归。doc 恢复完全原版 executeGuarded 执行；raw dart2js 与 compile js 分开调用身份；DDC 用默认 null 的 SDK fallback 保留显式 summary/libraries 推导、compile-sdk、环境与 batch/worker。底层 DDC 异步异常保持原工具退出 255。analysis-server 显式 SDK 规则按锁定 Driver 验证，无额外覆盖修复。SDK 服务按原 POSIX 路径解码后的文件身份分派，允许改名符号链接与 file URI，不接管外部同名文件。新增 verify_tool_details.dart 接入默认 tools；原 patch 0001 移除 doc 段，新增 0012。完整证据见 build/tests/r14-maintenance/verification.json；业务 runtime/C ABI 与 FM 范围不变，dist 未发布，R12 能力物料缺口与 R15 继续保留。

R14 最终结果：99 项专项及相关回归共 737 项，patch 12、恢复 23（跳过 1）、静态分析与 262 输入完整性通过。同一最终候选 `build/tests/r14-maintenance/sdk-verified/bin/dm`，SHA256 `c044b9688315421937af2727d51b6ba4e243c033e0f649bb6e7a9b090eb20828`。清理本轮约 4.71 GiB 逻辑大小中间文件，保留候选及报告；十份 runtime 和 dist 1117 项清单不变。

## R13 原生参数边界修复（2026-12-04）

用户授权修复 R13 并添加防回归测试。维护源码新增 original_dart_arguments.dart，按锁定 native driver 分流参数；删除 Dartdev runner 对 packages/experiments 的二次注入、run 的二次 VM 参数收集及参数规范化。顶层 packages 按原位置转发，compile 组不支持时保留用法错误；顶层 define 不变成编译器 define。`--version` 不再吞掉后续命令。直接文件/认可 URI 按原生路径规则识别（含 percent/#/?），原始 argv 直接 execv 到同一 dm 的 JIT；规范 AOT 服务保留 R07 原 runner。环境回调改为上游 setenv 非覆盖语义，调用者已有 DART_ROOT 保留，只有 Dartdev 在未设置时补 SDK 根目录。data URI 正例通过 dartvm，dart CLI 的原版未知命令诊断保留。

新增 original_dart_driver.py 从校验后的离线源码取原 C++ 参数扫描、注册宏和 URI decoder，编译无 VM 的小型参考；verify_dart_driver.dart 纳入默认 tools，对照原 native parser、原 DartdevRunner 与原链接 VM，并实际检查 JIT/Kernel 常量、断言、PID、argv 和环境。旧测试中空格形式 VM 选项、顶层 verbose/诊断、data URI 的非原版预期同步纠正。最终验证、候选哈希和清理记录见 build/tests/r13-maintenance/verification.json；候选 build/tests/r13-maintenance/sdk-final。业务 runtime、C API/ABI 与 FM 平台/档位不变，dist 未发布；R12 资源缺口与 R14/R15 继续保留。

R13 最终结果：234 项专项、run/analyze 70、JIT 26、SDK 服务 flags 87、编译契约 187、Native Assets 53，共 657 项检查通过；patch 12、恢复 23（跳过 1）、静态分析与 260 输入完整性通过。候选 SHA256 `f64c99e821d82418279f71bc531b0c9d6dba44bcf1d429c70688adbf48bc767c`。旧 R12 候选被新增版本/命令顺序用例拦住。10 份业务 runtime 与 dist 1117 项清单/主程序保持不变；清理约 5.31 GiB 逻辑大小的临时物料及缓存，仅保留最终候选和小型记录。清理后五项版本/Unicode 源码/Kernel 编译执行检查通过。

## R12 目标能力检查修复（2026-12-04）

用户授权修复 R12 并添加回归测试。原工具适配层新增 original_targets.dart，按锁定上游宿主默认值解析 OS/arch，复用原 parser 的重复项和校验规则。aot-snapshot 只要求 SDK 清单中有该目标的 Release CLI 后端；已有 Linux arm64 后端现可直接生成快照，Android/iOS 后端作为 dm 扩展同样可用。exe/build cli/install 共用精确 ABI runtime/归档文件/可执行链接能力预检，在 hooks、编译和删除 bundle 输出之前失败。Linux 不借用 OHOS musl runtime。macOS 上游本就只提供 sanitizer=none，其他 sanitizer 和 install 未提供的选项保持原 parser 的文本/退出码。

本轮没有新增其他架构后端、Linux glibc 或 sanitizer runtime；完整原版交叉编译覆盖仍有底层物料缺口，矩阵见 [问题列表 R12](ORIGINAL-TOOL-ISSUES.md#r12-修复与底层能力边界2026-12-04)。不修改目标业务 runtime、C API/ABI 或 Flutter 平台/档位。为离线维护链接重新恢复 bootstrap 并重建已有 AOT driver/JIT 模块，复用 R04 的十份业务 runtime；并非一整套 SDK 发布或新增原生能力。

维护候选位于 `dm-offline/build/tests/r12-maintenance/sdk`，SHA256 为 `abf1423a6287b5d3baa578bcd9f07541b1ee82404bad53958342553c9dfd6540`；新增 verify_native_targets.dart 接入默认 tools 组。最终验证/清理记录见 `build/tests/r12-maintenance/verification.json`。旧 R11 候选在 Linux arm64 snapshot 正例返回 128，确认新测试可检出原白名单缺陷。跨平台快照只验生成和 ELF/架构，Android bundle 只验链接，均不替代设备运行。dist 保持原发布版本。

最终结果：R12 专项 107、编译参数 38、build/install 71、Native Assets 53、compile 69，共 338 项通过；patch 12、恢复 23（跳过 1）完成，静态分析与 257 输入/121 vendor 包/4838 实现文件完整性检查通过。十份业务 runtime 原样复用，dist 的 1117 清单文件及主程序未变。已清理约 4.23 GiB 逻辑大小的本轮中间物，保留候选及小型记录；清理后版本入口和 Linux snapshot 编译通过。未运行整套默认验收、全目标重建、Flutter 或设备流程。

## R11 修复与回归（2026-12-04）

用户授权修复 R11 并添加测试。宿主改用优化的非 Product JIT，静态嵌入锁定版本的非 Product platform、core 与 Kernel service，恢复运行时源码 isolate、反射、VM Service/调试器/Perfetto。原版 VM 直接处理源码与服务选项；原生入口先于 VM 启动，dartdev 完成 hooks/包解析后 execv 同一 dm，保持 PID/stdio/环境，避免活动 VM 并存。不修改 VM 源码、目标 AOT runtime、C API、ABI 或 Flutter 目标。0011 对上游 JIT snapshot 增加默认空的训练 runner，恢复原版训练/depfile 流程；DAP 默认 argv 前缀适配同 dm 的 dart 命名空间，customTool 保持原行为。普通缓存升级 v3。

新 JIT 接入完整离线构建与 --reuse-native，续建将 helper/vendor 元数据纳入原生凭据；旧模块在最终链接前拒绝。原始最小种子不带 Profile 后端，JIT core 由完整 Stage1 的 Profile gen_snapshot 生成。native prepare 改由 Stage1 先编译独立 AOT 程序再运行，不经过 Stage1 旧 Product JIT 源码入口。真实旧种子已成功构建新源码 Stage1，Profile backend 和 prepare.dart 的 AOT 编译通过，另有布局/资源输出 AOT 运行探针。未完整重建全部目标 runtime。

验证：R11 专项 26、编译契约 187、原选项 38、服务 38、compile 69、frontend 22、Native Assets 53、run/analyze 70，共 503 项通过；patch 12 项、续建/资源硬链接/无 JIT 准备流程 23 项（跳过 1）。专项接入默认 tools，真实验证断点/单步/帧内求值/热重载/CPU/Timeline/DAP 默认 launch+attach/自动 DDS，及源码/Kernel/JIT snapshot 的动态源码 isolate。旧 R09 候选在反射回归上失败。完整性 255 输入/121 vendor/4838 实现文件，发布 SDK 1117 文件+主程序保持不变；候选与汇总见 build/tests/r11-maintenance/sdk、verification.json。候选 SHA256 为 ec947d8f2031acaa510d520e9b1dbe9097a20d4dc8e55f2d42257156316daff7。保留候选及小型记录，清理约 11.82 GiB 本轮恢复物料与测试/编译中间物；清理后启动/帮助通过，未发布 SDK、未运行完整 tools/八组或 Flutter/设备流程。R12/R13 等仍待 review。

## R10 关闭与回归（2026-12-04）

用户授权解决 R10 并增加回归。复核当前数据流确认：R04 已将解析后的 root-package 直接交给上游 DartNativeAssetsBuilder，保留 hooks 图、link 与资产打包；source-only Compiler/Project 不再选图，不要求再经公共 BuildRequest 传递根包。本轮没有修改工具运行时行为，也不需要重建 dm/VM 或发布 SDK，沿用已验证 R09 候选。新增默认 tools 专项 verify_cli_root_package.dart，以离线双根包 workspace、传递/dev/无关依赖和真实 C 动态库验证根包选择、覆盖、bin/lib/test/包外入口、符号链接路径拼写、精确资产清单及主/子 isolate 与搬移后运行。上游 path.canonicalize 为路径文本规范化，不解析符号链接物理归属；保持这个规则。测试每例清空 hooks 缓存并逐一核对 build/link markers，避免缓存掩盖错误。证据汇总在 build/tests/r10-maintenance/verification.json。

最终验证：R10 专项 65、Native Assets 53、CLI bundle/install 71，共 189 项通过；临时源码变异成功触发根包丢失检测。完整性检查 252 输入/121 vendor 包/4838 实现文件通过；38 个工具 bin/lib 源码仍匹配 R09 候选，发布 SDK 1117 清单文件及主程序哈希未变。清理约 3.91 GiB 任务中间物，清理后启动/帮助通过；未发布 SDK、未跑完整 tools/八组或 Flutter/设备流程。

## R09 修复（2026-12-04）

用户授权修复 R09 并增加回归。compile 全部格式继承上游命令 parser/帮助，kernel 完整保留原命令流程，0010 只为内部 generateKernelHelper 添加默认 null 的 process runner；嵌入时调用同一 dm 的 gen_kernel，finally 清除回调。native/wasm 复用 handleRecordedUses，JS 保留原预检；锁定版本 record-use 默认已开，另测试关闭时的门槛。恢复校验顺序/输出流与 Wasm Generated/standalone 信息。JIT 训练采用同一 dm 的链接 VM 子进程，复用原 runProcess 的输出转发；depfile 由训练 VM 在成功时写，源码依赖先私存后合入，失败不改写现有文件，保留转义和 Kernel 输入语义。测试对照原 DartdevRunner/命令（仅重定位 SDK/启动器），覆盖真实静态/包依赖、动态 Kernel isolate 和快照执行，明确不代表独立原版二进制全量对照。最终测试和清理记录见 build/tests/r09-maintenance/verification.json，候选 build/tests/r09-maintenance/sdk；未发布 SDK。R11 动态 .dart frontend/调试能力、R12 目标及 R13 其他参数归属仍保留原 review 状态。

最终验证：R09 专项 187、测试组 import 入口 14、compile 68、原版参数 38、Native Assets 53、R06 42、R08 42，共 444 项通过。补丁 12 项、恢复 20 项（跳过 1）、源码完整性 251 输入通过。最终候选 SHA256 为 `11ae352bc756d900622994303f8ab51bbb04baed5c7eb9dc7cbd9e81223a016b`。已清理约 6.55 GiB 逻辑大小的本轮中间物，保留候选与小型证据；清理后启动/帮助通过，发布 SDK 全清单/主程序无变化。

## R08 修复（2026-12-04）

用户确认默认内置优化、显式 --wasm-opt 执行外部程序，并授权修复/测试。Wasm 包装器复用原 generateWasm 与 IO；0009 patch 仅增加逐次可选 IO/process runner 注入，不传时保持原逻辑。恢复 verbose/dry-run/CFE crash 文本、输出流及退出码；optimizer/IO 异常保留未捕获异常形式及 255，不被 dm 顶层改为 1。默认仍用已链接 Binaryen，显式路径/URI（含 compile wasm -E）按原 Process.run/argv/输出捕获/Pool 执行，不下载、不回退内置。R08 专项 52 项、R06 专项 53 项、compile 68 项通过；R08/R06 分别 5/11 个普通 Wasm 产物在 Node 实际运行，4 个延迟模块在 1/2/-1 限制下实测最大并发 1/2/4。旧 R07 候选在 verbose 对照及外部选择两项专项分别失败，证明可防回归。补丁 12 项、恢复测试 20 项（跳过 1）、源码完整性 249 输入通过。候选 build/tests/r08-maintenance/sdk，汇总 build/tests/r08-maintenance/verification.json；原始归档/vendor 指纹、VM/native runtime/ABI/平台/档位不变，未发布 dist（1118 项全清单/主程序哈希未变）。已清理解包 bootstrap、重复编译与测试产物，只保留候选和小型证据。未运行完整 tools/八组、浏览器延迟加载、Flutter/设备流程，R09/R11 等仍待 review。

## R07 修复（2026-12-04）

用户已授权修复 R07 并添加测试。SDK shell 原样转发 argv，C host 按原版 AOT runner 边界定位规范 SDK 服务路径；0008 driver-only 可选回调仅提供已链接 dm 的快照缓冲区，原版 runner 负责 VM flags/启动/关闭，普通外部 AOT 加载器保留。dm dart/dartdev 识别服务后 execv 替换为同一 dm，保留 PID/stdio/环境和 dart 错误诊断/退出码；LSP/前端进程工厂完整保留 runner argv。原版 AOT 不支持的 -- 分隔及分离 VM 参数值继续拒绝，不新增 VM/runtime/C API/ABI/平台能力。正常源码构建和 --reuse-native 均重建该 driver，恢复缓存输入随之更新；实际完成离线 driver-only 重建，未重新编译 VM 或整套发布 SDK。新增默认 tools 专项 87 项、真实服务传输 38 项、compile 68 项、前端 22 项通过；真实 GC 开关、退出清理及 depfile 证明参数实际生效。patch 12 项、恢复测试 20 项（跳过 1 项）、源码完整性 247 输入通过。相同专项在旧 R06 候选遇到有效服务 VM 前缀时以 255 失败。汇总 build/tests/r07-maintenance/verification.json，候选 build/tests/r07-maintenance/sdk；dist 全清单哈希未变，bootstrap/重复编译/测试缓存已清理。R11 JIT 调试、其余 R 项、完整 tools/八组及 Flutter/设备流程不据此宣布完成。

## R06 修复（2026-12-04）

用户已授权修复 R06 并添加测试。底层 dart2wasm 使用锁定上游选项声明解析参数边界，仅在 platform/libraries-spec 都未显式提供时补 SDK 默认 platform；显式值、重复同项的最后值、双项互斥及错误继续交给原 parser/compiler。标准 dart compile wasm 仍按上游选择普通/standalone platform，-E libraries-spec 与其冲突属于上游行为。新增 verify_wasm_sdk_options.dart 接入默认 tools，禁网对照锁定上游源码并验证实际 Wasm 产物、选项值/-- 边界及优化/延迟模块；Node 为可选执行验证。本轮专项 53 项（其中 11 个 JS-hosted 产物在 Node 实际运行）、既有 compile 68 项通过；旧 R05 候选在上游成功后的同一 libraries-spec 用例退出 64，证明测试可捕获旧缺陷。源码完整性覆盖 244 项输入。汇总见 build/tests/r06-maintenance/verification.json，候选为 build/tests/r06-maintenance/sdk；复用既有 runtime/资源，不改 VM、ABI 或平台，不发布 dist。已清理解包资源、重复编译目录和临时产物，保留候选及小型证据。R08 的日志/dry-run/优化器选择仍待 review，未运行完整 tools/八组或 Flutter/设备流程；standalone 仅验编译产物。

## 宿主 JIT 能力补充复核（2026-12-04）

当前不能完整支持原版 JIT 工具能力。R05 候选的十九次禁网探针确认普通源码/断言/函数 isolate、Kernel/JIT snapshot 可用；调试/VM Service 仍被 Product 配置及封装限制。重要修正：基础 mirrors 实际在 Kernel/JIT snapshot 与包名缓存运行中可用，直接源码入口因 no-support-mirrors 失败，不能笼统归为 VM 底层缺失。Isolate.spawnUri 运行 .dart 缺 frontend，运行 .dill 成功。DAP/DDS 已有测试对接 Profile AOT，不能替代 JIT 调试/重载验收。详见 [JIT 状态](JIT-CAPABILITY-STATUS.md) 及 build/tests/jit-capability-review/verification.json。探针源码/产物已清理；未修改实现、重建或发布 SDK，当时 R11/R07/R09/R13 仍需后续 review；R07 后续进展见本文最新记录。

## R05 修复（2026-12-04）

用户已授权修复 R05 并添加测试。完整 dm 和最小 bootstrap 的原版 gen_kernel 入口改为 runGenKernel；末项 --batch 进入锁定上游 kernel batch_util 的 stdin/逐项响应循环，正常返回的成功/编译错误/用法错误后重建全局 AST 调试名字表。异常继续由上游循环报告 CRASH，空行/EOF/分词/汇总遵循上游；内部 compileKernel 及每程序 Kernel pipeline 保持单次调用。新增 verify_gen_kernel_batch.dart 接入默认 tools，与锁定上游 gen_kernel 源码对照真实交互协议，读取及执行 Kernel 验证选项隔离，并观察名字表重置和 wrapper/bootstrap 维护入口。专项 30 项、compile 68 项、Kernel pipeline 42 项、源码完整性检查（243 输入）全部通过；修复前 R04 候选在新增测试中因 --batch 未识别失败。不改 native runtime/VM/ABI/平台，不发布 SDK 或 bootstrap 二进制。已清理解包资源及测试中间产物，保留候选和小型证据；汇总见 build/tests/r05-maintenance/verification.json。未运行完整 tools/八组或设备/Flutter 全流程。

## R04 修复（2026-12-04）

用户已授权修复 R04 并增加测试。已恢复 run/test 的原版 native/data assets 开关、源码 native_assets.yaml 发现、kernel/JIT 和 AOT compile 各自上游 hooks 条件；build cli/install 复用上游 builder/build/link/bundling 并保留 root-package。实际 AOT bundle 暴露 dm embedder 缺少 NativeAssetsApi 回调，已按上游在 isolate group 创建后注册，按 group 的规范文件路径解析相对动态库；不改 VM/C ABI、不新增平台/档位。prepare.dart 与 rebuild_core.py 同步纳入锁定 native_assets_api_impl.cc，公开 Project/build()/dmr 不开放 hooks 绕过开关。在 build 内重编既有五平台双档 dm core，保留原有上游 VM 机器码；候选 SDK 未发布，dist 未改。新增 verify_native_assets.dart 接入默认 tools，原 tests 的 hooks 拒绝预期已修正。真实 C 动态库、主/子 isolate、test、bundle 搬移/根包/多入口、安装及失败传播等 53 项专项全部通过，修复前候选在新增测试中失败。最终候选同时通过 compile 68 项、CLI bundle 71 项、run 43 项、R03 断言 90 项、dm build 56 项参数/19 条命令及宿主 runtime 65 条命令；十份 runtime 归档通过哈希、关键符号和单 VM 检查。源码完整性检查通过。已清理本轮解包资源和测试中间产物，保留候选及小型证据；未做移动设备/Flutter 全流程或完整 tools/八组验收。汇总见 build/tests/r04-maintenance/verification.json，最终范围见问题列表 R04。

## R03 修复（2026-12-04）

用户已授权修复 R03 并添加防回归测试。原版 exe/aot-snapshot/build cli 的 --enable-asserts 已贯通到前端和原版 gen_snapshot，缺省仍关闭。build cli 使用共享 Compiler 的原版内部入口；public BuildRequest/build()/dmr 继续保留断言限制。实际 Product runtime 探针已确认断言可以在主/子 isolate 中执行，不需要 runtime enable_asserts 配置，不修改 native/runtime ABI、不新增 Debug 库。新增 verify_aot_assertions.dart 并接入默认 tools，旧 compile/CLI bundle/exe 测试不再把拒绝原版断言当作正确行为。build 内最终候选通过 R03 专项 90 项、compile 68 项、CLI bundle 71 项、R02 专项 38 项、dm build 56 项参数检查/19 条命令及源码完整性检查；修复前候选不能通过新增专项。Android arm64 Release 交叉编译通过，AVD 配置缺失，未完成设备运行及 Flutter/APK 全流程。已清理解包资源和本轮测试中间产物，保留候选与小型证据；dist 未修改，未运行完整 tools/八组验收。汇总见 build/tests/r03-maintenance/verification.json，范围见问题列表 R03。

## R02 修复（2026-12-04）

用户已授权修复 R02 并添加回归测试。原版 compile 的四种 native 格式不再进入 dmr flags/define 策略，exe 使用共享 Compiler 的内部原版入口；公共 build() 与 dmr 保留产品校验及 ABI/资源校验。额外参数放在默认值之后，不再强制 no-support-mirrors；上游自身不支持的组合仍由 CFE/native CLI 判断。原版 AOT 改为同一 dm 程序子进程调用已链接原版 gen_snapshot CLI，因为定制可返回后端在 strip/debug/VM 参数组合下出现了直接原版 CLI 不存在的产物崩溃，且其手写 parser 不具备完整原版语义。dm 专属构建继续使用进程内后端。本次不修改 native runtime，不联网、不发布 dist。新增 verify_compile_options.dart 并归入默认 tools，测试实际编译/执行四种产物和公共 API 负例。最终候选通过 R02 专项 38 项、既有 compile 67 项、dm 专属 build 56 项参数检查/19 条命令、R01 前端 22 项与离线源码完整性检查；修复前用例失败。证据见 build/tests/r02-verified-final、r02-compile-final、r02-build-final、r02-frontend-final、r02-maintenance。已清理解包资源、重复工具编译目录及测试二进制，保留候选和小型记录；未重跑 Flutter/APK 全流程。

## R01 修复（2026-12-04）

用户已明确授权先修 R01 并添加防回归测试。维护源码已移除 frontend 的 platform/mirrors/product 强制覆盖，resident 上游 patch 仅重定位 SDK；未改变其他 R 项策略。包缓存标记升级至 dm-linked-jit-v2，旧策略产物自动失效。新增 verify_frontend.dart 并接入默认 tools，verify_run_analyze.dart 增加旧缓存用例。使用已发布 runtime/后端在 build 内重编 dm 工具进行验证，未构建新 native runtime、未发布新 SDK。检查包含本地 Flutter patched platform 的 dart:ui Release AOT 编译；这不代表 APK/设备全流程已完成。旧发布 SDK 仍有 R01，FM 正式构建要等修复版成品发布。最终候选前端专项 23 项（含 Flutter dart:ui Release AOT）、运行/缓存专项 43 项、patch 11 项与源码完整性检查通过；旧 SDK 回归断言失败，证明测试能捕获原问题。证据见 build/tests/r01-verified、r01-run-final 和 r01-maintenance；本轮解包和重复编译中间目录已清理。实际测试证据和路径以本轮复核列表为准。

## 原工具封装审计（最新进展）

用户确认新约定：dm 专属命令和业务构建/嵌入 API 保留产品限制，不得扩散到集成的原版工具；底层 VM/后端确实缺失的能力单列 review，不自动新增目标 Debug runtime、平台或改变 VM 架构。权威边界见[新约定](ORIGINAL-TOOL-CONTRACT.md)，按此重新梳理的 15 项问题/候选见[复核列表](ORIGINAL-TOOL-ISSUES.md)。此前 74 次探针和两次 JIT 断言验证沿用，本轮补充五次禁网边界探针：未引用 hooks 也会被 compile kernel 拒绝，显式 product=true define 仍被 dmr validator 拒绝。已确认宿主 Product JIT 可启用 Dart assert；上游 compile kernel 默认也用 Product platform，不能只据此判回归。实际问题包括 frontend 覆盖、共享 validators/hooks/AOT 断言策略扩散、gen_kernel batch 遗漏、Wasm 和 snapshot 路由缺陷，另列宿主 JIT/目标能力缺口与待对照项。原八组验收不能证明原工具全量兼容。初次审计只更新文档/文本证据。当前 R01、R02、R03、R04、R05、R06、R07、R08 已授权修复并通过各自回归，其他项仍先一起 review；已发布 SDK 尚未包含修复，Flutter Android 全流程尚未恢复验证。

## 最新发布与验证范围

Dart SDK 维护源码工程为 `dm-offline/`，设计说明在 `docs/`；旧 Go/Godot 工程属于父工作区，当前不触碰。

2026-12-03 正在实施 [fm-offline](../fm-offline/README.md)：官方 Flutter 3.44.9 + dm 锁定的 Dart 3.14.2，Android arm64-v8a + iOS 真机 arm64，仅 Release。Flutter 独有依赖采用已导入的固定版本，共享依赖仅保留 dm 锁定的单份物料，不联网、不读取参考工程。

用户已批准 Flutter 侧 VM snapshot API 迁移，保存为 0005 patch；0006/0007 引用 dm runtime 归档和集成 gen_snapshot；0011 保留 dm 为唯一 bundled C++ 提供者。用户最新决定统一采用 Flutter 的 libc++ ABI namespace `__fl`，此前临时采用 `_d` 的 0012-dm-cxx-abi-config-path.patch 已撤除。dm 已正式新增 runtime patch 0007，并在资源准备、缓存复用和 FM 成品选择中检查 ABI 元数据。本次 dm 全量离线原生重建、SDK 生成和默认八组验收全部完成，新成品已发布到 `2026-12-03_21-59-27-991/dart-sdk`。新 Android/iOS/OHOS Release 合并 runtime 归档均含 `std::__fl` 定义、不含 `std::_d` 定义；Android/iOS 使用 Flutter 原配置的编译探针通过。Android/iOS arm64 Release Engine 动态库均已成功链接；不能将旧 `_d` 探针当作新成品验收。

FM 始终只消费 `dm-offline/dist` 中通过校验的已发布 SDK，缺失或 ABI 不符即失败，绝不隐式重建 dm。旧发布目录保持原样；FM 已选中新发布 SDK，三组 GN 配置再次通过。集成 frontend 强制覆盖 Flutter platform 的独立行为问题已复现，见 [REVIEW-002](../fm-offline/docs/REVIEW-002.md)，已于 2026-12-04 获授权并修复维护源码，但尚未发布修复版 SDK；本段所述 ABI 发布本身不包含前端修复。

源码 VM 目标已从目标 Engine 链接闭包移除；目标必须只有一份 VM。三组 GN 配置、两端八个 VM 接口对象和 Android Flutter platform Kernel 曾通过，单 VM 生命周期、SDK/Tools/前端/离线 Pub 与 Gradle 闭包、打包及真机验收仍未完成。主机 CLI 在启动 dm host VM 前选择目标后端，不代表已证明宿主二进制的严格实现数量。后续新增实际源码或工具行为修改仍须先 review；构建版本、路径及不改变语义的脚本调整可直接改并保存 patch。

| 项目 | 当前记录 |
| --- | --- |
| 最新已发布 SDK | `dm-offline/dist/2026-12-03_21-59-27-991/dart-sdk/` |
| Dart 基线 | 3.14.2，revision `00891b1a251ec6b56a9819c6e2fedad7a9de5372` |
| C ABI / 内部协议 | ABI 8 / protocol 4 |
| `bin/dm` SHA-256 | `348f53e9a11a01c9df58f7d6da3f15216d13e06624b6622d47916ac2ffe310e7` |
| `bin/dm` 大小 | 136,546,176 bytes |
| 发布索引 | `dm-offline/build/metadata/publication.json` |
| 发布时的详细记录 | `dm-offline/build/metadata/distributions/2026-12-03_21-59-27-991/` |
| 默认验收汇总 | `dm-offline/build/tests/default/verification.json` |

发布的 `package.json` 与默认验收汇总记录同一 dm 哈希，source、patches、smoke、tools、aot、layout、minimal、ohos 八组均通过。最新产品已包含命令帮助与简写、`.dmsym` / `dmr symbolize`、混淆默认值、Kernel pipeline 选择器和报告、工具链自动发现，以及 3.14.2 的 macOS 子进程路径修复。此前 `build/tests/pipeline-options/dart-sdk/`、`dmsym-sdk/` 等临时 SDK 不再作为当前入口。发布完成后 `build/sdk/` 已删除，使用上述 dist 目录。

本次 ABI 调整全量重建原生模块，最新发布的 `source-build.json` 记录 `native_commands_reused=false`。默认八组验收均针对新 `bin/dm` 哈希通过，包括 Android/iOS 双档最终交叉链接和 macOS 执行；OHOS 双档 archive/exe/FFI 最终链接通过，未执行设备运行。构建阶段和验收组复用由 `build/metadata/resume/` 内容指纹记录；本次空间清理已删除该缓存。

最新默认验收包含 macOS 实际执行、四目标双档 AOT 构建及 OHOS 双档 archive/exe/FFI 最终链接，OHOS 报告为 `device_execution=false`。3.14.2 升级另有 Android ARM64 和 iOS ARM64 Simulator 的 Profile/Release 四组应用运行通过，记录在 `build/tests/upgrade-3.14.2-devices/verification.json`；其 dm 哈希为 `c58df0a79ad1cbe7ab5a5791c729e48e37028b77fb662e92930bd6dba7cbcd0c`，与最新发布不同，不能写成最新二进制重新完成设备验收。此前 OHOS 模拟器执行发生在 2026-11-28，亦不替代最新版本的设备运行。

iOS 真机签名和运行、16 KiB 真机、OHOS 真机签名/安装及长时间压力测试仍待验证。当前 macOS 子进程路径回归运行于 macOS 27.2.1，不能替代上游问题涉及的 macOS 26 之前系统验证。更多范围见 [平台状态](CROSS-PLATFORM-STATUS.md)和 [OHOS](OHOS.md)。

2026-12-03 按用户要求清理空间：已删除 dm/FM 的展开源码与工具链副本、对象文件、Stage1/Stage2、解包资源、重复测试二进制和续建缓存。保留 required、所有 dist、发布时的详细记录、日志和默认验收 verification.json 汇总。FM 两端已链接 Engine 及少量生成资源移至 `fm-offline/build/artifacts/fm_android_release_arm64/` 与 `fm-offline/build/artifacts/fm_ios_release_arm64/`，哈希和当前位置见 `fm-offline/build/metadata/engine-final-abi.json`，清理清单见 `fm-offline/build/metadata/cache-cleanup.json`。后续 FM 先运行 `./build.sh configure --target all` 从本地离线归档恢复；旧 Ninja 输出目录和 dm 的阶段/验收缓存已不可复用。上述产品仅证明原生链接通过，仍非完整 Flutter SDK。

2026-12-03 用户随后要求继续构建 Engine：已从清理后的离线物料恢复并通过 `fm-offline/build.sh engine --target all` 完成 Android arm64 Release 的 libflutter.so、embedding/native JAR，以及 iOS 真机 arm64 Release 的 Flutter.framework / Flutter.xcframework；两端 platform Kernel 与集成 gen_snapshot 包装入口通过。产物在 `fm-offline/build/artifacts/fm_android_release_arm64/` 和 `fm-offline/build/artifacts/fm_ios_release_arm64/`，目录 manifest 和 engine-final-abi.json 记录现行哈希。JAR 内库哈希、XCFramework 真机 arm64/Release、三项关键 VM API 各定义一次检查通过。新增构建补丁 0014 以 shlex.quote 替代 Python 已移除的 pipes.quote；未修改实际 Engine/VM/前端行为。Engine 入口会在验收并保存产物后自动删除对应 Ninja 输出和对象缓存；此次亦已清理，源码/工具 workspace 为下一步 SDK 对接保留。产物包装器仍依赖当前 dm SDK 路径，完整 Flutter SDK、App 构建和真机生命周期仍待完成，REVIEW-002 保持未授权。

## 工程与构建

离线工程的维护输入为 `build.sh`、`dm/`、`required/`；中间、临时及测试产物进入 `build/`，最终 SDK 进入 `dist/<构建日期时间>/dart-sdk/`。`dm/pubspec.yaml` 是标准 workspace 根，成员为 `packages/dm_build` 和 `packages/dm_constant_obfuscation`；全部 C/C++ 维护代码集中在 `dm/native/`。Dart 标准 `.dart_tool` 目录保留。

默认流程：最小种子 → Stage1 → 锁定源码重建原生模块 → Stage2 → `build/sdk/` → 默认八组验收 → dist 发布。`--reuse-native` 复用锁定上游归档并重编当前 C API 核心；`--resume` 按输入和产物内容指纹复用成功阶段和验收组，两者可组合。没有阶段记录的旧构建先保守执行一次；发布成功后输入未变的续建不会重复发布。发布先在 `build/publish/` 暂存，成功后移入 dist 并删除中间 SDK；失败保留构建状态和原生对象缓存。见 [断点续建](BUILD-RESUME.md)。

`./build.sh` 默认尝试查询官方 Dart SDK 最新稳定源码版本，最长等待 6 秒；只提示，不切换源码或依赖，查询失败继续构建。`--check-version` 仅检查版本，不需要完整构建工具链；`--skip-version-check` 跳过查询以完全离线构建。自动升级流程尚未实现。

`./build.sh clean` 单独执行，删除整个 `build/`（含缓存、测试产物、模拟器数据和续建记录），保留源码、`required/` 和 `dist/`。不需要 Python、平台工具链或网络；执行前停止构建和使用该目录的模拟器，清理后重新构建。

离线构建无需代理。版本查询和上游维护下载使用调用进程的标准 `https_proxy` / `HTTPS_PROXY`、`no_proxy` / `NO_PROXY`，无内置本地代理地址，不再读取 `DM_PROXY`。维护下载不属于常规离线构建；后者设置 `DM_OFFLINE=1`，依赖缺失时报错而非下载。使用与迁移说明见 [维护工程](../dm-offline/dm/README.md)。

宿主为 macOS arm64；完整 Xcode、Android NDK、OHOS Native SDK、Git、Python >=3.10、Ninja >=1.12、CMake >=3.16.3 使用宿主安装，GN 固定携带。默认及 `--reuse-native` 均预检完整 Xcode、三个 Apple SDK、NDK 和 OHOS Native SDK；复用模式跳过 GN/Ninja/CMake 与维护用 LLVM 检查。缺失、版本或配置问题逐项报告安装/修复方法，不自动安装。

源码锁定 Dart 3.14.2、Binaryen 133 revision `1c0c9f3836e858e01c4f94ac2e5a936d16a6ba1d`，另有 29 份 DEPS 依赖，共 30 份依赖源码归档。`required/sources.lock.json` 保存提交及归档哈希，`required/metadata/upstream.json` 保存版本，`required/metadata/vendor.json` 保存 121 个依赖包的原始路径、离线元数据与文件哈希。依赖源码在 workspace 阶段还原至 `build/vendor/`，required 不重复保存展开副本。当前 `required/offline.json` 索引 237 项输入；维护文件修改后同步其中对应哈希。无全局代理配置修改。

五份 Dart 工具 patch 覆盖 9 个文件，`dart-runtime` 组件另有 OHOS patch 覆盖 3 个 GN 文件和 libc++ ABI patch 覆盖 1 个配置文件；Binaryen 有一份成功退出改返回 patch。补丁严格校验基线、patch 和输入/输出哈希，仅应用到构建副本，不改写原始归档。独立 C++/Dart 适配、生成配置及升级检查见 [patches README](../dm-offline/required/patches/README.md)。源码构建身份记录实际维护代码与 patch 哈希。

Bootstrap 种子当前 99,069,536 bytes，约 94.5 MiB；链接资源为 `required/tools/bootstrap/resources.tar.xz` 与 `resources.json`，构建时解包到 `build/resources/bootstrap/`。资源包含五目标双档 runtime 和十一个原生命令静态库，原生 DWARF 保留；两份重复 platform Kernel 从标准路径恢复，两个未使用的内部头文件不收录。SDK 产品通过 `-link-tools` 构建，不含 `__dm_resources`，直接读取相邻 SDK 数据；产品及用户业务构建不需要维护端 Python/GN。

`dm/tool/offline.dart --out <新目录>` 从当前工程导出无构建/测试产物的离线副本，不依赖外部 projects/toolchains 或独立 SDK 副本。`tool/prepare.dart` 默认使用 `build/native/`，完整构建由 `DM_ROOT` 明确传入。详见 [离线自举](BOOTSTRAP-SDK.md)和[维护工程](../dm-offline/dm/README.md)。

## 公共构建 API 与产物

原版 `dart compile exe` 保持上游契约，不能因复用 dm 公共 API 而继承业务限制；现有策略扩散仍待修复。`package:dm/build.dart` 提供有类型的 `BuildRequest`、`MainBehavior` / `ExportBehavior` 和 `ExecutableEmitter` / `ArchiveEmitter`，独立于 CLI 解析。支持源文件或已链接 Kernel、defines、实验、depfile、recorded uses、三组 flags，以及精确输出/符号路径。`MainBehavior` 可与静态库组合，自定义 host/emitter 可复用公共编译链。见 [行为 API](BUILD-BEHAVIOR-API.md)和[能力审计](EXE-CAPABILITY-AUDIT.md)。

目标为 macOS、Android、iOS 真机、iOS Simulator、OHOS 的 arm64；`exe` 支持 macOS/Android/OHOS，iOS 使用 `c-archive`。五目标双档 runtime 和八套 snapshot 后端默认交付；所有后端运行在 macOS arm64 宿主，OHOS 使用 Linux ARM64 生成后端，iOS Simulator 复用 iOS 生成后端但使用独立链接 ABI。OHOS 的 `Platform.operatingSystem` 为 `linux`，系统 ABI 为 OHOS musl，不使用 Android Bionic。

`dmr` 和公开 `BuildRequest` 自动发现工具链，不接受 NDK/OHOS/Xcode 路径参数；旧 `-ndk`、`-ohos-sdk` 显式报错。Android 先查 `ANDROID_NDK_HOME` / `ANDROID_NDK_ROOT`，再查 `ANDROID_HOME` / `ANDROID_SDK_ROOT` 及默认 SDK 下按数字版本选择的最新完整 NDK；OHOS 查 `OHOS_NATIVE_HOME` / `OHOS_NDK_HOME` / DevEco 默认目录；空值忽略、无效路径回退。Apple 遵循 `DEVELOPER_DIR` / `xcode-select`。维护入口 `build.sh --ohos-sdk` 仍保留可选覆盖；它与产品命令的参数边界不同。完整规则见 [命令规范](COMMAND-LINE.md#工具链自动发现)。

业务静态库包含 AOT、匹配 runtime、C 核心和必要 C++ 支持；不单独交付业务 AOT 库。Profile/Release 均优化，业务 assert 关闭，runtime 保留原生 DWARF；最终链接后 Apple 生成匹配 UUID 的 dSYM，Android/OHOS 生成匹配 build ID 的 `.sym` 后 strip。`dmr build` / API 默认 Release 开启名称混淆、Profile 关闭，可显式覆盖；混淆或请求 debug info 时默认将 Dart DWARF 和可选混淆映射打包为 `.dmsym`。官方 `dart compile exe` / `build cli` 保留其默认行为，精确符号路径使用 raw 格式。

长期分析资料在 `analysis/<程序>/`，配套符号在 `symbols/native/` 与 `symbols/dart/`，日志在 `logs/`，`work/` 成功清理、失败保留。索引按哈希对应最终产物；静态库没有宿主最终链接图，不复制整套 runtime 或临时对象。公共 API 可关闭 `retainAnalysis`，官方临时适配器不保留长期分析物料。SDK 自身分析只进入维护记录；体积分析命令尚未实现。见 [构建分析物料](BUILD-ANALYSIS.md)。

## Kernel pipeline 与常量混淆

公开 `build(..., pipeline: KernelPipeline(...))` 接受有序 `FutureOr<Component> Function(Component, KernelTransformContext)` 阶段，运行于 CFE 常量求值/模块转换之后、VM 全局转换/TFA/裁剪及后端混淆之前。每个程序仅在最终编译执行一轮，签名探测不执行；支持已链接 Kernel、修改或替换 Component，每步验证结构，错误携带阶段名并阻止后端继续。回调按次调用传入，无全局 hook。维护者负责语义、入口/桥接签名和引用关系；独立 AOT 构建驱动需链接相应原生后端。

内置扩展在 `dm/lib/src/pipeline_extensions.dart` 注册。`dmr build/test -pipeline=+constant-obfuscation` 启用，`-pipeline=-constant-obfuscation` 关闭；裸名也表示开启，可重复或逗号分隔，同名最后生效，未知/空名提前报错。Release/Profile 均默认关闭，与后端名称混淆独立。`BuildRequest.pipelineExtensions` 使用同一规则；内置按注册顺序执行，再执行显式阶段，重名拒绝；关闭内置不影响显式阶段。无 CLI 动态插件加载。见 [编译 pipeline](BUILD-PIPELINE.md)。

独立 workspace package `dm_constant_obfuscation` 仅依赖锁定 Kernel API，支持 UTF-16 字符串和字节范围 0..255 的只读/可变列表及相关 typed-data 输入。XOR/xorshift32 掩码默认使用 `Random.secure` 逐载荷 seed，也可用固定 seed 重现。恢复逻辑及 import 关系直接注入 IR，不需业务 runtime package；每个 isolate 惰性恢复并缓存，可变列表每次复制。恢复函数 never-inline，避免调用点折回明文。

支持 strings/bytes 开关、长度下限、库筛选与报告回调。注解、默认参数、switch/模式、const 构造器及相关实例字段、嵌套 const 对象/集合等保持常量语义；不保证转换值与未转换 canonical 常量 `identical`，保留上下文仍可能含明文。混淆可逆，首次恢复与可变列表复制有随长度增长的开销。完整范围见 [package README](../dm-offline/dm/packages/dm_constant_obfuscation/README.md)。

持久报告位于 `<输出>/pipeline/<package>/<程序>/`，由 `context.outputDirectoryForPackage` 提供目录，按程序重建，关闭扩展也清理旧报告；manifest 记录相对路径与 SHA-256。常量混淆输出 `report.json` / `report.txt`，逐 IR 常量叶子或整段字节记录 URI/行列、转换/保留原因与位置精度；嵌套 DAG 使用外围位置，缺失坐标为 null。统计全体和字符串/字节候选两种比例，不含明文/密钥，不统计 SDK 与生成恢复库；不是源码字面量计数或最终明文残留证明。`dmr test` 的有效扩展状态及报告纳入缓存校验、复用和替换。

## 命令、符号与开发服务

原工具统一 `dm <tool> <原参数>...`，SDK 的 dart/dartvm/dartaotruntime/utils 脚本仅转发；专属命令为 `dmr ...`，等价 `dm run ...`，使用单减号选项，透传选项保留原语法。顶层 `dm compile/pub/format/analyze/文件` 别名已移除。支持 `dmr help <命令>` 和命令自身帮助，固定简写为 `b=build`、`t=test`、`g=gen_snapshot`、`a=analyze`、`f=format`。analyze/format 复用官方命令；`dm gen_snapshot` 保留原版 macOS arm64 Release CLI，只有 `dmr gen_snapshot` 解析目标与档位选择。

`dmr symbolize -d <同次构建的.dmsym>` 支持文件、stdin 或 `-text` 输入，默认 stdout，可用 `-o` 原子写文件，`-v` 仅写 stderr。官方 `native_stack_traces` 0.7.0 编入 dm，无外部解码工具、Flutter 或网络依赖；保留原文和未识别帧，支持可选内部帧。必须保留完整堆栈头并选择同次构建的符号包；双方提供 build ID 时校验，不处理 C/C++ 崩溃。用法错误退出 64，IO/符号/解码错误退出 1；禁止覆盖输入及符号文件，包括符号/硬链接别名。

`.dmsym` v1 使用 ZIP32（Deflate/Stored），包含 `manifest.json`、`program.dwarf` 和可选 `obfuscation.json`，记录版本、目标/档位、Dart revision、程序/runtime 身份、最终产物及成员哈希。内存解压校验 CRC、长度、SHA-256、成员及版本，不接受单独 DWARF/JSON；校验和不是签名。符号索引只登记本次实际输出；同名重建替换包，旧零散符号和用户文件不自动删除。SDK 自身也保留 `.dmsym`。

工程命令 create/fix/migrate/doc/info/test、compile 六种公开格式及隐藏 js-dev、CLI build/install/installed/uninstall、run/analyze/全局选项均接入锁定官方 dartdev。run/resident compiler 使用同一个 dm 的内部 frontend-server，Product JIT 缓存拒绝不兼容宿主。analyze 使用官方 LSP，analytics 复用 DartdevRunner 生命周期。官方 `dart test` 保留用户工程 package:test/JIT 流程并启用测试断言。托管包和特殊路径使用 `Uri.file` 避免 URI 转义错误；安装测试隔离 `DART_DATA_HOME` 与 Pub 缓存。

language-server、debug-adapter（含别名）、devtools、development-service、tooling-daemon、mcp-server、compilation-server start/shutdown 均已集成。DevTools UI 2.61.0 / devtools_shared 来自锁定 CIPD revision `85f945ac99379d64d4df6f67d9b011e4cc418e7e`；MCP 固定内置 dart_mcp_server 1.2.2 / dart_mcp 0.5.2。DDS 通过 patch 注入已链接 DTD isolate；其他内部服务运行同一个 dm。SDK snapshot 标准路径为受识别的分派脚本，不释放工具可执行文件。工具覆盖和边界见 [命令规范](COMMAND-LINE.md)及[进程内工具](OFFLINE-AND-SDK-TOOLS.md)。

## C API、宿主与生命周期

公共宿主扩展为 `dm_api.h`，直接配合 Dart 公开 API 管理 VM/isolate。以下 session 规则属于 `internal/dm_session.h` 的工具内部策略：每进程固定一个 AOT 程序、同时一个活动根 session；close 不卸载 VM 或停止宿主循环，同程序可重开，不可逆 `dm_runtime_shutdown` 单独执行。活跃根 isolate 固定在线程，后台子 isolate 由 VM 工作线程调度、归属 session 并在关闭时清理。executor 的 wake/is_current 禁止重入、内联 pump 或阻塞等待；callback 串行，过期 token 安全忽略。

`dm_session_send` 支持 0..32 个位置参数、可空 bool/int64/double/String/Uint8List 和尾部可选参数，返回另支持 void/Future。输入复制，输出借用到 callback 返回；每个已接受请求恰好一次 REPLY，CLOSED 最后。根 isolate 未处理异常通过 `DM_EVENT_UNHANDLED_EXCEPTION`（request_id=0）报告 message/stack，默认 session 继续；请求异常保留在对应 REPLY。

main 经官方 `_startMainIsolate` 启动，不等待无活动端口的 Future；独立 host 等待 Timer/端口/IO 空闲后退出，支持 exit/exitCode，嵌入默认禁止 exit。`standalone.c` 使用内部会话头，切分 `DART_VM_OPTIONS` 后交给内部 runtime 配置；`ArchiveEmitter` 不合入 C main。Profile 首次 session 前可配置进程内 VM Service，URI 含认证 token，session 关闭后服务保留；Release 不支持。六类 RPC 通过不代表完整 DevTools UI 或非空 CPU 采样。业务 runtime 仍拒绝自动启动配套 DDS/DevTools/DTD，SDK 的显式服务命令单独提供。

根 Pubspec 的 `dart_mobile.libraries` 声明顶层/static 路由，签名从 Kernel 推导；不用 exports.json 或手写 parameters/returns，依赖工程声明不自动合并。标准 `executables` 驱动 exe 多入口。dm 专属业务 API 保留普通 FFI 和同程序业务子 isolate；不支持 mirrors、Native Assets hooks、断点、热重载、动态加载另一个 AOT 程序或任意对象/实例/命名参数 C 调用。这些业务限制不得作为原工具入口的统一禁令。Flutter 只参考，字节码后置，不支持 Windows。宿主自行适配平台语言与事件循环，不交付 Kotlin/Swift/JNI/Looper/RunLoop 或 Godot wrapper。详见 [C SDK 设计](C-SDK-DESIGN.md)。

## 测试与后续工作

SDK 维护测试入口在 `dm/test/`，Dart fixtures 和 C/平台宿主分别在 `dm/test/fixtures/`、`dm/native/test/`，无独立示例目录；fixtures 复制到 `--out` 后再执行 Pub/编译。维护测试结果统一进入 `build/`，不随源码导出。默认 tools 已覆盖 Kernel pipeline、选择器/报告、常量混淆、堆栈还原、macOS 子进程路径与各官方命令。Python patches 组包含断点续建、稳定版本查询、宿主预检、资源包与依赖还原回归；版本查询测试使用模拟响应，不访问网络。

`dmr test` 面向用户工程：JIT 调度 package:test/test_core，各套件通过公共 API 编译为独立 AOT 程序，用 loopback TCP 官方协议执行。仅支持 macOS arm64 宿主，assert 关闭、expect 正常。默认 `<工程>/build/dmr-test/`，`current/` 仅保留最新运行信息，`suites/<URI哈希>/` 每个测试文件仅一版；内容/传递依赖/配置/工具链/档位/扩展状态决定缓存，命中仍执行测试。损坏或失效重编译覆盖，删除源测试回收，输出目录锁串行，临时目录执行后清理；不支持 coverage、浏览器、断点或预编译输入。

手动重跑默认验收时，从离线根目录令 `DM_SDK` 指向已发布 SDK，执行 `"$DM_SDK/bin/dart" run build/workspace/test/run.dart --out build/tests/recheck`；Android/iOS 模拟器、应用和 OHOS 设备执行需显式选择。`verify_offline.dart` 检查禁网、空 Pub 缓存与禁止 SDK helper 执行下的自举，`--forbid-read` 可指定外部禁读目录。纯 Python 源码完整性入口为 `python3 -B dm/test/source_integrity.py`。具体操作见 [测试说明](../dm-offline/dm/test/README.md)。

仍待完成：自动上游升级流程、体积分析命令、iOS/16 KiB/OHOS 真机范围验证，以及带版本/大小的原生命令函数指针表。后者计划替代 NativeCommands 的 `DynamicLibrary.process()` / dlsym，减少内部符号导出；业务 FFI 的显式名称导出仍保留。上述项目不能因已有交叉构建或模拟器通过而计为完成。

2026-12-03 后续决定：用户要求统一使用 Flutter 的 libc++ ABI 形式，且必须回写 dm 离线构建流程。两份 __config_site 的唯一有效宏差异为 namespace，ABI_VERSION 均为 1。dm 已新增正式 runtime patch 0007 将 _d 改为 __fl，prepare.dart 输出 bundled_cxx_abi，reuse-native 校验配置并拒绝旧 bootstrap；FM 撤除 0012 的 _d 配置路径并校验新成品 __fl/v1。此 ABI 变更需要显式生成新 dm 产品，旧 dist 不改写；FM 仍不得自动重建 dm。REVIEW-002 前端 platform 行为问题尚未授权，保持未修改。

本次 FM 另存 0012-single-boringssl-provider.patch 和 0013-dm-android-unwind-link.patch，分别移除目标 Engine 重复 BoringSSL 实现、显式引用固定 NDK 的 arm64 libunwind。最终 Android/iOS Release 动态库均在禁网沙箱链接成功，三个关键 VM API 各定义一次；记录见 fm-offline/build/metadata/engine-final-abi.json。无本任务构建进程继续运行。

OHOS 补充验收（2026-12-07）：本次候选 SDK 在 HarmonyOS 6.1.1 / emulator 6.1.0.126 arm64 模拟器中通过公开扩展 API 的 12 个独立应用进程用例（Release/Profile 各 6 个），21 项编译/链接/应用驱动检查，以及原 runtime 的 18 项检查（含 4 个业务/FFI App 用例和 Profile VM Service RPC）与 53 项可执行文件检查（另有 1 条设备清理记录）。应用处于 normal_hap、SELinux Enforcing，不修改安全策略。产品代码/runtime 不需额外修改；新增回归使用 `verify_extension_api.py --target ohos-arm64 --ohos-device ...` 和 `verify_ohos_app.dart --extension-api`。报告位于 `dm-offline/build/tests/extension-api-implementation/ohos/`，应用已卸载，中间归档已清理；不代表 OHOS 真机验收。
