#!/usr/bin/env python3
"""Offline source-build maintenance. All compilers are host tools or linked dm.

No network/fetch fallback exists here. Python only maintains the upstream C++
build; consumers of the resulting dm SDK do not need Python/GN/CMake/Ninja.
"""
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tarfile

ROOT = Path(__file__).resolve().parents[3]
PROJECT = ROOT / 'dm'
REQUIRED = ROOT / 'required'
OUT = ROOT / 'build'
WORK = OUT / 'native'
WORKSPACE = OUT / 'workspace'

def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(chunk)
    return value.hexdigest()

def read(path):
    return json.loads(path.read_text())

def save(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2) + '\n')

def patch_baselines():
    sys.path.insert(0, str(REQUIRED / 'patches'))
    from upstream_patches import validate_sources
    validate_sources(read(REQUIRED / 'sources.lock.json')['sources'])

def native_inputs():
    # Include bridges, patch files/helper and runtime maintenance, including new
    # or removed files. A changed patch must invalidate resumed command modules.
    inputs = {}
    for directory in ['dm/native/commands', 'dm/native/runtime', 'dm/native/tool', 'required/patches']:
        for path in (ROOT / directory).rglob('*'):
            if path.is_file() and '__pycache__' not in path.parts and path.name != '.DS_Store':
                inputs[path.relative_to(ROOT).as_posix()] = digest(path)
    inputs['required/metadata/vendor.json'] = digest(REQUIRED / 'metadata/vendor.json')
    sys.path.insert(0, str(PROJECT / 'native/runtime/tools'))
    from host_tools import ohos_native_sdk
    inputs['configuration:ohos'] = str(ohos_native_sdk())
    return inputs

def check(reuse):
    from host_preflight import inspect_tools
    policy = read(REQUIRED / 'host-tools.json')
    tools = inspect_tools(REQUIRED, policy, reuse)
    manifest = read(REQUIRED / 'offline.json')
    modified = []
    for relative, expected in manifest['files'].items():
        path = ROOT / relative
        if not path.is_file() or digest(path) != expected:
            if relative.startswith(('dm/', 'required/patches/', 'required/metadata/')) or relative == 'build.sh':
                modified.append(relative)
            else:
                raise RuntimeError('Offline input checksum mismatch: ' + relative)
    for directory in ['required/sources', 'required/tools']:
        for path in (ROOT / directory).rglob('*'):
            if path.is_file() and path.name != '.DS_Store' and path.relative_to(ROOT).as_posix() not in manifest['files']:
                raise RuntimeError('Unrecorded offline dependency: ' + str(path.relative_to(ROOT)))
    patch_baselines()
    actual = {'policy': policy, 'mode': 'reuse-native' if reuse else 'from-source',
              'tools': tools, 'modified_project_files': modified}
    save(OUT / 'metadata/host-tools.actual.json', actual)
    print('DM_OFFLINE_INPUTS_PASS', len(manifest['files']), flush=True)

def stage_workspace(prepared=False):
    """Build a disposable real Pub workspace, leaving source and inputs clean."""
    from vendor_sources import restore as restore_vendor
    if not prepared:
        restore_vendor(REQUIRED, OUT / 'vendor')
    shutil.rmtree(WORKSPACE, ignore_errors=True)
    shutil.copytree(PROJECT, WORKSPACE, ignore=shutil.ignore_patterns(
        '__pycache__', '.DS_Store', '._*', '.dart_tool', 'pubspec.lock'))
    spec = read(WORKSPACE / 'pubspec.yaml')
    for group in ['dependencies', 'dependency_overrides']:
        for dependency in spec.get(group, {}).values():
            if isinstance(dependency, dict) and dependency.get('path', '').startswith('../build/vendor/'):
                dependency['path'] = '../vendor/' + Path(dependency['path']).name
    save(WORKSPACE / 'pubspec.yaml', spec)
    packages = read(REQUIRED / 'metadata/vendor.json')['packages']
    def language(spec):
        import re
        match = re.search(r'(\d+)[.](\d+)', spec.get('environment', {}).get('sdk', '3.0'))
        return match[1] + '.' + match[2]
    config = {'configVersion': 2, 'packages': [
        {'name': name, 'rootUri': '../../vendor/' + name + '/',
         'packageUri': 'lib/', 'languageVersion': language(info['pubspec'])}
        for name, info in packages.items()]}
    local_packages = [('dm', '../')]
    for member in spec.get('workspace', []):
        text = (WORKSPACE / member / 'pubspec.yaml').read_text()
        if text.lstrip().startswith('{'):
            name = json.loads(text)['name']
        else:
            import re
            name = re.search(r'^name:\s*([a-z][a-z0-9_]*)\s*$', text, re.M).group(1)
        local_packages.append((name, '../' + member + '/'))
    for name, uri in local_packages:
        config['packages'].append({'name': name, 'rootUri': uri, 'packageUri': 'lib/',
                                   'languageVersion': language(spec) if name == 'dm' else '3.14'})
    save(WORKSPACE / '.dart_tool/package_config.json', config)
    if not prepared:
        stage_bootstrap()
    print('DM_WORKSPACE_READY', WORKSPACE, flush=True)

