#!/usr/bin/env python3
"""Build Linux ARM64 AOT runtime objects against the host-owned OHOS sysroot.

Current OHOS clang 15/libc++ cannot compile Dart's C++20 atomic_ref usage.
Use the host NDK's modern LLVM plus Dart's locked libc++, with no Android ABI
or Android runtime objects. OHOS clang remains the consumer's C/link driver.
"""
import argparse
import hashlib
import json
import re
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
SDK = ROOT / 'projects/upstream/dart-sdk-stable'
sys.path.insert(0, str(SDK / 'tools'))
import gn
from host_tools import llvm_bin, ohos_native_sdk


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ohos-sdk')
    parser.add_argument('--jobs', type=int, default=8)
    parser.add_argument('--runtime-mode', choices=['profile', 'release'], default='release')
    opts = parser.parse_args()
    native = ohos_native_sdk(opts.ohos_sdk)
    llvm = llvm_bin()
    compiler_identity = subprocess.check_output([str(llvm / 'clang++'), '--version'], text=True).strip()
    version = re.search(r'clang version (\d+)', compiler_identity)
    if not version or int(version[1]) < 18:
        raise RuntimeError('OHOS runtime requires LLVM >= 18 for Dart C++20/libc++; update the host Android NDK or set DM_LLVM_BIN.')
    upstream = argparse.ArgumentParser()
    gn.AddCommonConfigurationArgs(upstream)
    gn.AddCommonGnOptionArgs(upstream)
    gn.AddOtherArgs(upstream)
    mode = 'release' if opts.runtime_mode == 'profile' else 'product'
    args = upstream.parse_args(['--mode=' + mode, '--arch=arm64'])
    gn.ProcessOptions(args)
    config = gn.ToGnArgs(args, mode, 'arm64', 'linux', 'none', args.verify_sdk_hash, args.git_version)
    config.update(clang_prefix=str(Path(subprocess.check_output(['xcrun', '--find', 'clang'], text=True).strip()).parent),
                  dart_sysroot='', dart_ohos=True, ohos_native_sdk=str(native), ohos_clang_prefix=str(llvm),
                  dart_support_perfetto=opts.runtime_mode == 'profile', exclude_kernel_service=True,
                  include_experimental_vm_service=False)
    out = SDK / 'out' / ('dm-static-ohos-' + opts.runtime_mode)
    report = ROOT / 'toolchains/upstream/ohos-arm64' / opts.runtime_mode
    report.mkdir(parents=True, exist_ok=True)
    def run(command, name):
        with (report / name).open('w') as stream:
            result = subprocess.run(list(map(str, command)), cwd=SDK, stdout=stream, stderr=subprocess.STDOUT)
        if result.returncode:
            print((report / name).read_text(errors='replace')[-12000:])
            raise RuntimeError('OHOS build failed; see ' + str(report / name))
    run([ROOT / 'toolchains/gn/gn', 'gen', out, '--root-target=//runtime/engine:dart_engine_aot_static',
         '--args=' + ' '.join(gn.ToCommandLine(config))], 'gn.log')
    run(['ninja', '-C', out, '-j', opts.jobs, 'runtime/engine:dart_engine_aot_static', 'third_party/libcxx'], 'build.log')
    shutil.copy2(out / 'obj/runtime/engine/libdart_engine_aot_static.a', report / 'libdm_runtime.a')
    objects = sorted((out / 'obj/third_party/libcxx').rglob('*.o')) + sorted((out / 'obj/third_party/libcxxabi').rglob('*.o'))
    # libcxx may use locked libc support objects; include them just as the
    # upstream complete-static runtime target would when they are dependencies.
    objects += sorted((out / 'obj/third_party/libc').rglob('*.o'))
    archive = report / 'libdm_cxx.a'
    archive.unlink(missing_ok=True)
    run([llvm / 'llvm-ar', 'rcs', archive, *objects], 'archive.log')
    files = [report / 'libdm_runtime.a', archive]
    metadata = {
        'platform': 'ohos-arm64', 'codegen': 'linux-arm64', 'gn_args': config,
        'native_debug_info': 'embedded-dwarf', 'device_execution': False,
        'compiler': compiler_identity,
        'ohos_sdk': json.loads((native / 'oh-uni-package.json').read_text()),
        'sdk_commit': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=SDK, text=True).strip(),
        'files': {file.name: hashlib.sha256(file.read_bytes()).hexdigest() for file in files},
    }
    (report / 'build.json').write_text(json.dumps(metadata, indent=2) + '\n')
    print('DM_OHOS_RUNTIME_PASS', opts.runtime_mode, report, flush=True)


if __name__ == '__main__':
    main()
