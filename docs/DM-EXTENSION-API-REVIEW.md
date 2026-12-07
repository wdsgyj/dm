# DM 宿主扩展 API 设计 Review

日期：2026-12-07。对象：[设计 v1](DM-EXTENSION-API-DESIGN.md)、[公共头文件](../dm-offline/dm/native/runtime/core/include/dm_api.h) 和 [C 宿主示例](proposals/dm_api_usage.c)。保留设计审查记录，新增实现验证结果。

## 已在稿内解决的问题

| 编号 | 原始风险 | v1 的处理 |
| --- | --- | --- |
| D01 | 只把 dart_adapter 改名会把 session、C++ 类型与业务约束公开 | 按独立宿主扩展重新定义 C ABI；contexts 仅持有扩展资源，上层保留 session/RPC/pump 策略 |
| D02 | Native Assets 在标准库初始化后才安装 | 单独 G 阶段，必须早于任何 Dart 执行；core primitive 本身就会执行 Dart，不允许先 core 后 assets |
| D03 | DM 需要私自占用 Dart user data slot 才能保存相对资源基址 | 使用扩展层独立 group registry；host data 原样保留，推荐外层组合自己的 AppGroupData/AppIsolateData |
| D04 | shutdown 与 cleanup 混用，失去 isolate 后删除 persistent handle | 两阶段通知明确区分：shutdown 有 current isolate、内部 scope；cleanup 不调用 Dart，仅消耗 native context |
| D05 | 服务创建返回 NULL，host 不知道 callback data 是否已被接管 | 创建结果额外给出 callback_data_transferred，失败时也有效；已转移的数据仅由 callback 链释放 |
| D06 | 自动拼接 host callback 其实会覆盖/丢失原回调 | ApplyVMDefaults 只填完整缺失的 file quartet/entropy；VM hooks 显式 opt-in；提供 callback 兼容函数供 host 自行组合 |
| D07 | file 回调只补一半，stream 来自不同实现 | quartet 全空才填默认，全有则保留，部分填写拒绝；失败时 params 不变 |
| D08 | DM 不调用 Dart_Cleanup，却声称能自动识别 VM 是否已退出 | CleanupEmbedder 接受明确的 host disposition，并承认不能证明所有外部直接调用；失败保留 IO |
| D09 | 服务在 Dart_Initialize 内创建，却依赖“VM 初始化返回后”的 hook | 服务 helper 只要求环境 ready 和合法 create_group 阶段，不要求后置 hook 已注册 |
| D10 | NULL native library handle 在某些平台是合法 process 查询标记 | NativeLibrary 使用有所有权的 DM wrapper；以错误字符串返回值是否为 NULL 判定成功，避免原生 NULL 句柄歧义 |
| D11 | 依赖“重试安全”的表述掩盖初始化后的半成品 | 参数预检失败不修改；修改标准库后的失败终结该 isolate；native context cleanup 消耗指针且不承诺重复释放安全 |
| D12 | 当前 core 不支持的 JIT 路径被新函数名伪装为支持 | 保留 kernel 服务原型，能力位反映实际产物；未实现/未编入时按 Dart 约定返回不支持的错误字符串，实施需单独验收 |
| D13 | 现有退出 hook 的 private Process::SetExitHook 被遗漏 | 新增 SetExitHook，保留 standalone 的临时目录/depfile 动作；文件系统操作与业务策略留在上层 |
| D14 | 与现有头文件 enum/宏撞名 | 不新增扩展层状态码；版本名为 DM_API_VERSION_*；原头文件 ABI 不被本稿修改 |
| D15 | child 失败时新 context 尚未交给 VM，普通 cleanup 无法处理 | 新增 AbortIsolateInitialization：在失败 callback 返回前、当前 isolate 有效时释放未交付的 persistent/native 资源；不负责真实 VM shutdown |
| D16 | 把服务名一律按绝对 URI 验证，导致服务 context 无法创建 | 明确允许 vm-service/kernel-service 两个保留名，并校验角色及 creation 数据与 group 配置一致 |
| D17 | 以扩展为名引入平行错误机制，迫使 host 维护两套判错与释放逻辑 | 移除扩展层状态码及专用错误释放函数；native 接口复用 Dart_Initialize/Cleanup 的 char* + free，Dart 操作复用 Dart_Handle/IsError/GetError/NewApiError，callback 保留上游 ABI |
| D18 | 删除状态码后，正常 URI 长度查询和无监听状态变成只能解析错误文本 | 长度查询成功返回所需大小；无监听成功且 required=0；实际缓冲区不足才返回错误，required 仍有效，第二次查询需处理变化 |

