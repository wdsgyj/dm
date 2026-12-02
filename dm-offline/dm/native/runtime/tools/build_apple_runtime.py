#!/usr/bin/env python3
"""Build an unmodified upstream static runtime with the local Xcode compiler."""
import argparse
import hashlib
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
SDK = ROOT / 'projects/upstream/dart-sdk-stable'
sys.path.insert(0, str(SDK / 'tools'))
import gn
from host_tools import llvm_bin as find_llvm_bin

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('platform', choices=['macos', 'ios_simulator', 'ios'])
    parser.add_argument('--gen-snapshot', action='store_true')
    parser.add_argument('--jobs', type=int, default=8)
    parser.add_argument('--runtime-mode', choices=['profile', 'release'], default='release')
    opts = parser.parse_args()
    upstream = argparse.ArgumentParser()
    gn.AddCommonConfigurationArgs(upstream)
    gn.AddCommonGnOptionArgs(upstream)
    gn.AddOtherArgs(upstream)
    mode = 'release' if opts.runtime_mode == 'profile' else 'product'
    args = upstream.parse_args(['--mode=' + mode, '--arch=arm64'])
    gn.ProcessOptions(args)
    config = gn.ToGnArgs(args, mode, 'arm64', 'host' if opts.platform == 'macos' else opts.platform, 'none', args.verify_sdk_hash, args.git_version)
    config.update({
        'clang_prefix': subprocess.check_output(['xcrun', '--find', 'clang'], text=True).strip().rsplit('/', 1)[0],
        'dart_support_perfetto': opts.runtime_mode == 'profile',
        'exclude_kernel_service': True,
        'include_experimental_vm_service': False,
    })
    # GN unconditionally reads a compiler stamp even with clang_prefix set.
    # This is an explicit local-Xcode identity, not a claimed CIPD toolchain.
    identity = subprocess.check_output(['xcrun', 'clang', '--version'])
    stamp = SDK / 'buildtools/mac-arm64/clang/.versions/clang.cipd_version'
    stamp.parent.mkdir(parents=True, exist_ok=True)
    compiler_bin = stamp.parent.parent / 'bin'
    wrapper = ROOT / 'toolchains/xcode-bin'
    wrapper.mkdir(parents=True, exist_ok=True)
    for tool in Path(config['clang_prefix']).iterdir():
        dest = wrapper / tool.name
        if not dest.exists():
            dest.symlink_to(tool)
    llvm_bin = find_llvm_bin()
    for name in ['llvm-ar', 'llvm-strip']:
        dest = wrapper / name
        if not dest.exists():
            dest.symlink_to(llvm_bin / name)
    new_link = compiler_bin.with_name('bin.new.' + str(os.getpid()))
    if new_link.is_symlink():
        new_link.unlink()
    new_link.symlink_to(wrapper)
    new_link.replace(compiler_bin)
    resource_lib = stamp.parent.parent / 'lib'
    if not resource_lib.exists():
        resource_lib.symlink_to(Path(config['clang_prefix']).parent / 'lib')
    stamp.write_text(json.dumps({'instance_id': 'local-xcode-' + hashlib.sha256(identity).hexdigest()[:16]}))
    out = SDK / 'out' / ('dm-static-' + opts.platform + '-' + opts.runtime_mode)
    cmd = [str(ROOT / 'toolchains/gn/gn'), 'gen', str(out),
           '--root-target=//runtime/engine:dart_engine_aot_static',
           '--args=' + ' '.join(gn.ToCommandLine(config))]
    subprocess.run(cmd, cwd=SDK, check=True)
    subprocess.run(['ninja', '-C', str(out), '-j', str(opts.jobs),
                    'runtime/engine:dart_engine_aot_static'], cwd=SDK, check=True)
    if opts.platform != 'macos':
        subprocess.run(['ninja', '-C', str(out), '-j', str(opts.jobs),
                        'third_party/libcxx'], cwd=SDK, check=True)
    package_dir = ROOT / 'toolchains/upstream' / {'macos': 'macos-arm64', 'ios': 'ios-arm64', 'ios_simulator': 'ios-simulator-arm64'}[opts.platform] / opts.runtime_mode
    package_dir.mkdir(parents=True, exist_ok=True)
    source_archive = out / 'obj/runtime/engine/libdart_engine_aot_static.a'
    # Upstream release/product still compiles with -O2 and -g3. Keep DWARF in
    # the archive so the consumer's final link can produce a matching dSYM.
    shutil.copy2(source_archive, package_dir / 'libdm_runtime.a')
    if opts.platform != 'macos':
        objects = sorted((out / 'obj/third_party/libcxx').rglob('*.o'))
        objects += sorted((out / 'obj/third_party/libcxxabi').rglob('*.o'))
        subprocess.run(['xcrun', 'libtool', '-static', '-o',
                        str(package_dir / 'libdm_cxx.a'), *map(str, objects)], check=True)
    metadata = {
        'platform': opts.platform, 'gn_args': config,
        'native_debug_info': 'embedded-dwarf',
        'symbol_policy': 'optimized archive; extract final-image dSYM before stripping',
        'gn': subprocess.check_output([str(ROOT / 'toolchains/gn/gn'), '--version'], text=True).strip(),
        'xcode_clang': identity.decode().strip(),
        'llvm_ar': str(llvm_bin / 'llvm-ar'),
        'llvm_strip': str(llvm_bin / 'llvm-strip'),
        'sdk_commit': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=SDK, text=True).strip(),
    }
    (package_dir / 'build.json').write_text(json.dumps(metadata, indent=2) + '\n')
    if opts.gen_snapshot:
        # The upstream host-tool link assumes bundled LLVM with a static libc++.
        # Xcode provides system libc++; adapt generated host-tool flags only.
        build_file = out / ('obj/runtime/bin/gen_snapshot.ninja' if opts.platform == 'macos' else 'clang_arm64/obj/runtime/bin/gen_snapshot.ninja')
        text = build_file.read_text()
        text = text.replace('-nostdlib++ ' + config['clang_prefix'] + '/../lib/libc++.a', '-lc++')
        text = text.replace('-Wl,--icf=all', '')
        build_file.write_text(text)
        subprocess.run(['ninja', '-C', str(out), '-j', str(opts.jobs),
                        ('gen_snapshot' if opts.platform == 'macos' else 'clang_arm64/gen_snapshot')], cwd=SDK, check=True)
        tools_dir = ROOT / 'toolchains'
        tools_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(out / ('gen_snapshot' if opts.platform == 'macos' else 'clang_arm64/gen_snapshot'), package_dir / 'gen_snapshot')


if __name__ == '__main__':
    main()
