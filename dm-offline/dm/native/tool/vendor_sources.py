#!/usr/bin/env python3
"""Restore Dart dependency packages from the existing locked source archives."""
import hashlib
import json
from pathlib import Path, PurePosixPath
import shutil
import tarfile
import sys
import tempfile


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def valid_path(name):
    path = PurePosixPath(name)
    if not name or path.is_absolute() or '..' in path.parts or path.as_posix() != name:
        raise RuntimeError('Invalid vendor path: ' + name)


def files(required, *, verify_archives=True):
    metadata = json.loads((required / 'metadata/vendor.json').read_text())
    if metadata['schema'] != 2:
        raise RuntimeError('Unsupported vendor source metadata')
    packages = metadata['packages']
    expected = metadata['files']
    for name in expected:
        valid_path(name)
    seen = set()

    def checked(name, content):
        valid_path(name)
        if name in seen or name not in expected or hashlib.sha256(content).hexdigest() != expected[name]:
            raise RuntimeError('Vendor source checksum mismatch: ' + name)
        seen.add(name)
        return name, content

    for name, info in packages.items():
        if info['pubspec']['name'] != name:
            raise RuntimeError('Vendor pubspec name mismatch: ' + name)
        yield checked(name + '/pubspec.yaml', (json.dumps(info['pubspec'], indent=2) + '\n').encode())
    extras = {}
    for name, info in packages.items():
        for target, original in info['extra_files'].items():
            extras.setdefault(original['source'], {}).setdefault(original['path'], []).append(name + '/' + target)
    locks = json.loads((required / 'sources.lock.json').read_text())['sources']
    available = {entry['id'] for entry in locks}
    if not ({info['source'] for info in packages.values()} | set(extras)) <= available:
        raise RuntimeError('Vendor source is missing from the source lock')
    for source in locks:
        selected = {name: info for name, info in packages.items() if info['source'] == source['id']}
        supporting = extras.get(source['id'], {})
        if not selected and not supporting:
            continue
        archive = required / source['archive']
        if verify_archives and digest(archive) != source['sha256']:
            raise RuntimeError('Vendor source archive checksum mismatch: ' + source['id'])
        with tarfile.open(archive) as package:
            for member in package:
                path = member.name.removeprefix('./')
                targets = list(supporting.get(path, []))
                for name, info in selected.items():
                    prefix = '' if info['prefix'] == '.' else info['prefix'].rstrip('/') + '/'
                    if not path.startswith(prefix):
                        continue
                    relative = path[len(prefix):]
                    if relative.split('/')[0] in info['implementation'] and not any(
                            part in {'.dart_tool', '__pycache__', '.DS_Store'} or part.startswith('._')
                            for part in PurePosixPath(relative).parts):
                        if member.isdir():
                            continue
                        targets.append(name + '/' + relative)
                if not targets:
                    continue
                valid_path(path)
                if not member.isfile():
                    raise RuntimeError('Vendor source must be a regular file: ' + path)
                content = package.extractfile(member).read()
                for target in targets:
                    yield checked(target, content)
    if seen != set(expected):
        raise RuntimeError('Vendor source archive is missing files: ' + str(sorted(set(expected) - seen)))


def package_fingerprints(metadata):
    """Fingerprint original file indices; reviewed patches are tracked separately."""
    return {name: hashlib.sha256(json.dumps(
        {path: value for path, value in metadata['files'].items() if path.startswith(name + '/')},
        sort_keys=True, separators=(',', ':')).encode()).hexdigest()
        for name in metadata['packages']}


def restore(required, destination):
    temporary = destination.with_name(destination.name + '-unpack')
    if temporary.exists():
        shutil.rmtree(temporary)
    temporary.mkdir(parents=True)
    count = 0
    try:
        for name, content in files(required):
            target = temporary / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(content)
            count += 1
        if (required / 'patches/manifest.json').is_file():
            # Verify original archive contents first; apply the reviewed Dart
            # overlays only to the generated vendor copy, never to locked inputs.
            sys.path.insert(0, str(required / 'patches'))
            from upstream_patches import manifest, prepare
            patches = manifest()['components']['dart-sdk']
            metadata = json.loads((required / 'metadata/vendor.json').read_text())
            with tempfile.TemporaryDirectory(prefix='dm-vendor-patch-') as work:
                original = Path(work) / 'original'
                overlay = Path(work) / 'overlay'
                mapped = {}
                for patch in patches['patches']:
                    for path in patch['files']:
                        for name, info in metadata['packages'].items():
                            prefix = info['prefix'].rstrip('/') + '/'
                            if info['source'] == 'dart-sdk' and path.startswith(prefix):
                                generated = temporary / name / path[len(prefix):]
                                if generated.is_file():
                                    mapped[path] = generated
                                    target = original / path
                                    target.parent.mkdir(parents=True, exist_ok=True)
                                    shutil.copy2(generated, target)
                if mapped:
                    prepare('dart-sdk', original, revision=patches['revision'], output=overlay)
                    for path, generated in mapped.items():
                        shutil.copy2(overlay / path, generated)
        if destination.exists():
            shutil.rmtree(destination)
        temporary.rename(destination)
    finally:
        if temporary.exists():
            shutil.rmtree(temporary)
    print('DM_VENDOR_SOURCES_PASS', count, 'files')
