"""Locate host-owned toolchains; never download or pin Xcode/NDK."""
import os
from pathlib import Path

def android_ndk():
    explicit = os.environ.get('ANDROID_NDK_HOME') or os.environ.get('ANDROID_NDK_ROOT')
    if explicit:
        result = Path(explicit).expanduser().resolve()
    else:
        sdk = Path(os.environ.get('ANDROID_HOME') or os.environ.get('ANDROID_SDK_ROOT') or Path.home() / 'Library/Android/sdk')
        choices = list((sdk / 'ndk').glob('*'))
        choices = [p for p in choices if (p / 'source.properties').is_file()]
        if not choices:
            raise RuntimeError('Host Android NDK not found; set ANDROID_NDK_HOME')
        result = max(choices, key=lambda p: tuple(int(v) for v in p.name.split('.') if v.isdigit()))
    if not (result / 'source.properties').is_file():
        raise RuntimeError('Invalid host Android NDK: ' + str(result))
    return result

def llvm_bin():
    result = Path(os.environ['DM_LLVM_BIN']) if 'DM_LLVM_BIN' in os.environ else android_ndk() / 'toolchains/llvm/prebuilt/darwin-x86_64/bin'
    for name in ['llvm-ar', 'llvm-strip', 'llvm-objcopy']:
        if not (result / name).is_file():
            raise RuntimeError('Host LLVM tool missing: ' + str(result / name))
    return result

def ohos_native_sdk(explicit=None):
    configured = explicit or os.environ.get('DM_OHOS_SDK', '').strip()
    candidates = [configured] if configured else [
        *[os.environ[name] for name in ['OHOS_NATIVE_HOME', 'OHOS_NDK_HOME']
          if os.environ.get(name, '').strip()],
        '/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native',
    ]
    for candidate in candidates:
        for suffix in ['', 'native', 'openharmony/native']:
            root = (Path(candidate).expanduser() / suffix).resolve()
            if all((root / name).is_file() for name in ['llvm/bin/clang', 'llvm/bin/clang++', 'llvm/bin/llvm-ar', 'llvm/bin/llvm-nm', 'sysroot/usr/lib/aarch64-linux-ohos/libc.so', 'oh-uni-package.json']):
                return root
    raise RuntimeError('OHOS Native SDK not found. Install Native in DevEco Studio SDK Manager; '
                       'the default installation is discovered automatically. For a custom installation, '
                       'set OHOS_NATIVE_HOME or OHOS_NDK_HOME. Searched: ' + ', '.join(candidates))
