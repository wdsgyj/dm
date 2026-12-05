#!/usr/bin/env python3
"""Rebuild only the SDK AOT CLI driver from locked offline sources.

The upstream VM and dm core archives are reused unchanged. This is also used
by --reuse-native, whose locked bootstrap predates linked snapshot callbacks.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile

ROOT = Path(__file__).resolve().parents[3]


def digest(path):
    value = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def restore_sources(resources, name):
    resources = Path(resources).resolve()
    metadata = json.loads((resources / 'sdk.json').read_text())
    work = ROOT / 'build' / name
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)
    lock = json.loads((ROOT / 'required/sources.lock.json').read_text())['sources']
    for source in lock:
        name = source['id']
        if not (name in {'dart-sdk', 'dart-git-identity'} or
                name.startswith('third_party/') and name != 'third_party/binaryen/src'):
            continue
        archive = ROOT / 'required' / source['archive']
        if digest(archive) != source['sha256']:
            raise RuntimeError('Offline source checksum mismatch: ' + name)
        destination = work / source['path']
        destination.mkdir(parents=True, exist_ok=True)
        with tarfile.open(archive) as package:
            for member in package:
                if Path(member.name).is_absolute() or '..' in Path(member.name).parts:
                    raise RuntimeError('Invalid source member: ' + member.name)
        subprocess.run(['tar', '-xpf', str(archive), '-C', str(destination)], check=True)
    sdk = work / 'projects/upstream/dart-sdk-stable'
    (sdk / '.git/refs').mkdir(parents=True, exist_ok=True)
    (sdk / '.git/config').write_text('[core]\nrepositoryformatversion = 0\nfilemode = true\nbare = false\n')
    for source, destination in [('dm/native/commands', 'projects/dm/native'),
                                ('dm/native/runtime', 'projects/runtime'),
                                ('required/patches', 'projects/patches')]:
        shutil.copytree(ROOT / source, work / destination,
                        ignore=shutil.ignore_patterns('__pycache__', '.DS_Store'))
    tools = work / 'toolchains'
    (tools / 'gn').mkdir(parents=True)
    shutil.copy2(ROOT / 'required/tools/gn', tools / 'gn/gn')
    # Driver-only Ninja targets do not need a Dart executable. Keep SDK data
    # discovery offline and explicit without copying another SDK or VM.
    (tools / 'dart-sdk').symlink_to(ROOT / 'build/resources/bootstrap/dart-sdk')
    (tools / 'dependencies.json').write_text(json.dumps([
        s for s in lock if s['id'].startswith('third_party/')]))
    environment = dict(os.environ, DM_OFFLINE='1', DM_ROOT=str(work))
    subprocess.run([sys.executable, '-B', str(work / 'projects/runtime/tools/prepare_upstream.py')],
                   cwd=work, env=environment, check=True)
    return work, metadata, environment


def rebuild(resources):
    resources = Path(resources).resolve()
    work, metadata, environment = restore_sources(resources, 'aot-driver')
    tools = work / 'toolchains'
    subprocess.run([sys.executable, '-B', str(work / 'projects/dm/native/build_runtime_command.py')],
                   cwd=work, env=environment, check=True)
    built = tools / 'inprocess/dartaotruntime'
    info = json.loads((built / 'build.json').read_text())
    destination = metadata['native_commands']['dm_dartaotruntime_main']['archive']
    (resources / destination).unlink()
    shutil.copy2(built / 'libdartaotruntime-driver.a', resources / destination)
    metadata['native_commands']['dm_dartaotruntime_main'].update(
        sha256=info['archive_sha256'], linked_service_snapshot=1)
    (resources / 'sdk.json').unlink()
    (resources / 'sdk.json').write_text(json.dumps(metadata, indent=2) + '\n')
    proof = ROOT / 'build/metadata/aot-driver-rebuild.json'
    proof.parent.mkdir(parents=True, exist_ok=True)
    proof.write_text(json.dumps(dict(info,
        source_lock_sha256=digest(ROOT / 'required/sources.lock.json'),
        patch_manifest_sha256=digest(ROOT / 'required/patches/manifest.json')),
        indent=2) + '\n')
    shutil.rmtree(work)
    print('DM_AOT_DRIVER_REBUILT', info['archive_sha256'], flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--resources', type=Path, required=True)
    rebuild(parser.parse_args().resources)
