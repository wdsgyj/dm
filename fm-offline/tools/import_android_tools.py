#!/usr/bin/env python3
"""Maintenance-only import of Android application Build Tools and CMake."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import zipfile
from import_flutter import ROOT, digest

PACKAGES = [
    ('build-tools;36.0.0', 'build-tools_r36_macosx.zip', 79121749,
     '199ae0047ee61e842f8ee0c6d3918e44fb9a1f83', 'build-tools/36.0.0', 'android-16'),
    ('cmake;3.22.1', 'cmake-3.22.1-darwin.zip', 38223266,
     '8604eeef9adadb626dbb70a7ff58a87e6a7b967a', 'cmake/3.22.1', ''),
]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--fetch', action='store_true', required=True)
    parser.parse_args()
    records = []
    for identifier, filename, size, sha1, install, prefix in PACKAGES:
        path = ROOT / 'required/tools' / filename
        url = 'https://dl.google.com/android/repository/' + filename
        if not path.exists():
            partial = path.with_suffix('.zip.part')
            subprocess.run(['curl', '--fail', '--location', '--silent', '--show-error',
                '--connect-timeout', '15', '--max-time', '300', '--retry', '2',
                '--continue-at', '-', '--output', partial, url], check=True)
            partial.replace(path)
        if path.stat().st_size != size or hashlib.sha1(path.read_bytes()).hexdigest() != sha1:
            raise RuntimeError('Android official package identity mismatch: ' + filename)
        with zipfile.ZipFile(path) as package:
            if package.testzip() is not None: raise RuntimeError('Invalid Android tools ZIP')
            print(filename, package.namelist()[:4], flush=True)
        metadata = ROOT / 'required/metadata/android-app-tools' / (identifier.replace(';', '-') + '.xml')
        records.append({'package_metadata': metadata.relative_to(ROOT / 'required').as_posix(),
            'package_metadata_sha256': digest(metadata), 'id': identifier, 'archive': 'tools/' + filename, 'bytes': size,
            'sha256': digest(path), 'official_sha1': sha1, 'url': url,
            'official_metadata_url': 'https://dl.google.com/android/repository/repository2-3.xml',
            'install': install, 'prefix': prefix})
    (ROOT / 'required/android-app-tools.lock.json').write_text(json.dumps({
        'schema': 1, 'tools': records, 'ordinary_build_network': False,
        'selection': 'Unmodified Flutter 3.44.9/AGP9.0.1 app defaults; delta to existing Android input'}, indent=2) + '\n')


if __name__ == '__main__': main()
