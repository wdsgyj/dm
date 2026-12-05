#!/usr/bin/env python3
"""Maintenance-only import of fixed application Pub materials; never called by build.sh."""

import argparse
import hashlib
import io
import json
from pathlib import Path
import tarfile
import urllib.request

from import_flutter import ROOT, digest
from import_pub import yaml_documents

FIXED = {'characters': '1.4.1', 'material_color_utilities': '0.13.0',
         'flutter_lints': '6.0.0', 'cupertino_icons': '1.0.8'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--reference-pub', required=True, type=Path)
    parser.add_argument('--fetch-missing', action='store_true')
    args = parser.parse_args()
    expected = next(x for x in json.loads((ROOT / 'required/materials.json').read_text())
                    ['reference_kit']['source_archive_payloads'] if x['Path'] == 'inputs/pub.tar.gz')
    if digest(args.reference_pub) != expected['SHA256']:
        raise RuntimeError('Reference Pub identity mismatch')
    vendor = json.loads((ROOT.parent / 'dm-offline/required/metadata/vendor.json').read_text())['packages']
    if set(FIXED) & set(vendor):
        raise RuntimeError('Application materials duplicate dm package providers')
    payloads = {name: {} for name in FIXED}
    provenance = {}
    prefixes = {name + '-' + version: name for name, version in FIXED.items()}
    with tarfile.open(args.reference_pub, 'r|gz') as archive:
        for member in archive:
            parts = member.name.split('/')
            if len(parts) < 6 or '/'.join(parts[:4]) != 'cache/pub/hosted/pub.dev' or parts[4] not in prefixes:
                continue
            name = prefixes[parts[4]]
            relative = Path(*parts[5:])
            if relative.is_absolute() or '..' in relative.parts or not (member.isdir() or member.isfile()):
                raise RuntimeError('Unsafe reference Pub member')
            if member.isfile():
                payloads[name][relative.as_posix()] = (archive.extractfile(member).read(), member.mode)
                provenance[name] = {'provider': 'verified-reference-pub', 'sha256': expected['SHA256']}
    for name, files in payloads.items():
        if files:
            continue
        if not args.fetch_missing:
            raise RuntimeError('Missing fixed package; use --fetch-missing explicitly: ' + name)
        url = 'https://pub.dev/api/packages/' + name + '/versions/' + FIXED[name]
        with urllib.request.urlopen(url, timeout=30) as response:
            info = json.load(response)
        with urllib.request.urlopen(info['archive_url'], timeout=30) as response:
            data = response.read()
        if hashlib.sha256(data).hexdigest() != info['archive_sha256']:
            raise RuntimeError('Hosted archive digest mismatch: ' + name)
        with tarfile.open(fileobj=io.BytesIO(data)) as archive:
            for member in archive:
                path = Path(member.name)
                if path.is_absolute() or '..' in path.parts or not (member.isdir() or member.isfile()):
                    raise RuntimeError('Unsafe hosted Pub member')
                if member.isfile():
                    files[path.as_posix()] = (archive.extractfile(member).read(), member.mode)
        provenance[name] = {'provider': 'pub.dev-fixed-version', 'metadata_url': url,
                            'archive_url': info['archive_url'], 'archive_sha256': info['archive_sha256']}
    specs = yaml_documents([payloads[name]['pubspec.yaml'][0].decode() for name in FIXED])
    packages = {}
    for name, spec in zip(FIXED, specs):
        if spec['name'] != name or str(spec['version']) != FIXED[name]:
            raise RuntimeError('Package name/version mismatch: ' + name)
        packages[name] = {'pubspec': spec, 'provenance': provenance[name],
                          'files': {p: hashlib.sha256(data).hexdigest() for p, (data, _) in payloads[name].items()}}
    destination = ROOT / 'required/sources/flutter-app-pub.tar.gz'
    with tarfile.open(destination, 'w:gz', format=tarfile.PAX_FORMAT) as archive:
        for name, files in sorted(payloads.items()):
            for path, (data, mode) in sorted(files.items()):
                member = tarfile.TarInfo(name + '/' + path)
                member.mode = mode
                member.size = len(data)
                archive.addfile(member, io.BytesIO(data))
    lock = ROOT / 'required/app-packages.lock.json'
    previous = json.loads(lock.read_text()) if lock.is_file() else {}
    lock.write_text(json.dumps({'schema': 1, 'selection': 'Flutter framework, templates and test materials; shared packages use dm',
        'dm_vendor_sha256': digest(ROOT.parent / 'dm-offline/required/metadata/vendor.json'),
        'packages': packages,
        **{name: previous[name] for name in ('dm_source_packages', 'metadata_overlay', 'dm_sources_sha256') if name in previous}}, indent=2) + '\n')
    source_lock = ROOT / 'required/sources.lock.json'
    data = json.loads(source_lock.read_text())
    data['sources'] = [entry for entry in data['sources'] if entry['id'] != 'flutter-app-pub']
    data['sources'].append({'id': 'flutter-app-pub', 'archive': str(destination.relative_to(ROOT / 'required')),
        'sha256': digest(destination), 'bytes': destination.stat().st_size,
        'format': 'locked-app-pub-packages', 'packages_lock': 'app-packages.lock.json',
        'packages_lock_sha256': digest(lock), 'native_rebuild_required': False})
    source_lock.write_text(json.dumps(data, indent=2) + '\n')
    print('Imported fixed application packages:', ', '.join(packages), destination.stat().st_size, 'bytes')


if __name__ == '__main__':
    main()