## 源码核对发现的实施前重点

### V01：child 初始化失败的公开说明与 VM 实现并不完全一致

锁定的 `runtime/include/dart_api.h` 对 Dart_InitializeIsolateCallback 的说明同时出现“callback 负责 shutdown”和“失败后 VM terminate”的文字。实际 `runtime/lib/isolate.cc::RunLightweight` 在 callback 返回 false 后执行 `FailedSpawn` 和 `Dart_ShutdownIsolate`；仅在 callback 成功后才设置 child callback data。

另一个 `Isolate_create_` 入口的失败路径没有相同形式的外层 shutdown。这要求实现时按实际支持的入口分别核对，不能把 callback 中直接 Dart_ShutdownIsolate 当作跨路径通用解法，也不能假设失败后 callback data 会进入 cleanup。

v1 使用 AbortIsolateInitialization 处理尚未交付的 DM context；真实 isolate shutdown 仍必须由一个明确 owner 执行。未来 child adapter 测试必须包含“分配 native context 后、core 初始化后、builtin 初始化后”三个注入点以及 data 尚未转移的情形。现有 root-only 示例刻意不演示一个尚未验证的 child 失败 adapter；完整实现不能因此省略 child 功能。

这不是本轮对上游的修复建议，也没有修改 VM。它是实施前需要与用户一起确定的 callback 适配边界。

### V02：现有上游服务 helper 不能直接套壳满足全部契约

`runtime/bin/dart_embedder_api_impl.cc` 的 CreateVmServiceIsolate/FromKernel 在公开创建 group 后进入 scope 并执行 VmService::Setup。其失败分支直接返回 NULL，没有在该分支显式退出 scope/isolate 或关闭已创建 isolate；它也没有给 caller 暴露“创建 group 后、执行服务 Dart 代码前”安装 resolver 的插入点。

因此 DM helper 要实现本稿的 Native Assets 顺序、scope 平衡、失败 shutdown 和 transferred 位，必须在 DM 适配实现内部组织这些步骤，不能盲目调用上游 helper 后根据 NULL 推断状态。上游实现可以参考，公开原型与源码无需更改。所有 private 依赖仍只能位于 DM 扩展实现内。

### V03：公开创建 group 返回 NULL 的 data 释放需要固定源码证据

当前 `runtime/vm/dart_api_impl.cc::Dart_CreateIsolateGroup` 仅在成功返回 isolate 后设置 initial_spawn_successful；`runtime/vm/isolate.cc` 的 group shutdown 仅在该标记成立时调用 group cleanup。创建过程中早期失败的 isolate cleanup 可能收到 NULL isolate data，host callback 必须容忍这种组合。

本稿服务 helper 的 transferred=false 语义建立在这一当前版本行为上；升级 Dart 后需要重新审查。示例中的未转移数据释放只适用于这条已锁定路径，不能未经核对推广到所有 Dart 创建/加载 API。

### V04：全局进程环境与已有 Flutter owner 的复用

本稿只有一个 process-global embedder，完整 InitializeEmbedder 面向尚未创建 VM 的独立宿主。HOST_INITIALIZED ICU 只表示同一 ICU 实现的数据已经由 host 正确注册；它不代表接管整套 Flutter IO/VM。

现有 Flutter 的初始化仍由 Flutter 负责。将扩展层中的一部分在已有 Engine 内开放，需另行明确哪些资源是借用、哪些资源由 DM 负责，以及如何避免重复 InitOnce/Cleanup；本稿不承诺直接调用完整初始化即可接管已有 Engine。

