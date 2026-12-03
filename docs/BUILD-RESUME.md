# 离线构建的断点续建

在 `dm-offline/` 下运行：

```sh
./build.sh --resume
# 同时使用已验证的原生归档构建模式
./build.sh --resume --reuse-native
# 完全离线续建，不查询上游稳定源码版本
./build.sh --resume --skip-version-check
```

源码稳定版查询只提示，不改变构建输入；新版通知不会触发版本切换。默认查询失败不阻断续建，也可以用 `./build.sh --check-version` 仅检查版本。详见[离线工程说明](../dm-offline/dm/README.md)。

`--resume` 按内容校验阶段记录，复用输入和产物均未变化的成功阶段；失败、未完成、产物缺失或发生变化的阶段重新执行。没有记录的旧构建需要保守执行一次，建立新的记录，不能仅凭文件存在判定成功。

不带 `--resume` 的构建仍要求从新构建目录开始。运行 `./build.sh clean` 删除整个 `build/`，或移走该目录，都会失去续建状态，已发布的 `dist/` 不受影响。`clean` 单独使用，不查询版本或检查工具链；执行前停止构建和使用该目录的模拟器。`--reuse-native` 决定原生代码的来源，`--resume` 决定是否复用当前构建中的成功阶段；两者可以组合。

## 阶段与失效规则

| 阶段 | 主要输入 | 可复用产物 |
|---|---|---|
| vendor | 源码锁、包元数据、patch、还原脚本 | `build/vendor/` |
| bootstrap | 资源归档、清单、解包脚本 | `build/resources/bootstrap/` |
| workspace | 维护源码、workspace 生成器、包元数据 | `build/workspace/` 和包映射 |
| Stage1 | 编入 dm 的 Dart 源码、种子、bootstrap 资源、宿主配置 | `build/stages/stage1/` |
| native | 原生源码及维护脚本、源码锁、patch、资源准备代码、工具链 | 原生构建证明和 `build/resources/rebuilt/` |
| Stage2 | 工具源码、Stage1、新原生资源、宿主配置 | `build/stages/stage2/` |
| SDK | 工具源码、Stage2、资源、vendor、组装脚本 | `build/sdk/` 和 `build/metadata/sdk/` |
| 各验收组 | 精确 SDK 身份、该组测试及依赖、宿主配置和命令 | `build/tests/default/<组>/` |
| 发布 | SDK 构建身份、源码基线、验收记录、打包脚本 | `dist/<日期时间>/dart-sdk/` |

每次都重新执行宿主工具和离线输入检查，以及 `source` 源码完整性验收。其余默认验收组为 patches、smoke、tools、aot、layout、minimal、ohos，分别记录成功状态；某组失败后，已通过且未失效的组可复用。构建调度使用与 `test/run.dart` 相同的八组默认验收入口，汇总仍写入 `build/tests/default/verification.json`，发布门禁仍要求全部默认组通过。

修改 `dm/test/verify.dart` 只改变 AOT 验收逻辑时，会更新 workspace、重新检查源码完整性并重跑 AOT；Stage1、native、Stage2、SDK 和未受影响的验收组可复用。工具 Dart 实现变化会使编入该实现的产物失效；原生输入或宿主工具链变化则按各阶段输入重新判断。后续阶段依据实际产物内容判断，重做上游不等于无条件重做所有下游。

验收复用的是同一 SDK、同一测试实现和配置已经通过的记录；不代表再次执行了其中的测试。需要强制独立重跑测试时，可使用 `dm/test/run.dart` 并指定新的测试输出目录，见[测试说明](../dm-offline/dm/test/README.md)。

## 完成记录与文件检查

阶段记录保存在 `build/metadata/resume/`，每个阶段包含输入内容、输入 SHA-256、成功标志和输出索引。文件按 SHA-256、可执行权限、符号链接目标及目录清单检查；不使用 mtime 判定内容未变，新增、删除和损坏文件都会使对应记录失效。测试代码、报告与其他验收物料也参与对应组的检查。

执行前先原子写入未完成状态，成功后再原子写入完整记录。失败或中断不会留下可命中的成功标志。已有成功组的记录保留；需要重跑的组会清理该组旧输出后重建，不会把新旧产物混在一起。

输出会明确显示：

```text
DM_RESUME_REUSE stage1
DM_RESUME_REUSE native
DM_RESUME_BUILD tests/aot: 输入已变化
```

同一 `build/` 同时只允许一个离线构建调度器运行，锁位于 `build/metadata/resume/build.lock`，进程结束后由系统释放。不要同时手工运行会改写相同产物目录的维护命令。

## 发布完成后的再次运行

发布成功仍删除 `build/sdk/`，保留最终 SDK 和外部组装记录。续建可以用已发布 SDK 的内容校验原 SDK 阶段，不需要为一次无变化的运行复制或重新编译 SDK，也不会重复生成新的发布目录。

如果后续只修改了测试，调度器会按原始组装索引从匹配的已发布 SDK 恢复 `build/sdk/`，补回维护端的 `layout.json`，再运行需要的验收。恢复会检查发布文件、产物身份和外部组装记录；无法证明匹配时重新组装 SDK。完成后再次移除中间 SDK。

发布记录在移动最终目录之后、删除中间 SDK 之前写入 `build/metadata/publication.json`。若发布调用方在这之后中断，下次可识别已完成的发布，避免重复编译或重复发布。已发布目录里的 `package.json` 同时保留构建输入身份。

原生对象缓存一直保留到默认验收和发布全部成功后才清理。验收失败时保留 Ninja/CMake 等中间对象；native 阶段尚未完成时由原有构建系统继续增量编译。已成功的 native 阶段直接校验资源归档复用，即使发布后对象缓存已清除也无需重新编译 VM。

资源打包产生的 `resources.dm` 是派生缓存，不计入原资源阶段的成功产物；需要构建携带资源的自举程序时重新生成，避免它的生成或清理使 native 阶段无故失效，也避免使用损坏的打包缓存。

## 实现与验证入口

- [build.sh](../dm-offline/build.sh)：参数、宿主预检查和调度入口。
- [offline_build.py](../dm-offline/dm/native/tool/offline_build.py)：阶段指纹、续建、分组验收和发布恢复；仅使用已有 Python 标准库。
- [offline_resume_test.py](../dm-offline/dm/test/offline_resume_test.py)：执行真实调度图并用小型工具产物模拟编译，验证失败恢复、输入变化、文件损坏、工具链变化、并发锁和发布恢复；纳入默认 patches 组。

测试模拟工具产物以验证调度决策，不替代默认组对实际 SDK、链接和运行行为的验收。全部测试产物仍位于 `dm-offline/build/`，不向维护源码或 `required/` 写入生成文件。
