#!/usr/bin/env python3
"""Rebuild the dm C API against verified, unchanged upstream runtime archives.

Used by --reuse-native: reuse upstream/command machine code, never stale dm core
objects. Headers come exclusively from the locked offline source archives.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'runtime/tools'))
from host_tools import ohos_native_sdk

ROOT = Path(__file__).resolve().parents[3]
OUT = ROOT / 'build'
CORE = ROOT / 'dm/native/runtime/core'

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def run(args):
    subprocess.run(list(map(str, args)), check=True)

def digest_public_headers(sdk):
    headers = {name: digest(sdk / 'runtime/include' / name)
               for name in ['dart_api.h', 'dart_native_api.h', 'dart_tools_api.h']}
    headers['dm_api.h'] = digest(CORE / 'include/dm_api.h')
    return hashlib.sha256(json.dumps(dict(sorted(headers.items())), separators=(',', ':')).encode()).hexdigest()

def restore_headers():
    sdk = OUT / 'headers/sdk'
    lock = json.loads((ROOT / 'required/sources.lock.json').read_text())
    sys.path.insert(0, str(ROOT / 'required/patches'))
    from upstream_patches import manifest, prepare
    component = manifest()['components']['dart-runtime']
    patched_files = {name for patch in component['patches'] for name in patch['files']}
    for entry in lock['sources']:
        if entry['id'] not in ['dart-sdk', 'third_party/libcxx', 'third_party/libcxxabi', 'third_party/boringssl/src', 'third_party/icu']:
            continue
        archive = ROOT / 'required' / entry['archive']
        if digest(archive) != entry['sha256']:
            raise RuntimeError('Offline source checksum mismatch: ' + entry['id'])
        base = sdk if entry['id'] == 'dart-sdk' else sdk / entry['id']
        with tarfile.open(archive) as package:
            for member in package:
                name = Path(member.name)
                if name.is_absolute() or '..' in name.parts:
                    raise RuntimeError('Invalid source member')
                if not member.isfile():
                    continue
                relative = name.as_posix()
                if entry['id'] == 'dart-sdk':
                    keep = relative in patched_files or relative == 'runtime/bin/native_assets_api_impl.cc' or (relative.startswith(('runtime/', 'build/')) and relative.endswith(('.h', '.inc'))) or relative.startswith('build/secondary/third_party/libcxx/config/')
                elif entry['id'] == 'third_party/icu':
                    keep = relative == 'flutter/icudtl.dat' or (relative.startswith('source/common/unicode/') and relative.endswith('.h'))
                else:
                    keep = name.parts[0] == 'include'
                if keep:
                    target = base / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(package.extractfile(member).read())
    overlay = OUT / 'headers/dart-runtime-overlay'
    prepare('dart-runtime', sdk, revision=component['revision'], output=overlay)
    for name in patched_files:
        shutil.copy2(overlay / name, sdk / name)
    return sdk

def cached_ohos():
    """Accept only recorded archives from the same locked upstream and patches.

    Rebuild all dm core objects below, so their prior ABI need not be retained.
    This cache is an optimization; a fresh offline build uses locked sources.
    """
    lock_hash = digest(ROOT / 'required/sources.lock.json')
    patch_hash = digest(ROOT / 'required/patches/manifest.json')
    for folder, proof_name in [('rebuilt', 'core-rebuild'), ('rebuilt', 'source-build'),
                               ('ohos', 'ohos-source-build')]:
        source = OUT / 'resources' / folder
        proof_path = OUT / 'metadata' / (proof_name + '.json')
        info_path = source / 'sdk.json'
        if not proof_path.is_file() or not info_path.is_file():
            continue
        proof = json.loads(proof_path.read_text())
        recorded_patches = proof.get('patch_manifest_sha256') or proof.get('native_inputs', {}).get('required/patches/manifest.json')
        if (proof.get('complete') is not True or proof.get('source_lock_sha256') != lock_hash
                or recorded_patches != patch_hash or proof.get('resources_sha256') != digest(info_path)):
            continue
        info = json.loads(info_path.read_text())
        runtimes = info.get('runtimes', {}).get('ohos-arm64', {})
        modules = {name: value for name, value in info.get('native_commands', {}).items()
                   if name in {'dm_gen_snapshot_linux_release', 'dm_gen_snapshot_linux_profile'}}
        if set(runtimes) != {'release', 'profile'} or len(modules) != 2:
            continue
        for entry in [*runtimes.values(), *modules.values()]:
            path = source / entry['archive']
            if not path.is_file() or digest(path) != entry['sha256']:
                raise RuntimeError('OHOS cache checksum mismatch: ' + str(path))
        # Preserve inputs before replacing resources/rebuilt, including when it
        # is the cache being reused. All scratch data remains below build/.
        cache = OUT / 'runtime-core/cached-ohos'
        shutil.rmtree(cache, ignore_errors=True)
        for entry in [*runtimes.values(), *modules.values()]:
            destination = cache / entry['archive']
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source / entry['archive'], destination)
        return cache, info, proof_path
    raise RuntimeError('--reuse-native requires verified OHOS runtime and backend caches. '
                       'Run ./build.sh --resume once to build all default platforms from locked sources; '
                       'no OHOS path or enable option is required.')

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=OUT / 'resources/bootstrap')
    parser.add_argument('--out', type=Path, default=OUT / 'resources/rebuilt')
    parser.add_argument('--core-only', action='store_true', help='Keep verified command modules unchanged; rebuild only embedder/session objects.')
    args = parser.parse_args()
    source, target = args.source.resolve(), args.out.resolve()
    if source == target:
        raise RuntimeError('Source and output must differ')
    metadata = json.loads((source / 'sdk.json').read_text())
    for variants in metadata['runtimes'].values():
        for runtime in variants.values():
            if digest(source / runtime['archive']) != runtime['sha256']:
                raise RuntimeError('Runtime archive checksum mismatch')
    if args.core_only:
        # Explicit source already contains all five verified runtime variants.
        cache, ohos_info, ohos_proof = source, metadata, source / 'sdk.json'
        lock = json.loads((ROOT / 'required/sources.lock.json').read_text())
        revision = next(s['revision'] for s in lock['sources'] if s['id'] == 'dart-sdk')
        if metadata['dart_revision'] != revision:
            raise RuntimeError('Candidate resources differ from the locked Dart revision')
        for entry in metadata['native_commands'].values():
            if digest(source / entry['archive']) != entry['sha256']:
                raise RuntimeError('Native command archive checksum mismatch')
    else:
        cache, ohos_info, ohos_proof = cached_ohos()
    if ohos_info['dart_revision'] != metadata['dart_revision']:
        raise RuntimeError('Cached OHOS runtime uses a different Dart revision')
    native = ohos_native_sdk()
    sdk = restore_headers()
    icu_data = sdk / 'third_party/icu/flutter/icudtl.dat'
    icu_hash = (CORE / 'icu_data.sha256').read_text().strip()
    if digest(icu_data) != icu_hash:
        raise RuntimeError('Locked runtime ICU data checksum mismatch')
    import re
    cxx_config = sdk / 'build/secondary/third_party/libcxx/config/__config_site'
    cxx_abi = {'namespace': re.search(r'^#define _LIBCPP_ABI_NAMESPACE (\S+)$', cxx_config.read_text(), re.M)[1],
               'version': int(re.search(r'^#define _LIBCPP_ABI_VERSION (\d+)$', cxx_config.read_text(), re.M)[1]),
               'config_sha256': digest(cxx_config)}
    if metadata.get('bundled_cxx_abi') != cxx_abi or ohos_info.get('bundled_cxx_abi') != cxx_abi:
        raise RuntimeError('--reuse-native C++ ABI differs from patched headers; run the default source build. Do not mix old bootstrap archives with the new ABI.')
    if target.exists():
        shutil.rmtree(target)
    shutil.copytree(source, target, copy_function=os.link,
                    ignore=shutil.ignore_patterns('resources.dm'))
    metadata['runtimes']['ohos-arm64'] = ohos_info['runtimes']['ohos-arm64']
    for name, entry in ohos_info['native_commands'].items():
        if name.startswith('dm_gen_snapshot_linux_'):
            metadata['native_commands'][name] = entry
    for path in ([] if args.core_only else cache.rglob('*.a')):
        destination = target / path.relative_to(cache)
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, destination)
    def replace_copy(src, relative):
        dest = target / relative
        if dest.exists():
            dest.unlink()
        shutil.copy2(src, dest)
    for header in (CORE / 'include').rglob('*.h'):
        replace_copy(header, 'include/' + header.relative_to(CORE / 'include').as_posix())
    (target / 'include/dm_runtime.h').unlink(missing_ok=True)
    replace_copy(ROOT / 'dm/native/runtime/tools/standalone.c', 'standalone.c')
    files = sorted(path for path in CORE.rglob('*') if path.is_file())
    core_hash = hashlib.sha256(b''.join(path.relative_to(CORE).as_posix().encode() + path.read_bytes() for path in files)).hexdigest()
    public_headers_id = digest_public_headers(sdk)
    android_sdk = Path(os.environ.get('ANDROID_HOME', os.environ.get('ANDROID_SDK_ROOT', str(Path.home() / 'Library/Android/sdk'))))
    explicit_ndk = os.environ.get('ANDROID_NDK_HOME') or os.environ.get('ANDROID_NDK_ROOT')
    if explicit_ndk:
        ndk = Path(explicit_ndk)
    else:
        candidates = sorted((android_sdk / 'ndk').iterdir()) if (android_sdk / 'ndk').is_dir() else []
        if not candidates:
            raise RuntimeError('Android NDK not found; set ANDROID_NDK_HOME')
        ndk = candidates[-1]
    llvm = ndk / 'toolchains/llvm/prebuilt/darwin-x86_64/bin'
    targets = {'macos-arm64': ('macosx', 'arm64-apple-macos14.0'),
               'ios-arm64': ('iphoneos', 'arm64-apple-ios15.0'),
               'ios-simulator-arm64': ('iphonesimulator', 'arm64-apple-ios15.0-simulator'),
               'android-arm64': ('', 'aarch64-linux-android24'),
               'ohos-arm64': ('', 'aarch64-linux-ohos')}
    for platform, variants in metadata['runtimes'].items():
        apple, triple = targets[platform]
        elf = not apple
        cc = str(llvm / 'clang++') if elf else subprocess.check_output(['xcrun', '--sdk', apple, '--find', 'clang++'], text=True).strip()
        base_flags = ['--target=' + triple, '-fPIC'] if elf else ['-target', triple, '-isysroot', subprocess.check_output(['xcrun', '--sdk', apple, '--show-sdk-path'], text=True).strip()]
        if platform == 'ohos-arm64':
            base_flags += ['--sysroot=' + str(native / 'sysroot'), '-D__MUSL__', '-D__OHOS__', '-D_LIBCPP_HAS_MUSL_LIBC']
        for mode, runtime in variants.items():
            work = OUT / 'runtime-core' / platform / mode
            work.mkdir(parents=True, exist_ok=True)
            build_id = 'dm-abi8-' + metadata['dart_revision'] + '-' + platform + '-' + mode + '-' + core_hash[:16]
            objects = []
            for file in [*sorted((CORE / 'src').glob('*.cc')), sdk / 'runtime/bin/native_assets_api_impl.cc']:
                obj = work / (file.stem + '.o')
                flags = ['-std=c++20', '-fno-exceptions', '-fno-rtti', '-Wall', '-Wextra', '-Werror', '-O2', '-g', '-fvisibility=hidden',
                         '-DHOST_ARCH_ARM64', '-DTARGET_ARCH_ARM64', '-DDART_PRECOMPILED_RUNTIME', '-DDM_RUNTIME_BUILD_ID=' + json.dumps(build_id),
                         '-DDM_PUBLIC_HEADERS_ID=' + json.dumps(public_headers_id), '-DDM_DART_REVISION=' + json.dumps(metadata['dart_revision']),
                         '-DDM_TARGET_ABI=' + json.dumps(platform), '-isystem', str(sdk / 'runtime/include'),
                         '-DPRODUCT' if mode == 'release' else '-DSUPPORT_PERFETTO',
                         '-isystem', str(sdk / 'runtime'), '-isystem', str(sdk / 'third_party/boringssl/src/include'), '-I' + str(CORE / 'include'), '-I' + str(CORE / 'src')]
                flags += ['-isystem', str(sdk / 'third_party/icu/source/common')]
                if file.name == 'icu_data.cc':
                    flags += ['-DDM_ICU_DATA_FILE=' + json.dumps(str(icu_data), ensure_ascii=False)]
                if elf:
                    flags += ['-fno-exceptions', '-fno-rtti', '-nostdinc++', '-D_LIBCPP_DISABLE_AVAILABILITY=1',
                              '-isystem', str(sdk / 'third_party/libcxx/include'), '-isystem', str(sdk / 'third_party/libcxxabi/include'),
                              '-isystem', str(sdk / 'build/secondary/third_party/libcxx/config')]
                run([cc, *base_flags, *flags, *(['-Wno-unused-parameter'] if file.name == 'native_assets_api_impl.cc' else []), '-c', file, '-o', obj])
                objects.append(obj)
            # Replace dm core and its prior callback helper, including historical
            # positional member names. Upstream VM objects/DWARF stay unchanged;
            # source and bootstrap archives are never edited.
            upstream = work / 'upstream.a'
            shutil.copy2((cache if platform == 'ohos-arm64' else source) / runtime['archive'], upstream)
            ar = str(llvm / 'llvm-ar') if elf else '/usr/bin/ar'
            members = subprocess.check_output([ar, 't', str(upstream)], text=True).splitlines()
            obsolete = [name for name in members if name in {'dm_runtime.o', 'dart_adapter.o', 'runtime_arguments.o', 'c_executor.o', 'task_runner.o', 'native_assets_api_impl.o', 'process_initialization.o', 'icu_data.o', 'dm_api.o'} or re.fullmatch(r'input\d+\.o', name)]
            named_core = {'dm_runtime.o', 'dart_adapter.o', 'runtime_arguments.o', 'c_executor.o', 'task_runner.o'}
            positional_core = {f'input{i}.o' for i in range(5)}
            old_core = set(obsolete)
            if not (named_core <= old_core or positional_core <= old_core):
                raise RuntimeError('Missing old dm core objects: ' + str(obsolete))
            run([ar, 'd', upstream, *obsolete])
            archive = target / runtime['archive']
            archive.unlink()
            if elf:
                shutil.copy2(upstream, archive)
                run([ar, 'r', archive, *objects])
            else:
                run(['xcrun', 'libtool', '-static', '-o', archive, *objects, upstream])
            runtime.update(sha256=digest(archive), build_id=build_id)
            upstream.unlink()
            for obj in objects:
                obj.unlink()
            print('DM_CORE_REBUILT', platform, mode, flush=True)
    metadata.update(abi=8, protocol=4, core_sha256=core_hash, icu_data_sha256=icu_hash, extension_api={'major': 1, 'minor': 0, 'public_headers_id': public_headers_id})
    (target / 'sdk.json').unlink()
    (target / 'sdk.json').write_text(json.dumps(metadata, indent=2) + '\n')
    if not args.core_only:
        from rebuild_aot_driver import rebuild as rebuild_driver
        rebuild_driver(target)
        from rebuild_jit import rebuild as rebuild_jit
        rebuild_jit(target)
    metadata = json.loads((target / 'sdk.json').read_text())
    proof = {'complete': True, 'scope': 'current dm core with verified upstream caches',
             'source_lock_sha256': digest(ROOT / 'required/sources.lock.json'),
             'patch_manifest_sha256': digest(ROOT / 'required/patches/manifest.json'),
             'resources_sha256': digest(target / 'sdk.json'),
             'ohos_cache_proof': str(ohos_proof.relative_to(ROOT)),
             'runtimes': metadata['runtimes'], 'native_modules': metadata['native_commands']}
    proof_path = (target.parent / 'core-rebuild.json') if args.core_only else OUT / 'metadata/core-rebuild.json'
    proof_path.parent.mkdir(parents=True, exist_ok=True)
    proof_path.write_text(json.dumps(proof, indent=2) + '\n')
    if not args.core_only:
        shutil.rmtree(cache)
    print('DM_CORE_RESOURCES_READY', target, flush=True)

if __name__ == '__main__':
    try:
        main()
    except RuntimeError as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
