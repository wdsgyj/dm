#!/usr/bin/env python3
"""Build the upstream wasm-opt CLI as a statically linked native subcommand."""
from pathlib import Path
import hashlib
import json
import os
import subprocess
import shlex
import sys
from macho import expose

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'projects/runtime/tools'))
from host_tools import llvm_bin
sys.path.insert(0, str(ROOT / 'projects/patches'))
from upstream_patches import prepare
SOURCE = ROOT / 'projects/upstream/dart-sdk-stable/third_party/binaryen/src'
OUT = ROOT / 'work/wasm-opt'
DEST = ROOT / 'toolchains/inprocess/wasm-opt'

def run(command):
    subprocess.run(list(map(str, command)), check=True)

def main():
    patched = OUT / 'patched'
    patch_report = prepare('binaryen', SOURCE,
        revision='1c0c9f3836e858e01c4f94ac2e5a936d16a6ba1d', output=patched)
    run(['cmake', '-S', SOURCE, '-B', OUT, '-G', 'Ninja', '-DCMAKE_BUILD_TYPE=Release',
         '-DCMAKE_EXPORT_COMPILE_COMMANDS=ON',
         '-DBUILD_TESTS=OFF', '-DBUILD_SHARED_LIBS=OFF', '-DBUILD_TOOLS=ON',
         '-DBYN_ENABLE_ASSERTIONS=OFF', '-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0',
         '-DCMAKE_CXX_FLAGS=-fvisibility=hidden -fvisibility-inlines-hidden'])
    run(['cmake', '--build', OUT, '--target', 'wasm-opt', '--parallel', os.environ.get('DM_JOBS', '6')])
    # Compile the reviewed patch overlay; original upstream files stay intact.
    callable_source = patched / 'src/tools/wasm-opt.cpp'
    commands = json.loads((OUT / 'compile_commands.json').read_text())
    command = next(item for item in commands if item['file'].endswith('/src/tools/wasm-opt.cpp'))
    compile_arguments = shlex.split(command['command'])
    compile_arguments.insert(1, '-I' + str(SOURCE / 'src/tools'))
    compile_arguments = [str(callable_source) if item == command['file'] else item for item in compile_arguments]
    subprocess.run(compile_arguments, cwd=command['directory'], check=True)
    objects = sorted(OUT.glob('src/tools/CMakeFiles/wasm-opt.dir/**/*.o'))
    libraries = sorted((OUT / 'lib').glob('*.a'))
    if not objects or not libraries:
        raise RuntimeError('Missing wasm-opt objects/static dependencies')
    DEST.mkdir(parents=True, exist_ok=True)
    combined = DEST / 'combined.a'
    run(['xcrun', 'libtool', '-static', '-o', combined, *objects, *libraries])
    raw = DEST / 'raw.o'
    version = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-version'], text=True).strip()
    run(['xcrun', 'ld', '-r', '-arch', 'arm64', '-platform_version', 'macos', '14.0', version,
         '-keep_private_externs', '-all_load', combined, '-o', raw])
    llvm = llvm_bin()
    obj = DEST / 'wasm-opt.o'
    run([llvm / 'llvm-objcopy', '--redefine-sym', '_main=_dm_wasm_opt_main', raw, obj])
    exports = DEST / 'exports.txt'; exports.write_text('_dm_wasm_opt_main\n')
    run(['xcrun', 'nmedit', '-s', exports, obj])
    expose(obj, {'_dm_wasm_opt_main'})
    run([llvm / 'llvm-strip', '-S', obj])
    archive = DEST / 'libwasm-opt.a'
    run(['xcrun', 'libtool', '-static', '-o', archive, obj])
    combined.unlink(); raw.unlink()
    (DEST / 'build.json').write_text(json.dumps({
        'symbol': 'dm_wasm_opt_main', 'command': 'wasm-opt', 'dispatch': 'before-vm-start',
        'revision': '1c0c9f3836e858e01c4f94ac2e5a936d16a6ba1d',
        'archive_sha256': hashlib.sha256(archive.read_bytes()).hexdigest(),
        'upstream_patches': patch_report,
        'execution': 'statically linked original CLI entry; process exit is valid only for terminal subcommand',
    }, indent=2) + '\n')
    print('DM_NATIVE_WASM_OPT_PASS', archive)

if __name__ == '__main__':
    main()
