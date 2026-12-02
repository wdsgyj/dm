#!/usr/bin/env python3
"""Build the pinned upstream Android AOT archive and matching host snapshot tool.

Uses the already prepared stable source dependencies / Xcode host tool overlay.
Does not modify tracked upstream files. No Flutter or global SDK changes.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
SDK = ROOT / 'projects/upstream/dart-sdk-stable'
sys.path.insert(0, str(SDK / 'tools'))
import gn
from host_tools import android_ndk


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--ndk', type=Path, default=android_ndk())
    parser.add_argument('--jobs', type=int, default=8)
    parser.add_argument('--gen-snapshot', action='store_true', help='Also build the optional standalone maintainer tool.')
    parser.add_argument('--runtime-mode', choices=['profile', 'release'], default='release')
    opts = parser.parse_args()
    ndk_link = SDK / 'third_party/android_tools/ndk'
    ndk_link.parent.mkdir(parents=True, exist_ok=True)
    if ndk_link.is_symlink() and ndk_link.resolve() != opts.ndk.resolve():
        raise RuntimeError(f'Existing NDK link differs: {ndk_link}')
    if not ndk_link.exists():
        ndk_link.symlink_to(opts.ndk.resolve())
    upstream = argparse.ArgumentParser()
    gn.AddCommonConfigurationArgs(upstream)
    gn.AddCommonGnOptionArgs(upstream)
    gn.AddOtherArgs(upstream)
    mode = 'release' if opts.runtime_mode == 'profile' else 'product'
    args = upstream.parse_args(['--mode=' + mode, '--arch=arm64'])
    gn.ProcessOptions(args)
    config = gn.ToGnArgs(args, mode, 'arm64', 'android', 'none', args.verify_sdk_hash, args.git_version)
    config.update({
        'clang_prefix': str(Path(subprocess.check_output(['xcrun', '--find', 'clang'], text=True).strip()).parent),
        'dart_support_perfetto': opts.runtime_mode == 'profile', 'exclude_kernel_service': True,
        'include_experimental_vm_service': False,
    })
    out = SDK / ('out/dm-static-android-' + opts.runtime_mode)
    report = ROOT / 'toolchains/upstream/android-arm64' / opts.runtime_mode
    report.mkdir(parents=True, exist_ok=True)
    commands = []

    def run(command, log):
        commands.append(list(map(str, command)))
        with (report / log).open('w') as stream:
            result = subprocess.run(commands[-1], cwd=SDK, stdout=stream, stderr=subprocess.STDOUT)
        if result.returncode:
            print((report / log).read_text(errors='replace')[-10000:])
            raise RuntimeError(f'Command failed, see {report / log}')
    run([ROOT / 'toolchains/gn/gn', 'gen', out,
         '--root-target=//runtime/engine:dart_engine_aot_static',
         '--args=' + ' '.join(gn.ToCommandLine(config))], 'runtime-gn.log')
    run(['ninja', '-C', out, '-j', str(opts.jobs), 'runtime/engine:dart_engine_aot_static'], 'runtime-build.log')
    run(['ninja', '-C', out, '-j', str(opts.jobs), 'third_party/libcxx'], 'cxx-build.log')
    if opts.gen_snapshot:
        # Xcode host tool links use system libc++, not the bundled Linux link form.
        build_file = out / 'clang_arm64/obj/runtime/bin/gen_snapshot.ninja'
        text = build_file.read_bytes().replace(('-nostdlib++ ' + config['clang_prefix'] + '/../lib/libc++.a').encode(), b'-lc++')
        build_file.write_bytes(text.replace(b'-Wl,--icf=all', b''))
        run(['ninja', '-C', out, '-j', str(opts.jobs), 'clang_arm64/gen_snapshot'], 'snapshot-build.log')
    llvm = opts.ndk / 'toolchains/llvm/prebuilt/darwin-x86_64/bin'
    # Preserve optimized native DWARF until the consumer has linked its image.
    shutil.copy2(out / 'obj/runtime/engine/libdart_engine_aot_static.a', report / 'libdm_runtime.a')
    objects = sorted((out / 'obj/third_party/libcxx').rglob('*.o'))
    objects += sorted((out / 'obj/third_party/libcxxabi').rglob('*.o'))
    archive = report / 'libdm_cxx.a'
    archive.unlink(missing_ok=True)
    run([llvm / 'llvm-ar', 'rcs', archive, *objects], 'cxx-archive.log')
    files = [report / 'libdm_runtime.a', report / 'libdm_cxx.a']
    if opts.gen_snapshot:
        shutil.copy2(out / 'clang_arm64/gen_snapshot', report / 'gen_snapshot-android-arm64')
        files.append(report / 'gen_snapshot-android-arm64')
    (report / 'runtime-result.json').write_text(json.dumps({
        'dart_commit': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=SDK, text=True).strip(),
        'gn_args': config, 'ndk': str(opts.ndk), 'commands': commands,
        'native_debug_info': 'embedded-dwarf',
        'symbol_policy': 'optimized archive; extract final-image ELF debug symbols before stripping',
        'files': {f.name: hashlib.sha256(f.read_bytes()).hexdigest() for f in files},
        'device_execution': False,
    }, indent=2) + '\n')
    print(report)


if __name__ == '__main__':
    main()
