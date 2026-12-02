# dm 原生命令模块

所有命令代码静态链接到 dm。Dart 前端调用当前 isolate 中的 Dart 函数；C++ 工具入口以 C ABI 导出，直接调用，不释放可执行文件或启动工具子进程。

Dart AOT runtime 与 gen_snapshot precompiler 使用互不兼容的 VM 编译配置。每个原生后端先合为一个可重定位对象，再将除命令入口以外的已定义符号本地化，隔离 VM 全局变量与 API。最终链接前必须验证重复符号隔离和运行，不把普通 main 重命名等同于完整集成。

默认八个 AOT 模块是 macOS/Android/iOS/Linux ARM64 × Profile/Release；Linux ARM64 模块用于 OHOS，默认构建和链接，不需要启用参数。所有模块都是 macOS arm64 宿主机器码。`dmr gen_snapshot --target=android-arm64 --runtime-mode=release ...` 选择生成配置；默认 macos-arm64/release，ios-simulator-arm64 复用 iOS 后端，最终链接使用独立 Simulator ABI。`dm gen_snapshot ...` 直接进入原版 macOS arm64 Release CLI，参数、帮助及错误行为全部由上游处理；选择参数仅由 `dmr gen_snapshot`（`dm run gen_snapshot`）解析。每个模块分别导出可返回、可重复调用的编译入口，以及宿主 VM 启动前执行的原版 CLI 入口。

`build_backend.py`、`build_jit_command.py`、`build_runtime_command.py`、`build_wasm_opt.py` 仅用于维护原生链接输入。产品构建和离线 Dart 自举不需要 Python。`macho.py` 同时清除 public entry 的 Mach-O N_PEXT 位，否则仅改符号名字并不能让进程内 FFI 查找该入口。

JIT 模块隔离自己的 VM；dartaotruntime driver 复用 dm 的 AOT runtime。Binaryen 保留上游实现，只在生成副本中将 wasm-opt 成功路径的 quick-exit 改为返回，让 Wasm 编译流程可以继续并优化后续模块。错误/help 等原工具终止语义用于终端命令，不是通用可恢复库 API。

上游修改集中在 离线工程根目录的 `required/patches/`。Binaryen 的成功返回适配通过正式 patch、基线和输入/输出 SHA256 校验应用，不再使用内联字符串替换。详见该目录 README 的升级清单。
