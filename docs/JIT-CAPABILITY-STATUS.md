# 当前宿主 JIT 能力

更新：2026-12-04。R11 已在维护源码与 build 候选中恢复宿主 JIT 的运行时源码前端、反射、VM Service 和调试能力。R11 专项候选 `dm-offline/build/tests/r11-maintenance/sdk`，验证与 SHA-256 见 [R11 汇总](../dm-offline/build/tests/r11-maintenance/verification.json)；尚未进入 dist 发布版。R13 已在维护源码按原 native driver 修正参数/直接文件/环境边界；候选及验证见 R13 汇总。R12 底层缺口与 R14/R15 仍按[问题列表](ORIGINAL-TOOL-ISSUES.md)分别处理，不能据此宣称全量原版兼容。

## 构建与生命周期

宿主 JIT 使用原 GN release 配置：优化开启、Product 关闭、C++ Debug 关闭，启用原版调试器/VM Service/Perfetto，静态嵌入锁定 SDK 的非 Product platform、Kernel service 和 core snapshot。它与移动端 AOT runtime 的 Release/Profile 档位无关。没有新增目标 Debug runtime，没有修改 Dart VM 源码、业务 C API、ABI 或 Flutter 平台范围。

dartvm 在 AOT 工具 VM 启动前分派；dart 的直接文件路径按原 native driver 绕过 Dartdev，run/test 完成原版包解析与 hooks 后用 execv 替换同一进程进入 JIT。保持 PID、stdio、环境，避免两份活动 VM 同时存在。JIT 自己编译源码、加载 isolate 和处理调试选项，不再经包装层强制 Product/no-support-mirrors 或拒绝服务选项。

JIT snapshot 使用原版训练命令及其依赖服务，不再先手工编译 Kernel。0011 只为 JIT 训练子进程与 DAP 默认启动提供默认关闭的宿主入口适配，原 parser、参数、校验和显式 customTool 保留。普通运行缓存升级 v3；旧 v1/v2 缓存失效。

## 专项验证

| 能力 | 验证内容 |
| --- | --- |
| 反射与断言 | dartvm、dart file、run file/package、Kernel、JIT snapshot 实际访问反射字段并执行 assert |
| 源码 isolate | 源码/Kernel/JIT snapshot 父 isolate 动态加载 .dart，包依赖、传参、错误传播 |
| VM Service | 原生服务启动、Service.getInfo、isolate 发现、暂停、源码断点、单步、帧内表达式求值 |
| 热重载 | 修改磁盘源码并 reloadSources，已运行 isolate 的求值与随后输出均变更 |
| 性能分析 | 获取非空 CPU 样本和应用 Timeline.timeSync 事件 |
| DAP | 默认 launch 设置真实源断点并读取栈/求值；attach 到真实 JIT 并发现线程 |
| DDS | VM 默认自动启动现有 SDK dispatcher，调用 DDS 专有版本 RPC |
| 原行为回归 | 编译契约、原选项、hooks/Native Assets、run/analyze、服务协议；详见汇总记录 |

默认 tools 包含 verify_jit_capabilities.dart。测试禁止外部网络，VM/DAP/DDS 使用本机回环；主要测试还禁止独立 SDK 工具名执行，自动 DDS 单独允许已有的 dartaotruntime shell 入口，仍执行同一 dm。

## 历史基线

此前 R05 候选的[十九次探针](../dm-offline/build/tests/jit-capability-review/verification.json)发现 Product JIT 无服务、Isolate.spawnUri 缺源码前端、源码入口禁用 mirrors，但 Kernel/快照/包缓存的基础反射可用。R11 以这些真实缺口为范围；旧 R09 候选在新增反射回归上仍会失败，证明该测试能识别修复前行为。现有 R07 Profile AOT 服务测试继续保留，R11 另验证真正的宿主 JIT。
