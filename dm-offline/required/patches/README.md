# 上游补丁

上游代码修改统一集中在此目录；不要在构建脚本中用字符串替换隐藏源码修改。
`manifest.json` 记录组件的固定提交、按应用顺序排列的 patch，以及补丁文件和修改前后源码的 SHA256。

| 组件 | 当前基线 | 源码修改 |
| --- | --- | --- |
| Dart SDK | 3.14.2 / `00891b1a251ec6b56a9819c6e2fedad7a9de5372` | 五份 Dart 工具宿主适配 patch：SDK 定位、LSP 工厂、doc 完成等待、DDS 托管 DTD、CLI bundle、run/resident 构建器与 Kernel 内存扩展点 |
| Binaryen | 133 / `1c0c9f3836e858e01c4f94ac2e5a936d16a6ba1d` | 一份 patch，将 wasm-opt 两条成功路径的 quick-exit 改为返回 |
| Dart runtime GN | 同一 Dart SDK 提交 | `0005`：OHOS 工具链、Linux ARM64 macOS 交叉宿主选择、PIC 与 musl libc++，以 `dart-runtime` 组件应用 |
| Dart SDK 其余构建依赖 | `sources.lock.json` | 当前没有发现源码修改；离线归档与工作目录逐文件核对 |

Binaryen 原先在 `build_wasm_opt.py` 中用 `.replace()` 改写生成副本。现在从本目录应用正式 patch。
第一条成功路径已有 `return 0`，删除其前面的 quick-exit；第二条路径改为 `return 0`。
错误、help 等终止进程的行为保持上游语义；它不是可恢复错误的通用优化器 API。

## 应用与检查

在离线工程根目录，只检查补丁适用性：

```sh
python3 required/patches/upstream_patches.py \
  --component binaryen \
  --source build/native/projects/upstream/dart-sdk-stable/third_party/binaryen/src \
  --revision 1c0c9f3836e858e01c4f94ac2e5a936d16a6ba1d --check
```

将 `--check` 换成 `--out build/native/work/binaryen-patched` 可生成仅包含修改文件的稀疏副本。
它不是完整源码树，未修改的头文件仍取自原树。维护构建脚本自动调用同一入口。
脚本先检查提交声明、patch 哈希、完整原文件哈希和所有 hunk，再检查结果哈希；任一不匹配即失败。
不在原始源码树应用、不接受已应用过的输入，也不使用自动三方合并。

本目录位于 `required/patches/`，完整构建将其复制到 `build/native/projects/patches/` 后使用。
`sources.lock.json` 与补丁基线必须一致；`offline.json` 记录初始文件哈希。
`build/metadata/source-build.json` 记录实际原生维护代码和 patch 文件哈希；修改或增删 patch 会使 `--resume` 的命令归档复用失效。
`--reuse-native` 仍使用锁定的预构建库，因此验证补丁效果必须执行默认的完整源码构建。

## 其他适配位置

以下行为保持在独立维护代码中，不属于上游源码 patch：

| 类型 | 位置 | 升级检查重点 |
| --- | --- | --- |
| SDK 构建配置、工具链链接、包映射 | `dm/native/runtime/tools/prepare_upstream.py`、`build_apple_runtime.py`、`build_android_runtime.py` | DEPS、GN 参数、Xcode/NDK 接口；生成 gclient_args/package_config/编译器戳文件 |
| 可选独立 snapshot 工具的链接参数 | Apple/Android 脚本的 `--gen-snapshot` 分支 | 只修改生成的 Ninja，将静态 libc++ 链接形式换为宿主系统 libc++，移除宿主链接器不支持的 ICF 参数 |
| 原生命令 GN 扩展、C++ bridge | `dm/native/commands/` | 在 SDK 树新增独立 `runtime/dm_host`、`dm_jit`、`dm_driver` 目标，没有替换上游 tracked 文件；依赖私有 C++ 接口，需要随版本检查 |
| Mach-O 对象符号隔离、main 重命名 | `dm/native/commands/macho.py` 和各模块构建脚本 | 操作生成对象，不修改源码 |
| 进程内 Wasm IO 适配 | `dm/lib/src/web_compilers.dart` | 通过继承并覆盖 runWasmOpt 调用链接函数；需检查上游 IO 协议变化 |
| Dart VM 私有接口适配 | `dm/native/runtime/core/src/dart_adapter.cc` | 独立 dm 实现，需检查私有 API/ABI 变化 |
| 离线 Dart 包元数据 | `dm/tool/offline.dart` | 原样复制 lib/bin；pubspec 删除 workspace/resolution/dev_dependencies/overrides，根工程生成 path overrides；Dart 实现修改统一由本目录正式 patch 应用；开发服务依赖闭包与 DevTools Web 资源也随离线归档锁定 |

