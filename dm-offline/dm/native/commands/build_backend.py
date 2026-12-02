#!/usr/bin/env python3
"""Maintainer GN build; the distributed dm never invokes Python or GN."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from macho import expose

ROOT = Path(__file__).resolve().parents[3]
SDK = ROOT / 'projects/upstream/dart-sdk-stable'
sys.path.insert(0, str(SDK / 'tools'))
import gn
sys.path.insert(0, str(ROOT / 'projects/runtime/tools'))
from host_tools import llvm_bin

# This generated target keeps upstream tracked sources unmodified. All builds
# use identical BUILD/source content, including when different targets overlap.
BUILD = '''import("//runtime/runtime_args.gni")
group("all") {
  deps = [ ":backend($host_toolchain)" ]
}
source_set("bridge") {
  configs += [ "//runtime:dart_config", "//runtime:dart_precompiler_config", "//runtime:dart_maybe_product_config", "//runtime:dart_arch_config", "//runtime:dart_os_config" ]
  include_dirs = [ "//runtime" ]
  platform = target_os
  if (platform == "mac") { platform = "macos" }
  mode = "profile"
  if (dart_runtime_mode == "release") { mode = "release" }
  defines = [ "DM_BACKEND_ENTRY=dm_gen_snapshot_${platform}_${mode}" ]
  sources = [ "bridge.cc" ]
}
static_library("backend") {
  complete_static_lib = true
  deps = [ ":bridge", "//runtime/bin:gen_snapshot_set", "//runtime/bin:gen_snapshot_dart_io", "//runtime/bin:libdart_builtin", "//runtime:libdart_precompiler", "//runtime/platform:libdart_platform_precompiler" ]
}
'''

def run(command, **kwargs):
    subprocess.run(list(map(str, command)), check=True, **kwargs)

def build(platform, mode, jobs, llvm):
    parser = argparse.ArgumentParser()
    gn.AddCommonConfigurationArgs(parser)
    gn.AddCommonGnOptionArgs(parser)
    gn.AddOtherArgs(parser)
    upstream_mode = 'product' if mode == 'release' else 'release'
    args = parser.parse_args(['--mode=' + upstream_mode, '--arch=arm64'])
    gn.ProcessOptions(args)
    config = gn.ToGnArgs(args, upstream_mode, 'arm64', 'host' if platform == 'macos' else platform,
                         'none', args.verify_sdk_hash, args.git_version)
    if platform == 'linux':
        config['dart_sysroot'] = ''
    config.update(clang_prefix=subprocess.check_output(['xcrun', '--find', 'clang'], text=True).strip().rsplit('/', 1)[0],
                  dart_support_perfetto=mode == 'profile', exclude_kernel_service=True,
                  include_experimental_vm_service=False)
    out = SDK / 'out' / ('dm-host-backend-' + ('' if platform == 'macos' else platform + '-') + mode)
    run([ROOT / 'toolchains/gn/gn', 'gen', out, '--root-target=//runtime/dm_host:all',
         '--args=' + ' '.join(gn.ToCommandLine(config))], cwd=SDK)
    run(['ninja', '-C', out, '-j', jobs, 'runtime/dm_host:all'], cwd=SDK)
    prefix = Path('.') if platform == 'macos' else Path('clang_arm64')
    archive = out / prefix / 'obj/runtime/dm_host/libbackend.a'
    dest = ROOT / 'toolchains/inprocess' / (platform + '-arm64-' + mode)
    dest.mkdir(parents=True, exist_ok=True)
    raw = dest / 'backend-raw.o'
    symbol = '_dm_gen_snapshot_' + platform + '_' + mode
    sdk_version = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-version'], text=True).strip()
    run(['xcrun', 'ld', '-r', '-arch', 'arm64', '-platform_version', 'macos', '14.0', sdk_version,
         '-keep_private_externs', '-all_load', archive, '-o', raw])
    obj = dest / 'backend.o'
    run([llvm / 'llvm-objcopy', '--redefine-sym', '_main=_dm_gen_snapshot_cli_' + platform + '_' + mode, raw, obj])
    exports = dest / 'exports.txt'
    cli_symbol = '_dm_gen_snapshot_cli_' + platform + '_' + mode
    exports.write_text(symbol + '\n' + cli_symbol + '\n')
    run(['xcrun', 'nmedit', '-s', exports, obj])
    expose(obj, {symbol, cli_symbol})
    run([llvm / 'llvm-strip', '-S', obj])
    raw.unlink()
    exported = subprocess.check_output(['xcrun', 'nm', '-gU', str(obj)], text=True).splitlines()
    if {line.split()[-1] for line in exported} != {symbol, cli_symbol}:
        raise RuntimeError('Backend symbol isolation failed: ' + '\n'.join(exported))
    run(['xcrun', 'libtool', '-static', '-o', dest / 'libbackend.a', obj])
    (dest / 'build.json').write_text(json.dumps({
        'host': 'macos-arm64', 'target': platform + '-arm64', 'mode': mode,
        'symbol': symbol[1:], 'gn_args': config,
        'cli_symbol': cli_symbol[1:],
        'archive_sha256': hashlib.sha256((dest / 'libbackend.a').read_bytes()).hexdigest(),
        'source_sha256': hashlib.sha256((Path(__file__).parent / 'backend.cc').read_bytes()).hexdigest(),
        'command': 'in-process C ABI; no executable extraction',
    }, indent=2) + '\n')
    print('DM_NATIVE_BACKEND_PASS', dest / 'libbackend.a', flush=True)

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--target', choices=['macos', 'ios', 'android', 'linux', 'all'], default='macos')
    parser.add_argument('--mode', choices=['profile', 'release', 'all'], default='release')
    parser.add_argument('--jobs', type=int, default=8)
    opts = parser.parse_args()
    target = SDK / 'runtime/dm_host'
    target.mkdir(exist_ok=True)
    (target / 'bridge.cc').write_text((Path(__file__).parent / 'backend.cc').read_text())
    (target / 'BUILD.gn').write_text(BUILD)
    llvm = llvm_bin()
    for platform in (['macos', 'android', 'ios', 'linux'] if opts.target == 'all' else [opts.target]):
        for mode in (['release', 'profile'] if opts.mode == 'all' else [opts.mode]):
            build(platform, mode, opts.jobs, llvm)

if __name__ == '__main__':
    main()