def stage_bootstrap():
    from bootstrap_resources import restore
    restore(REQUIRED / 'tools/bootstrap/resources.tar.xz',
            REQUIRED / 'tools/bootstrap/resources.json', OUT / 'resources/bootstrap')
    # The locked seed predates the public dm_api.h split. Its session ABI is
    # unchanged; make the relocated internal declaration available to stage1
    # without modifying the verified archive or exposing it as the public API.
    internal = OUT / 'resources/bootstrap/include/internal/dm_session.h'
    internal.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(PROJECT / 'native/runtime/core/include/internal/dm_session.h', internal)

def run(command, label, *, env=None, cwd=None):
    log = OUT / 'logs/native' / (label + '.log')
    log.parent.mkdir(parents=True, exist_ok=True)
    print('Building ' + label + ' ...', flush=True)
    with log.open('w') as stream:
        result = subprocess.run(list(map(str, command)), stdout=stream, stderr=subprocess.STDOUT, env=env, cwd=cwd)
    if result.returncode:
        print(log.read_text(errors='replace')[-12000:], file=sys.stderr)
        raise RuntimeError(label + ' failed; see ' + str(log))

def stage_native_sources():
    for source, destination in [('commands', 'projects/dm/native'), ('runtime', 'projects/runtime'), ('upstream', 'docs/upstream')]:
        target = WORK / destination
        shutil.rmtree(target, ignore_errors=True)
        shutil.copytree(PROJECT / 'native' / source, target, ignore=shutil.ignore_patterns('__pycache__', '.DS_Store'))
    # Replace the overlay directory so removed patches cannot survive --resume.
    shutil.rmtree(WORK / 'projects/patches', ignore_errors=True)
    shutil.copytree(REQUIRED / 'patches', WORK / 'projects/patches', ignore=shutil.ignore_patterns('__pycache__', '.DS_Store'))

def prepare_resources(stage1, resources, environment):
    # Stage1 deliberately still links the locked bootstrap's Product JIT. Do
    # not execute Dart source there using the new final-SDK JIT lifecycle. Its
    # AOT frontend/backend are already available: build this maintenance tool
    # as an ordinary standalone AOT program, then run it before stage2 links
    # the freshly rebuilt JIT. Neither step starts a second active VM.
    executable = WORK / 'toolchains/maintenance/prepare'
    executable.parent.mkdir(parents=True, exist_ok=True)
    run([stage1, 'dart', 'compile', 'exe',
         '--packages=' + str(WORKSPACE / '.dart_tool/package_config.json'),
         '-o', executable, WORKSPACE / 'tool/prepare.dart'],
        'compile-prepare', env=environment, cwd=WORKSPACE)
    run([executable, resources], 'prepare-resources', env=environment, cwd=WORKSPACE)