本次核对的是当前工作目录、锁定源码归档和依赖来源清单，不把修订标记文件当作源码未修改的证明。
可重复校验入口为 `dm/test/upstream_patches.py` 和 `dm/test/source_integrity.py`；不保留历史验收文件。

## 更新上游版本

1. 更新 `required/metadata/upstream.json`、依赖锁和源码归档，保留未经修改的上游输入。
2. 对照上述适配清单检查 API/GN/链接行为；先尝试在新源码副本运行 `git apply --check`。
3. 逐份审查并重新生成必要 patch；更新 manifest 的 revision、patch 哈希和修改前后完整文件哈希。不要只改哈希跳过差异审查。
4. 执行 `upstream_patches.py --check`。重新导出离线工程，确认源码锁与补丁基线匹配。
5. 默认从源码构建，重新执行工具/AOT/FFI/跨平台验收；更新 bootstrap 归档和种子后再分发。版本切换不要用 `--reuse-native` 验证新源码。


## Dart 工具宿主适配

`dart-sdk/0001-embedded-dartdev-host.patch` 只修改三个 Dart 文件：

- dart2native/sdk.dart 允许宿主显式提供 SDK 目录，dm SDK 中的 Dart 进程入口定位到 bin/dart。
- dartdev/src/lsp_analysis_server.dart 提供默认进程工厂注入；显式传入的实例工厂仍优先，标准 SDK 保持原默认行为。
- dartdev/src/commands/doc.dart 在命令返回前等待文档生成；保留进度和失败状态，防止宿主提前关闭资源。

vendor_sources.py 先校验全部原始源文件哈希，再由 upstream_patches.py 对临时副本应用正式 patch。
原始归档与 vendor.json 的原始源文件哈希不改成 patched 内容。输出只写入 build/vendor，未修改文件仍按原内容恢复。

`dart-sdk/0002-linked-tooling-services.patch` 为 DDS 的 DTD 启动增加可注入的 isolate factory。默认路径与官方 SDK 一致；dm 注入已静态编译的 DTD 入口，使 DevTools/DDS 可在 AOT host 内启动服务而无需 `Isolate.spawnUri` 加载外置 snapshot。

`dart-sdk/0003-linked-cli-bundles.patch` 在官方 BuildCliSubcommand 注入可选构建器与目标检查入口，使 build cli 与 install 共用 dm 的静态 AOT/runtime 输出。未注入时保留上游流程；不修改原归档，不开启 Native Assets hooks。

`dart-sdk/0004-linked-run-compiler.patch` 为 ExecutableCompiler 提供 frontend 进程启动器、缓存旁路和宿主兼容标记，为 generate_kernel 提供 resident 服务启动器，为 ResidentFrontendServer 提供最终编译参数注入。dm 的包执行和常驻服务均调用同一个 dm 的 internal 入口，使用匹配的 Product Kernel、关闭反射；未注入时保留标准 SDK 行为。

OHOS 的 `dart-runtime` 组件只修改生成的 native 源码树中的三个 GN 文件。
`prepare_upstream.py` 校验补丁输入/输出哈希后应用，锁定源码归档与 Dart vendor 副本保持独立。

`dart-sdk/0006-kernel-pipeline.patch` 为 VM 前端增加逐次调用传入的 `Component → Future<Component>` 可选回调，在 CFE 之后、全局转换/TFA之前运行；不使用全局可变 hook。支持替换 Component，按URI重建已加载库过滤集合，并废弃转换前的类型/继承缓存。未传回调时保留上游行为。只修改 `pkg/vm/lib/kernel_front_end.dart`，原始vendor哈希/归档保持不变。
