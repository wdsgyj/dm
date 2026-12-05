#!/usr/bin/env python3
"""Maintenance-only download of the template's fixed Gradle distribution."""

import argparse
import json
import subprocess

from import_flutter import ROOT, digest

VERSION = '9.1.0'
FILENAME = f'gradle-{VERSION}-all.zip'
URL = 'https://services.gradle.org/distributions/' + FILENAME
SHA256 = 'b84e04fa845fecba48551f425957641074fcc00a88a84d2aae5808743b35fc85'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--fetch', action='store_true', required=True)
    parser.add_argument('--mirror', choices=('tencent',))
    args = parser.parse_args()
    download_url = ('https://mirrors.cloud.tencent.com/gradle/' + FILENAME
                    if args.mirror == 'tencent' else URL)
    archive = ROOT / 'required/tools' / FILENAME
    archive.parent.mkdir(parents=True, exist_ok=True)
    if not archive.exists():
        partial = archive.with_suffix('.zip.part')
        print('Downloading fixed Gradle', VERSION, flush=True)
        subprocess.run(['curl', '--fail', '--location', '--silent', '--show-error',
                        '--connect-timeout', '20', '--max-time', '900', '--retry', '2',
                        '--continue-at', '-', '--output', str(partial), download_url], check=True)
        if digest(partial) != SHA256:
            raise RuntimeError('Gradle distribution SHA256 mismatch')
        partial.replace(archive)
    if digest(archive) != SHA256:
        raise RuntimeError('Existing Gradle archive differs from pinned official checksum')
    entry = {'schema': 1, 'id': 'app-gradle', 'version': VERSION, 'type': 'all',
             'archive': 'tools/' + FILENAME, 'bytes': archive.stat().st_size,
             'sha256': SHA256, 'distribution_url': URL,
             'checksum_url': URL + '.sha256', 'download_url': download_url,
             'selection': 'Flutter 3.44.9 templateDefaultGradleVersion; explicit user-authorized download',
             'native_rebuild_required': False,
             'ordinary_build_network': False}
    lock = ROOT / 'required/gradle.lock.json'
    if lock.exists():
        previous = json.loads(lock.read_text())
        if {k: v for k, v in previous.items() if k != 'download_url'} != {k: v for k, v in entry.items() if k != 'download_url'}:
            raise RuntimeError('Refusing to replace a different Gradle lock')
        entry = previous
    lock.write_text(json.dumps(entry, indent=2) + '\n')
    print('Verified', FILENAME, entry['bytes'], 'bytes, SHA256', SHA256, flush=True)


if __name__ == '__main__':
    main()
