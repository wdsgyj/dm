#!/usr/bin/env python3
"""Restore unpatched command sources for an offline source-level oracle.

The VM, analyzer service and SDK artifacts remain shared with the candidate;
this does not create an independent official SDK binary.
"""
import argparse
import hashlib
import json
from pathlib import Path
import tarfile
from urllib.parse import urljoin

ROOT = next(parent for parent in Path(__file__).resolve().parents
            if (parent / 'build.sh').is_file() and (parent / 'required').is_dir())


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def prepare(config_path, output):
    config_path = Path(config_path).resolve()
    output = Path(output).resolve()
    if not output.is_relative_to(ROOT / 'build') or output.exists():
        raise ValueError('Use a new output directory under build/')
    metadata = json.loads((ROOT / 'required/metadata/vendor.json').read_text())
    locks = json.loads((ROOT / 'required/sources.lock.json').read_text())['sources']
    selected = {name: metadata['packages'][name] for name in ('dartdev', 'dart_style')}
    content = {}
    archives = {}
    for source in locks:
        packages = {name: info for name, info in selected.items()
                    if info['source'] == source['id']}
        if not packages:
            continue
        archive = ROOT / 'required' / source['archive']
        if digest(archive) != source['sha256']:
            raise ValueError('Source archive checksum mismatch: ' + source['id'])
        archives[source['id']] = {'sha256': source['sha256'],
                                  'revision': source.get('revision')}
        with tarfile.open(archive) as package:
            for member in package:
                path = member.name.removeprefix('./')
                for name, info in packages.items():
                    prefix = '' if info['prefix'] == '.' else info['prefix'].rstrip('/') + '/'
                    if not path.startswith(prefix + 'lib/') or not member.isfile():
                        continue
                    relative = name + '/' + path[len(prefix):]
                    if relative not in metadata['files']:
                        continue
                    data = package.extractfile(member).read()
                    if hashlib.sha256(data).hexdigest() != metadata['files'][relative]:
                        raise ValueError('Original file checksum mismatch: ' + relative)
                    content[relative] = data
    expected = {name for name in metadata['files']
                if any(name.startswith(package + '/lib/') for package in selected)}
    if set(content) != expected:
        raise ValueError('Missing original command source files')
    output.mkdir(parents=True)
    for name, data in content.items():
        target = output / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    config = json.loads(config_path.read_text())
    for package in config['packages']:
        package['rootUri'] = ((output / package['name']).as_uri() + '/'
                              if package['name'] in selected
                              else urljoin(config_path.as_uri(), package['rootUri']))
    target_config = output / 'package_config.json'
    target_config.write_text(json.dumps(config, indent=2) + '\n')
    report = {'kind': 'locked-unpatched-source', 'independent_official_sdk': False,
              'packages': list(selected), 'archives': archives,
              'files': {name: hashlib.sha256(data).hexdigest() for name, data in content.items()},
              'package_config_sha256': digest(target_config),
              'shared': ['VM', 'analyzer service', 'SDK artifacts', 'other vendor packages'],
              'relocation': 'SDK paths and analysis service launcher only'}
    (output / 'provenance.json').write_text(json.dumps(report, indent=2) + '\n')
    print('DM_ORIGINAL_TOOL_BASELINE_READY', len(content), 'unpatched files')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', required=True)
    parser.add_argument('--out', required=True)
    args = parser.parse_args()
    prepare(args.config, args.out)
