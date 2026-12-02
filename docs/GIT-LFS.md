# Git 文件大小与 LFS

本仓库将普通 Git 文件上限定为 50,000,000 bytes；超过上限的文件使用 Git LFS。
GitHub 对普通 Git 文件超过 50 MiB 给出警告，超过 100 MiB 拒绝推送；本仓库使用更严格的 50 MB 标准。
`.gitattributes` 按路径匹配，不能自动按文件大小选择 LFS；新增或更新大文件时需要检查。

当前使用 LFS 的路径如下：

| 路径（相对仓库根目录） | 内容 |
| --- | --- |
| `dm-offline/required/sources/dart-git.tar.gz` | 锁定的 Dart Git 身份 |
| `dm-offline/required/sources/third_party_boringssl_src.tar.gz` | BoringSSL 源码 |
| `dm-offline/required/sources/third_party_icu.tar.gz` | ICU 源码 |
| `dm-offline/required/tools/bootstrap/dm` | 自举程序 |
| `dm-offline/required/tools/bootstrap/resources.tar.xz` | 自举链接资源 |

`dm-offline/build/` 和 `dm-offline/dist/` 是忽略的构建产物，不加入 Git 或 LFS。
其余文件按大小保留为普通 Git 文件；归档或符号文件超过上限时也必须补充 LFS 路径。

从仓库根目录检查暂存区和历史：

```sh
git lfs install --local
git lfs pull
python3 -B tools/check_git_sizes.py
python3 -B tools/check_git_sizes.py --history
git lfs fsck
```

大小检查读取 Git 对象，而非已展开的工作区文件；正确的 LFS 指针只有百余字节。
默认检查暂存区，适合在 `git add` 后运行；`--history` 检查全部本地引用可达的提交，
包括远程跟踪分支和标签。普通 Git 对象超过上限时退出 1，检查失败退出 2。
LFS 内容是否齐全及哈希是否匹配另由 `git lfs fsck` 检查。

新增大文件时，使用精确路径记录规则，并重新暂存文件：

```sh
git lfs track '/相对仓库根目录的大文件路径'
git add .gitattributes
git add --renormalize -- '相对仓库根目录的大文件路径'
python3 -B tools/check_git_sizes.py
```

`git add --renormalize` 处理已跟踪文件；新增文件使用普通 `git add`。
维护输入的实际字节不变，`required/offline.json` 中记录实际文件的 SHA-256，不能改成指针的哈希。
克隆后需先取回 LFS 内容，再开始离线构建；取回完整工程后才具备离线构建条件。

仅在最新提交添加 LFS 规则无法消除历史里的普通大文件。历史迁移会改变提交 ID；
应先在独立副本验证迁移、LFS 对象和全部历史，再决定如何替换已共享的分支。
备份引用仍会使旧大对象可达，不能把包含旧历史的全部引用一并推送到 GitHub。
