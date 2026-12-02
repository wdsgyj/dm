#!/usr/bin/env python3
"""Check locked inputs and reconstruct Dart dependencies from source archives.

No original checkout, network, package cache or test output is required.
"""
import hashlib
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'native/tool'))
from vendor_sources import files as vendor_files, package_fingerprints

ROOT = next(parent for parent in Path(__file__).resolve().parents
            if (parent / 'build.sh').is_file() and (parent / 'required').is_dir())
PROJECT = ROOT / 'dm'
REQUIRED = ROOT / 'required'

def digest(path):
    result = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            result.update(block)
    return result.hexdigest()

def main():
    if set(path.name for path in ROOT.iterdir()) - {'build.sh', 'dm', 'required', 'build', 'dist'}:
        raise RuntimeError('Unexpected entry in offline root')
    for path in PROJECT.rglob('*'):
        if path.is_dir() and path.name in {'.work', '.cache', '__pycache__', 'out', 'build'}:
            raise RuntimeError('Generated directory in maintained source: ' + str(path))
        if path.is_file() and path.suffix in {'.c', '.cc', '.cpp', '.h', '.hpp', '.m', '.mm'} and 'native' not in path.relative_to(PROJECT).parts:
            raise RuntimeError('Native source is outside dm/native: ' + str(path))
    manifest = json.loads((REQUIRED / 'offline.json').read_text())
    for relative, expected in manifest['files'].items():
        if digest(ROOT / relative) != expected:
            raise RuntimeError('Offline input changed: ' + relative)
    provenance = json.loads((REQUIRED / 'metadata/vendor.json').read_text())['packages']
    for source in json.loads((REQUIRED / 'sources.lock.json').read_text())['sources']:
        if digest(REQUIRED / source['archive']) != source['sha256']:
            raise RuntimeError('Source archive changed: ' + source['id'])
    compared = sum(1 for name, _ in vendor_files(REQUIRED, verify_archives=False)
                   if name.split('/')[1] in {'lib', 'bin'})
    metadata = json.loads((REQUIRED / 'metadata/vendor.json').read_text())
    if package_fingerprints(metadata) != manifest['vendor_packages']:
        raise RuntimeError('Vendor original file fingerprints differ')
    for file in (PROJECT / 'test').rglob('*'):
        parts = file.relative_to(PROJECT / 'test').parts
        if any(p in {'.dart_tool', '__pycache__', 'out', 'build'} for p in parts) or file.suffix in {'.o', '.a', '.log', '.dill'} or file.name == 'pubspec.lock':
            raise RuntimeError('Generated test artifact in test/: ' + str(file))
    print('DM_SOURCE_INTEGRITY_PASS', len(manifest['files']), 'inputs;', len(provenance), 'vendor packages;', compared, 'implementation files')

if __name__ == '__main__':
    main()
