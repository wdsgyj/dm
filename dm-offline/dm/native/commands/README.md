# dm 原生命令模块

所有命令代码静态链接到 dm。Dart 前端调用当前 isolate 中的 Dart 函数；C++ 工具入口以 C ABI 导出。dm 专属构建直接调用可返回后端；原版 `dart compile exe/aot-snapshot` 启动同一个 dm 可执行文件的子进程，在宿主 VM 启动前调用已链接原版 gen_snapshot CLI，保留其完整参数解析、默认值及终止语义，不释放独立工具可执行文件。R02 回归曾发现可返回后端在额外 strip/debug/VM 参数组合下产生异常 ELF，因此原版入口不再复用该定制 parser。

Dart AOT runtime 与 gen_snapshot precompiler 使用互不兼容的 VM 编译配置。每个原生后端先合为一个可重定位对象，再将除命令入口以外的已定义符号本地化，隔离 VM 全局变量与 API。最终链接前必须验证重复符号隔离和运行，不把普通 main 重命名等同于完整集成。

默认八个 AOT 模块是 macOS/Android/iOS/Linux ARM64 × Profile/Release；Linux ARM64 模块用于 OHOS，默认构建和链接，不需要启用参数。所有模块都是 macOS arm64 宿主机器码。`dmr gen_snapshot --target=android-arm64 --runtime-mode=release ...` 选择生成配置；默认 macos-arm64/release，ios-simulator-arm64 复用 iOS 后端，最终链接使用独立 Simulator ABI。`dm gen_snapshot ...` 直接进入原版 macOS arm64 Release CLI，参数、帮助及错误行为全部由上游处理；选择参数仅由 `dmr gen_snapshot`（`dm run gen_snapshot`）解析。每个模块分别导出可返回、可重复调用的编译入口，以及宿主 VM 启动前执行的原版 CLI 入口。

`build_backend.py`、`build_jit_command.py`、`build_runtime_command.py`、`build_wasm_opt.py` 仅用于维护原生链接输入。产品构建和离线 Dart 自举不需要 Python。`macho.py` 同时清除 public entry 的 Mach-O N_PEXT 位，否则仅改符号名字并不能让进程内 FFI 查找该入口。

JIT 模块隔离内部符号，以优化的非 Product 配置静态嵌入原版 platform/core/Kernel service，支持源码 isolate、反射、VM Service 和调试。原生 dartvm 入口在 VM 启动前分派，Dart 工具侧通过 execv 同一 dm 切换，避免两份活动 VM；dartaotruntime driver 复用 dm 的 AOT runtime。目标 AOT runtime 的档位和 ABI 保持不变。`rebuild_jit.py` 支持从锁定物料单独恢复模块，`--reuse-native` 也会执行它；更改脚本/vendor 元数据会使续建原生凭据失效。详见[能力边界](../../../../docs/ORIGINAL-TOOL-CONTRACT.md)和[R11 状态](../../../../docs/JIT-CAPABILITY-STATUS.md)。Binaryen 保留上游实现，只在生成副本中将 wasm-opt 成功路径的 quick-exit 改为返回，让 Wasm 编译流程可以继续并优化后续模块。错误/help 等原工具终止语义用于终端命令，不是通用可恢复库 API。

上游修改集中在 离线工程根目录的 `required/patches/`。Binaryen 的成功返回适配通过正式 patch、基线和输入/输出 SHA256 校验应用，不再使用内联字符串替换。详见该目录 README 的升级清单。

R07：SDK 服务 snapshot 通过 C host 的规范路径校验选择静态链接的 dm snapshot；AOT driver 的 `0008` 可选回调（缺省为空）只提供数据/指令指针，原版 runner 负责解析前置 VM/运行选项、初始化唯一的宿主 AOT VM、启动及退出。普通外部 AOT 文件不进入此回调。Dart 已启动后解析到 SDK 服务时使用 `execv` 替换为同一个 dm 的原版 AOT runner，保留 PID/stdio/环境，不在现有宿主 VM 上启动第二个服务 VM。LSP/前端进程工厂完整传入上游 runner 参数，不再假设 snapshot 一定是参数列表的首项。此适配没有更改 dm 公共 runtime C API 或目标 runtime。