def native():
    # A resumed build can retain commands already built from these exact locked
    # sources/scripts. Runtime archives are always rebuilt/rechecked by Ninja.
    patch_baselines()
    inputs = native_inputs()
    reuse_commands = False
    previous_path = OUT / 'metadata/source-build.json'
    if os.environ.get('DM_RESUME_NATIVE') == '1' and previous_path.exists():
        previous = read(previous_path)
        expected = sorted(m['sha256'] for m in previous['native_modules'].values())
        found = []
        for metadata in (WORK / 'toolchains/inprocess').rglob('build.json'):
            info = read(metadata)
            for archive in metadata.parent.glob('*.a'):
                if digest(archive) == info['archive_sha256']:
                    found.append(info['archive_sha256'])
        reuse_commands = (previous.get('complete') is True and previous.get('native_inputs') == inputs and len(expected) == 11 and
            expected == sorted(found) and previous['source_lock_sha256'] == digest(REQUIRED / 'sources.lock.json'))
    stage_native_sources()
    lock = read(REQUIRED / 'sources.lock.json')
    for source in lock['sources']:
        archive = REQUIRED / source['archive']
        if digest(archive) != source['sha256']:
            raise RuntimeError('Source archive checksum mismatch: ' + source['id'])
        destination = WORK / source['path']
        destination.mkdir(parents=True, exist_ok=True)
        # Sources are locked, but still reject absolute/traversing member paths.
        with tarfile.open(archive) as package:
            for member in package:
                if Path(member.name).is_absolute() or '..' in Path(member.name).parts:
                    raise RuntimeError('Invalid source member: ' + member.name)
        subprocess.run(['tar', '-xpf', str(archive), '-C', str(destination)], check=True)
    sdk = WORK / 'projects/upstream/dart-sdk-stable'
    # Git requires refs/ even for a detached HEAD; tar omits this empty directory.
    (sdk / '.git/refs').mkdir(parents=True, exist_ok=True)
    (sdk / '.git/config').write_text('[core]\nrepositoryformatversion = 0\nfilemode = true\nbare = false\n')
    expected = next(s['revision'] for s in lock['sources'] if s['id'] == 'dart-sdk')
    if subprocess.check_output(['git', '-C', str(sdk), 'rev-parse', 'HEAD'], text=True).strip() != expected:
        raise RuntimeError('Restored Git identity differs from source lock')
    tools = WORK / 'toolchains'
    (tools / 'gn').mkdir(parents=True, exist_ok=True)
    shutil.copy2(REQUIRED / 'tools/gn', tools / 'gn/gn')
    facade = tools / 'dart-sdk'
    shutil.copytree(OUT / 'resources/bootstrap/dart-sdk', facade, dirs_exist_ok=True)
    stage1 = OUT / 'stages/stage1/dm'
    for relative, command in [('bin/dart', 'dart'), ('bin/utils/gen_snapshot', 'gen_snapshot')]:
        path = facade / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('#!/bin/sh\nexec ' + shlex.quote(str(stage1)) + ' ' + command + ' "$@"\n')
        path.chmod(0o755)
    save(tools / 'dependencies.json', [s for s in lock['sources'] if s['id'].startswith('third_party/')])
    env = dict(os.environ, DM_OFFLINE='1', DM_ROOT=str(WORK), DM_DART_PROJECT=str(WORKSPACE), DM_BOOTSTRAP_DM=str(stage1))
    run([sys.executable, WORK / 'projects/runtime/tools/prepare_upstream.py'], 'prepare-source', env=env)
    for name in ['macos', 'ios', 'ios_simulator']:
        for mode in ['release', 'profile']:
            run([sys.executable, WORK / 'projects/runtime/tools/build_apple_runtime.py', name, '--runtime-mode', mode,
                 '--jobs', os.environ.get('DM_JOBS', '8')], name + '-' + mode, env=env)
    for mode in ['release', 'profile']:
        run([sys.executable, WORK / 'projects/runtime/tools/build_android_runtime.py', '--runtime-mode', mode,
             '--jobs', os.environ.get('DM_JOBS', '8')], 'android-' + mode, env=env)
    for mode in ['release', 'profile']:
        run([sys.executable, WORK / 'projects/runtime/tools/build_ohos_runtime.py', '--runtime-mode', mode,
             '--jobs', os.environ.get('DM_JOBS', '8')], 'ohos-' + mode, env=env)
    if reuse_commands:
        print('Reusing verified command archives from the preceding locked source build', flush=True)
    else:
        run([sys.executable, WORK / 'projects/dm/native/build_backend.py', '--target', 'all', '--mode', 'all',
             '--jobs', os.environ.get('DM_JOBS', '8')], 'snapshot-backends', env=env)
        for name in ['jit_command', 'runtime_command', 'wasm_opt']:
            run([sys.executable, WORK / ('projects/dm/native/build_' + name + '.py')], name, env=env)
    resources = OUT / 'resources/rebuilt'
    prepare_resources(stage1, resources, env)
    save(OUT / 'metadata/source-build.json', {'complete': True, 'source_lock_sha256': digest(REQUIRED / 'sources.lock.json'),
         'native_commands_reused': reuse_commands,
         'native_inputs': inputs,
         'resources_sha256': digest(resources / 'sdk.json'), 'native_modules': read(resources / 'sdk.json')['native_commands']})
    # Retain objects until the SDK passes acceptance and is published. A failed
    # downstream stage must not force a new native compilation on --resume.
    print('DM_OFFLINE_NATIVE_PASS', flush=True)

def main():
    command = sys.argv[1]
    if command == 'check':
        check('--reuse-native' in sys.argv[2:])
    elif command == 'workspace':
        stage_workspace(prepared='--prepared' in sys.argv[2:])
    elif command == 'vendor':
        from vendor_sources import restore
        restore(REQUIRED, OUT / 'vendor')
    elif command == 'bootstrap':
        stage_bootstrap()
    elif command == 'native':
        native()
    else:
        raise RuntimeError('Unknown maintenance command: ' + command)

if __name__ == '__main__':
    from host_preflight import HostToolsError
    try:
        main()
    except HostToolsError as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