### V05：无法从 void callback 取得不存在的写失败信息

上游文件 WriteFile callback 返回 void，当前默认实现仅 assert WriteFully 的结果。DM 不能通过更换函数名让 VM 获得 recoverable I/O error。v1 暴露相同 ABI 和明确限制，使用者可替换整套 file callback。

## 原型级验证

验证对象为 docs 下的草案与 root-only 示例，不链接任何新 DM 实现，不编译或替换 SDK/VM/Engine。

- C11 与 C++17 的 `-fsyntax-only` 检查。
- 文件/熵源、service stream、embedder information、isolate shutdown/cleanup/group cleanup 直接赋值给上游 callback typedef，无强转。
- 仅包含草案头文件、包含两次，以及与内部 internal/dm_session.h 共存的 C/C++ 解析。
- 文档中每个公共函数有说明；重复原型与 header 参数类型/名称一致。
- 检查扩展层已无自有状态码/专用错误释放声明，native/Dart_Handle/callback 的错误边界明确。
- git diff --check。

上游头文件中有若干空参数列表 `fn()` 声明，会触发严格 C 的 strict-prototypes 警告；验证将 SDK 头文件目录标记为 system include，不修改上游头文件，也不关闭草案自身的警告。

设计阶段的声明验证已由实现阶段的真实链接/运行验证补充。DM 扩展实现已经接入构建，原 session ABI 移为内部头文件。V01 支持的同组 spawn/run 路径完成三阶段失败注入；V02 服务创建由扩展实现组织 Native Assets、VmService setup、scope 退出与所有权转移；V03 callbacks 对 NULL data 保持容忍；V04 完整初始化仍用于独立宿主；V05 沿用上游 void callback 限制。

公开 API 120 项（含远端清理）、原初始化 49 项、移动端 203 项、构建 API 35 项及禁网 SDK CLI 6 项通过；Dart analyze 无问题。交付头文件的真实链接检查确认不会带入 session 实现。汇总记录见 `dm-offline/build/tests/extension-api-implementation/verification.json`；候选 SDK 保存在该目录 sdk/，本次不覆盖 dist，也未宣称完成全新离线自举及发布验收。OHOS 后续已补充 arm64 模拟器 12 个公开 API 用例，普通应用域/SELinux Enforcing，证据位于该目录 ohos/public/application/verification.json。未声明 iOS/OHOS 真机运行通过；当前 AOT 静态库没有新增 JIT/kernel service 能力。

## 已采用的设计选择

1. 接受两个显式 context 类型及其创建/销毁协议，换取 host 完整保留 Dart callback data 控制权。
2. 接受 CleanupEmbedder 的显式 VM disposition；也可以将来增加一套可选的托管 VM 生命周期便利层，但不替代直接 Dart API 用法。
3. 当前 38 个函数包含细粒度文件 callback 和库加载辅助；实现阶段可按模块组织，不能把基础进程初始化拆成要求 host 猜测顺序的多个内部开关。
4. 原型覆盖 kernel 服务开放方向，当前 AOT 行为迁移与真正 JIT embedder 实现分开验收；V01 的失败 callback owner 是 child 路径实现前的重点。

OHOS 补充验收（2026-12-07）：本次候选 SDK 在 HarmonyOS 6.1.1 / emulator 6.1.0.126 arm64 模拟器中通过公开扩展 API 的 12 个独立应用进程用例（Release/Profile 各 6 个），21 项编译/链接/应用驱动检查，以及原 runtime 的 18 项检查（含 4 个业务/FFI App 用例和 Profile VM Service RPC）与 53 项可执行文件检查（另有 1 条设备清理记录）。应用处于 normal_hap、SELinux Enforcing，不修改安全策略。产品代码/runtime 不需额外修改；新增回归使用 `verify_extension_api.py --target ohos-arm64 --ohos-device ...` 和 `verify_ohos_app.dart --extension-api`。报告位于 `dm-offline/build/tests/extension-api-implementation/ohos/`，应用已卸载，中间归档已清理；不代表 OHOS 真机验收。
