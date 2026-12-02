#!/usr/bin/env python3
"""Pack and restore locked bootstrap link inputs, using only Python's stdlib."""
import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import shutil
import tarfile

EXCLUDED = {'resources.dm', 'include/analyze_snapshot_api.h', 'include/dart_embedder_api.h'}
ALIASES = {f'platform/{name}': f'dart-sdk/lib/_internal/{name}'
           for name in ['vm_platform.dill', 'vm_platform_product.dill']}

def digest(path):
    result = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            result.update(block)
    return result.hexdigest()

def valid_name(name):
    path = PurePosixPath(name)
    if not name or path.is_absolute() or '..' in path.parts or path.as_posix() != name:
        raise RuntimeError('Invalid bootstrap resource path: ' + name)

def pack(source, archive, manifest):
    source, archive, manifest = map(Path, (source, archive, manifest))
    if archive.exists() or manifest.exists():
        raise RuntimeError('Use new archive and manifest paths')
    files = {}
    for name, original in ALIASES.items():
        if digest(source / name) != digest(source / original):
            raise RuntimeError('Platform Kernel mismatch: ' + name)
    with tarfile.open(archive, 'w:xz', preset=3, format=tarfile.PAX_FORMAT) as package:
        for path in sorted(source.rglob('*')):
            if path.is_symlink():
                raise RuntimeError('Unexpected bootstrap resource symlink: ' + str(path))
            if not path.is_file():
                continue
            name = path.relative_to(source).as_posix()
            if name in EXCLUDED or name in ALIASES:
                continue
            if path.name == '.DS_Store' or path.name.startswith('._'):
                continue
            files[name] = {'sha256': digest(path), 'bytes': path.stat().st_size}
            info = package.gettarinfo(str(path), arcname=name)
            info.uid = info.gid = info.mtime = 0
            info.uname = info.gname = ''
            info.mode = 0o644
            info.pax_headers = {}
            with path.open('rb') as stream:
                package.addfile(info, stream)
    metadata = {'schema': 1, 'archive': archive.name, 'sha256': digest(archive),
                'files': files, 'copies': ALIASES,
                'excluded': sorted(EXCLUDED)}
    manifest.write_text(json.dumps(metadata, indent=2) + '\n')
    return metadata

def restore(archive, manifest, destination):
    archive, manifest, destination = map(Path, (archive, manifest, destination))
    metadata = json.loads(manifest.read_text())
    if metadata['schema'] != 1 or archive.name != metadata['archive'] or digest(archive) != metadata['sha256']:
        raise RuntimeError('Bootstrap resource archive checksum mismatch')
    for name in metadata['files']:
        valid_name(name)
    for name, original in metadata['copies'].items():
        valid_name(name)
        valid_name(original)
        if name in metadata['files'] or original not in metadata['files']:
            raise RuntimeError('Invalid bootstrap resource copy: ' + name)
    temporary = destination.with_name(destination.name + '-unpack')
    if temporary.exists():
        shutil.rmtree(temporary)
    temporary.mkdir(parents=True)
    try:
        seen = set()
        with tarfile.open(archive, 'r:xz') as package:
            for member in package:
                name = member.name
                valid_name(name)
                if not member.isfile() or name not in metadata['files'] or name in seen:
                    raise RuntimeError('Unexpected bootstrap resource member: ' + name)
                expected = metadata['files'][name]
                if member.size != expected['bytes']:
                    raise RuntimeError('Bootstrap resource size mismatch: ' + name)
                target = temporary / name
                target.parent.mkdir(parents=True, exist_ok=True)
                value = hashlib.sha256()
                with package.extractfile(member) as stream, target.open('wb') as output:
                    for block in iter(lambda: stream.read(1024 * 1024), b''):
                        value.update(block)
                        output.write(block)
                target.chmod(0o644)
                if value.hexdigest() != expected['sha256']:
                    raise RuntimeError('Bootstrap resource checksum mismatch: ' + name)
                seen.add(name)
        if seen != set(metadata['files']):
            raise RuntimeError('Missing bootstrap resource members')
        for name, original in metadata['copies'].items():
            target = temporary / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(temporary / original, target)
        if destination.exists():
            shutil.rmtree(destination)
        temporary.rename(destination)
    finally:
        if temporary.exists():
            shutil.rmtree(temporary)
    return metadata

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    create = commands.add_parser('pack')
    create.add_argument('--source', required=True)
    for command in [create, commands.add_parser('restore')]:
        command.add_argument('--archive', required=True)
        command.add_argument('--manifest', required=True)
    commands.choices['restore'].add_argument('--out', required=True)
    args = parser.parse_args()
    if args.command == 'pack':
        info = pack(args.source, args.archive, args.manifest)
    else:
        info = restore(args.archive, args.manifest, args.out)
    print('DM_BOOTSTRAP_RESOURCES_PASS', args.command, len(info['files']), 'files')

if __name__ == '__main__':
    main()
