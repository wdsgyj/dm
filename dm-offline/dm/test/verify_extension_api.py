#!/usr/bin/env python3
"""Exercise the public embedder API against real candidate AOT archives offline.

The supplied dm generates snapshots only; each test executable links the candidate
runtime, contains one VM, and includes no private SDK or session/RPC header.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

PROJECT = Path(__file__).resolve().parents[1]
CORE = PROJECT / 'native/runtime/core'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dm', type=Path, required=True)
    parser.add_argument('--resources', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--android-device')
    parser.add_argument('--ios-simulator')
    parser.add_argument('--target', action='append', choices=[
        'macos-arm64', 'ios-arm64', 'ios-simulator-arm64', 'android-arm64', 'ohos-arm64'])
    parser.add_argument('--ohos-device')
    parser.add_argument('--hdc', type=Path)
    parser.add_argument('--deveco-home', type=Path)
    parser.add_argument('--packages', type=Path,
                        default=PROJECT.parent / 'build/workspace/.dart_tool/package_config.json')
    args = parser.parse_args()
    if args.ohos_device and args.target and 'ohos-arm64' not in args.target:
        parser.error('--ohos-device requires the ohos-arm64 target')
    dm, resources, out = args.dm.resolve(), args.resources.resolve(), args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    sdk = json.loads((resources / 'sdk.json').read_text())
    checks = []
    empty_packages = out / 'empty_packages.json'
    empty_packages.write_text(json.dumps({'configVersion': 2, 'packages': []}) + '\n')
    proof = dict(complete=False, scope='real AOT embedder; public headers only',
                 extension_api=sdk['extension_api'], runtimes=sdk['runtimes'], checks=checks)

    def save():
        (out / 'verification.json').write_text(json.dumps(proof, indent=2, ensure_ascii=False) + '\n')

    def run(command, contains=None, timeout=180):
        command = list(map(str, command))
        result = subprocess.run(command, text=True, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=timeout,
                                env={**os.environ, 'DART_VM_OPTIONS': '', 'PUB_ENVIRONMENT': 'offline'})
        passed = result.returncode == 0 and (contains is None or contains in result.stdout)
        checks.append(dict(command=command, exit_code=result.returncode, output=result.stdout, passed=passed))
        save()
        if not passed:
            raise RuntimeError(f'{command}: {result.returncode}\n{result.stdout}')
        return result.stdout

    header = resources / 'include/dm_api.h'
    assert header.read_bytes() == (CORE / 'include/dm_api.h').read_bytes()
    assert not (resources / 'include/dm_runtime.h').exists()
    assert not re.search(r'\b(DM_Status|DM_STATUS_\w+|DM_FreeError|DmSession)\b', header.read_text())
    declarations = set(re.findall(r'\b(DM_\w+)\s*\([^;{}]*\);', re.sub(r'/\*.*?\*/', '', header.read_text(), flags=re.S)))
    assert len(declarations) == 38, declarations
    proof['public_functions'] = sorted(declarations)
    smoke = out / 'header.c'
    smoke.write_text('#include "dm_api.h"\n#include "dm_api.h"\nint main(void) { return 0; }\n')
    for compiler, standard in [('clang', '-std=c11'), ('clang++', '-std=c++17')]:
        run([compiler, *(['-x', 'c++'] if compiler == 'clang++' else []), standard,
             '-Wall', '-Wextra', '-Werror', '-Wpedantic', '-fsyntax-only',
             '-isystem', resources / 'include', smoke])

    target_specs = {'macos-arm64': ('macosx', 'arm64-apple-macos14.0', 'macos'),
                    'ios-arm64': ('iphoneos', 'arm64-apple-ios15.0', 'ios'),
                    'ios-simulator-arm64': ('iphonesimulator', 'arm64-apple-ios15.0-simulator', 'ios'),
                    'android-arm64': ('', 'aarch64-linux-android24', 'android'),
                    'ohos-arm64': ('', 'aarch64-linux-ohos', 'linux')}
    android_sdk = Path(os.environ.get('ANDROID_HOME', os.environ.get('ANDROID_SDK_ROOT', str(Path.home() / 'Library/Android/sdk'))))
    ndks = sorted((android_sdk / 'ndk').iterdir(), key=lambda p: [int(n) if n.isdigit() else 0 for n in p.name.split('.')])
    llvm = ndks[-1] / 'toolchains/llvm/prebuilt/darwin-x86_64/bin'
    sys.path.insert(0, str(PROJECT / 'native/runtime/tools'))
    from host_tools import ohos_native_sdk
    adb = [android_sdk / 'platform-tools/adb', '-s', args.android_device] if args.android_device else None
    remote = '/data/local/tmp/dm-extension-api-' + str(os.getpid())
    if adb:
        assert run([*adb, 'shell', 'getprop', 'ro.product.cpu.abi']).strip() == 'arm64-v8a'
        run([*adb, 'shell', 'mkdir', '-p', remote])
    try:
        for target, (apple, triple, target_os) in target_specs.items():
            if args.target and target not in args.target:
                continue
            if apple:
                cc = run(['xcrun', '--sdk', apple, '--find', 'clang']).strip()
                cxx = run(['xcrun', '--sdk', apple, '--find', 'clang++']).strip()
                flags = ['-target', triple, '-isysroot', run(['xcrun', '--sdk', apple, '--show-sdk-path']).strip()]
                links = ['-lc++', '-framework', 'Foundation', '-framework', 'CoreFoundation', '-framework', 'Security', '-framework', 'CoreServices']
            else:
                cc, cxx = llvm / 'clang', llvm / 'clang++'
                flags = ['--target=' + triple, '-fPIC']
                links = ['-nostdlib++', '-ldl', '-lm', '-lunwind']
                if target == 'android-arm64':
                    links += ['-llog', '-Wl,-z,max-page-size=16384']
                else:
                    cxx = ohos_native_sdk() / 'llvm/bin/clang++'
                    flags += ['--sysroot=' + str(ohos_native_sdk()) + '/sysroot', '-D__MUSL__', '-D__OHOS__']
            for mode in ['release', 'profile']:
                print('VERIFY_EXTENSION', target, mode, flush=True)
                folder = out / target / mode
                folder.mkdir(parents=True, exist_ok=True)
                kernel, assembly, snapshot, host, binary = [folder / name for name in ['program.dill', 'program.S', 'program.o', 'host.o', 'extension-test']]
                platform = resources / ('platform/vm_platform_product.dill' if mode == 'release' else 'platform/vm_platform.dill')
                command = [dm, 'gen_kernel', '--platform', platform, '--aot', '--no-embed-sources',
                           '-Ddart.vm.product=' + str(mode == 'release').lower(), '--target-os=' + target_os,
                           '--packages=' + str(empty_packages),
                           '-o', kernel]
                if mode == 'profile':
                    command += ['--source=dart:vmservice_io']
                run([*command, PROJECT / 'test/fixtures/extension_api.dart'])
                run([dm, 'run', 'gen_snapshot', '--target=' + target, '--runtime-mode=' + mode,
                     '--snapshot_kind=app-aot-assembly', '--assembly=' + str(assembly), '--strip', kernel])
                run([cc, *flags, '-c', assembly, '-o', snapshot])
                run([cc, *flags, '-std=c11', '-Wall', '-Wextra', '-Werror', '-I', resources / 'include',
                     '-c', PROJECT / 'native/test/extension_api.c', '-o', host])
                entry = sdk['runtimes'][target][mode]
                runtime = resources / entry['archive']
                assert hashlib.sha256(runtime.read_bytes()).hexdigest() == entry['sha256']
                cxx_runtime = resources / 'runtimes' / target / mode / 'libdm_cxx.a'
                run([cxx, *flags, host, snapshot, runtime,
                     *([cxx_runtime] if cxx_runtime.exists() else []), *links, '-o', binary])
                nm = ['xcrun', 'nm'] if apple else [llvm / 'llvm-nm']
                symbols = run([*nm, '-U' if apple else '--defined-only', binary])
                checks[-1]['output'] = '\n'.join(line for line in symbols.splitlines() if re.search(r'\b_?(DM_|Dart_Initialize)', line))
                found = {name for name in declarations if re.search(r'\b_?' + name + r'$', symbols, re.M)}
                # All declarations must have a real linked definition. Native
                # helpers may be dead stripped from final mobile images later.
                assert found == declarations, declarations - found
                assert not re.search(r'\b_?dm_session_(open|send|close)\b', symbols)
                assert len(re.findall(r'\b_?Dart_Initialize$', symbols, re.M)) == 1
                if target == 'ohos-arm64' and args.ohos_device:
                    shared = folder / 'libextension-test.so'
                    run([cxx, *flags, '-shared', '-Wl,--no-undefined', host, snapshot, runtime,
                         *([cxx_runtime] if cxx_runtime.exists() else []), *links, '-o', shared])
                    shared_symbols = run([*nm, '--defined-only', shared])
                    checks[-1]['output'] = '\n'.join(
                        line for line in shared_symbols.splitlines()
                        if re.search(r'\b(DM_|Dart_Initialize)', line))
                    assert len(re.findall(r'\bDart_Initialize$', shared_symbols, re.M)) == 1
                    assert not re.search(r'\bdm_session_(open|send|close)\b', shared_symbols)
                    run([ohos_native_sdk() / 'llvm/bin/llvm-strip', '--strip-debug', shared])
                    proof.setdefault('application_libraries', {})[mode] = {
                        'path': str(shared.relative_to(out)),
                        'sha256': hashlib.sha256(shared.read_bytes()).hexdigest()}
                if apple:
                    run(['codesign', '--force', '--sign', '-', binary])
                if target == 'macos-arm64':
                    for stage, assets_mode in [(0,0),(1,0),(2,0),(3,0),(0,1),(0,2)]:
                        run([binary, str(stage), str(assets_mode)], 'DM_EXTENSION_OK')
                elif target == 'android-arm64' and adb:
                    dest = remote + '/' + mode
                    run([*adb, 'push', binary, dest])
                    run([*adb, 'shell', 'chmod', '755', dest])
                    for stage, assets_mode in [(0,0),(1,0),(2,0),(3,0),(0,1),(0,2)]:
                        run([*adb, 'shell', dest, str(stage), str(assets_mode)], 'DM_EXTENSION_OK')
                elif target == 'ios-simulator-arm64' and args.ios_simulator:
                    for stage, assets_mode in [(0,0),(1,0),(2,0),(3,0),(0,1),(0,2)]:
                        run(['xcrun', 'simctl', 'spawn', args.ios_simulator, binary, str(stage), str(assets_mode)], 'DM_EXTENSION_OK')
                for scratch in [kernel, assembly, snapshot, host]:
                    scratch.unlink()
        if args.ohos_device:
            if not args.packages.is_file():
                raise RuntimeError('OHOS HAP tests require --packages <offline package_config.json>')
            app_out = out / 'application'
            native = ohos_native_sdk()
            command = [dm, 'dart', 'run', '--packages=' + str(args.packages.resolve()),
                       PROJECT / 'test/verify_ohos_app.dart', '--extension-api',
                       '--artifacts', out, '--out', app_out, '--ohos-sdk', native,
                       '--ohos-device', args.ohos_device]
            if args.hdc:
                command += ['--hdc', args.hdc.resolve()]
            if args.deveco_home:
                command += ['--deveco-home', args.deveco_home.resolve()]
            run(command, 'OHOS_APP_PASS profile-extension-0-2', timeout=360)
            application = json.loads((app_out / 'verification.json').read_text())
            assert application['complete'] and all(case['passed'] for case in application['cases'])
            proof['ohos_application'] = application
        proof['complete'] = True
        save()
        print('DM_EXTENSION_API_PASS', len(checks), 'checks', flush=True)
    finally:
        if adb:
            run([*adb, 'shell', 'rm', '-rf', remote])


if __name__ == '__main__':
    main()
