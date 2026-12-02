"""Check host-owned build tools and explain how to repair missing inputs."""
import os
from pathlib import Path
import platform
import re
import subprocess
import sys

XCODE_HELP = (
    '从 App Store 或 Apple Developer 下载并安装完整 Xcode（仅 Command Line Tools 不够）。\n'
    '    选择安装路径：sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer\n'
    '    接受许可：sudo xcodebuild -license accept\n'
    '    完成初始化：sudo xcodebuild -runFirstLaunch\n'
    '    若设置了 DEVELOPER_DIR，请确保它也指向此 Xcode。'
)
NDK_HELP = (
    '在 Android Studio → SDK Manager → SDK Tools 中安装 NDK (Side by side)。\n'
    '    指定实际安装目录：export ANDROID_NDK_HOME="$HOME/Library/Android/sdk/ndk/<已安装版本>"\n'
    '    若设置了 ANDROID_NDK_ROOT，请同步修正或取消该变量。'
)


class HostToolsError(Exception):
    pass


def inspect_tools(required, policy, reuse):
    tools, problems = {}, []

    def problem(name, reason, remedy):
        problems.append(f'- {name}：{reason}\n    {remedy}')

    def probe(name, command, remedy, minimum=None, contains=None):
        try:
            result = subprocess.run(command, capture_output=True, text=True, timeout=30)
        except FileNotFoundError:
            problem(name, f'未找到命令 {command[0]}', remedy)
            return None
        except (OSError, subprocess.TimeoutExpired) as error:
            problem(name, f'无法执行检查（{error}）', remedy)
            return None
        output = (result.stdout + result.stderr).strip()
        if result.returncode:
            problem(name, f'检查失败（退出码 {result.returncode}）：{output}', remedy)
            return None
        if minimum:
            version = re.search(r'(\d+)\.(\d+)(?:\.(\d+))?', output)
            if not version or tuple(int(v or 0) for v in version.groups()) < tuple(map(int, minimum.split('.'))):
                problem(name, f'需要 >= {minimum}，当前为 {output or "无法识别版本"}', remedy)
                return None
        if contains and contains not in output:
            problem(name, f'版本与工程锁定版本不符：{output}', remedy)
            return None
        tools[name] = {'command': [str(v) for v in command], 'version': output}
        return output

    if platform.system() != 'Darwin' or platform.machine() != 'arm64':
        raise HostToolsError('构建需要 macOS arm64 主机。请在 Apple Silicon Mac 的原生终端运行，避免使用 Rosetta。')
    probe('python3', [sys.executable, '--version'],
          '执行 brew install python，并确保新安装的 python3 位于 PATH 前部。', policy['python3']['minimum'])
    xcode = probe('xcode', ['xcodebuild', '-version'], XCODE_HELP)
    if xcode is not None:
        probe('xcode-initialization', ['xcodebuild', '-checkFirstLaunchStatus'], XCODE_HELP)
    for sdk, label in [('macosx', 'macOS'), ('iphoneos', 'iOS'), ('iphonesimulator', 'iOS Simulator')]:
        probe(f'{label} SDK', ['xcrun', '--sdk', sdk, '--show-sdk-path'],
              XCODE_HELP + f'\n    在 Xcode → Settings → Components 中检查 {label} 平台组件。')
    for tool in ['clang', 'clang++', 'libtool', 'ld', 'nm', 'dsymutil', 'strip', 'otool', 'dwarfdump', 'atos'] + ([] if reuse else ['nmedit']):
        probe(f'Apple {tool}', ['xcrun', '--sdk', 'macosx', '--find', tool], XCODE_HELP)
    probe('clang', ['xcrun', 'clang', '--version'], XCODE_HELP)
    probe('git', ['git', '--version'], '执行 brew install git，或修复 Xcode 工具配置。')
    for tool in ['/usr/bin/codesign', '/usr/bin/sandbox-exec']:
        if not os.access(tool, os.X_OK):
            problem(Path(tool).name, f'缺少可执行系统工具 {tool}', '请使用包含此工具的完整 macOS 系统安装。')
    if not reuse:
        probe('gn', [str(required / 'tools/gn'), '--version'],
              'GN 由离线工程自带，请恢复 required/tools/gn，无需通过 Homebrew 安装。',
              contains=policy['gn']['revision'][:12])
        for name in ['ninja', 'cmake']:
            probe(name, [name, '--version'], f'执行 brew install {name}；已安装旧版时执行 brew upgrade {name}，并检查 PATH。',
                  policy[name]['minimum'])

    # Both modes run the default cross-platform suites after building the SDK.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'runtime/tools'))
    from host_tools import android_ndk, llvm_bin, ohos_native_sdk
    try:
        ndk = android_ndk()
        ndk_version = (ndk / 'source.properties').read_text()
    except (OSError, RuntimeError, ValueError) as error:
        problem('Android NDK', str(error), NDK_HELP)
    else:
        tools['android_ndk'] = {'path': str(ndk), 'version': ndk_version}
        binaries = ndk / 'toolchains/llvm/prebuilt/darwin-x86_64/bin'
        names = ['clang', 'clang++', 'llvm-ar', 'llvm-nm', 'llvm-strip', 'llvm-objcopy', 'llvm-readelf']
        missing = [str(binaries / name) for name in names if not os.access(binaries / name, os.X_OK)]
        if missing:
            problem('Android NDK 工具', '缺少可执行文件：' + ', '.join(missing), NDK_HELP)
        else:
            probe('NDK clang', [str(binaries / 'clang'), '--version'], NDK_HELP)
        if not reuse:
            try:
                llvm = llvm_bin()
                for name in ['llvm-ar', 'llvm-strip', 'llvm-objcopy']:
                    if not os.access(llvm / name, os.X_OK):
                        raise RuntimeError('工具不可执行：' + str(llvm / name))
                tools['llvm'] = {'path': str(llvm)}
            except (OSError, RuntimeError) as error:
                problem('LLVM', str(error), NDK_HELP + '\n    若设置了 DM_LLVM_BIN，请修正该目录或取消此变量。')
    ohos_help = ('在 DevEco Studio → SDK Manager 中安装 Native SDK。默认安装路径会自动发现，无需传入路径。\n'
                 '    自定义安装目录可设置 OHOS_NATIVE_HOME 或 OHOS_NDK_HOME。')
    try:
        native = ohos_native_sdk()
        tools['ohos_native_sdk'] = {'path': str(native),
                                    'version': (native / 'oh-uni-package.json').read_text()}
        binaries = native / 'llvm/bin'
        names = ['clang', 'clang++', 'llvm-ar', 'llvm-nm', 'llvm-strip', 'llvm-objcopy', 'llvm-readelf']
        missing = [str(binaries / name) for name in names if not os.access(binaries / name, os.X_OK)]
        if missing:
            problem('OHOS Native SDK 工具', '缺少可执行文件：' + ', '.join(missing), ohos_help)
        else:
            probe('OHOS clang', [str(binaries / 'clang'), '--version'], ohos_help)
    except (OSError, RuntimeError, ValueError) as error:
        problem('OHOS Native SDK', str(error), ohos_help)
    if problems:
        raise HostToolsError('构建前检查未通过，请处理以下问题后重试：\n\n' +
                             '\n\n'.join(problems) + '\n\n未开始编译，也不会自动安装或下载工具。')
    return tools
