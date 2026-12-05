#!/usr/bin/env python3
"""Run standard APK/AAB acceptance with the sealed SDK and isolated caches."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess

from import_flutter import ROOT, digest
from package_sdk import SDK, write_json
import verify_sdk as verification


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cold', action='store_true', help='discard only Android application and acceptance Gradle caches')
    args = parser.parse_args()
    marker = json.loads((SDK / 'fm-sdk.json').read_text())
    if marker['patch_manifest_sha256'] != digest(ROOT / 'required/patches/manifest.json'):
        raise RuntimeError('SDK patch identity is stale; run ./build.sh tools and ./build.sh sdk')
    output = ROOT / 'build/tests/end-to-end'
    report_path = output / 'result.json'
    report = json.loads(report_path.read_text()) if report_path.exists() else {'complete': False, 'probes': []}
    names = {'create-unicode', 'app-pub', 'android-apk', 'android-aab'}
    records = [record for record in report['probes'] if record['name'] not in names]
    app = output / 'fm_acceptance'
    env = verification.environment()
    if args.cold:
        wrapper = app / 'android/gradlew'
        if wrapper.exists():
            subprocess.run([wrapper, '--stop'], cwd=wrapper.parent, env=env, check=True)
        for path in (Path(env['GRADLE_USER_HOME']), app / 'build', app / 'android/.gradle',
                     app / 'android/app/.cxx', app / '.dart_tool'):
            if path.is_symlink(): raise RuntimeError('Unexpected acceptance cache symlink: ' + str(path))
            if path.exists(): shutil.rmtree(path)
        env = verification.environment()
    try:
        created = verification.run_probe('create-unicode', [SDK / 'bin/flutter', 'create', '--offline',
            '--no-pub', '--overwrite', '--platforms=android', '--project-name=fm_acceptance', app],
            ROOT, env, records)
        if created and verification.run_probe('app-pub', [SDK / 'bin/flutter', 'pub', 'get', '--offline'], app, env, records):
            for name, command in (('android-apk', 'apk'), ('android-aab', 'appbundle')):
                verification.run_probe(name, [SDK / 'bin/flutter', 'build', command, '--release',
                    '--target-platform=android-arm64', '--no-pub'], app, env, records, 900)
                records[-1].update(cold_gradle_cache=args.cold, gradle_repositories='sealed local files',
                                   gradle_offline=True)
        selected = [record for record in records if record['name'] in names]
        passed = len(selected) == 4 and all(record['status'] == 'passed' for record in selected)
        cache_files = list((app / 'build/.cxx').rglob('CMakeCache.txt'))
        if not cache_files: raise RuntimeError('Android native configuration evidence missing')
        unsupported = [str(path) for path in cache_files if path.parent.name != 'arm64-v8a']
        if unsupported: raise RuntimeError('Unexpected native build architecture: ' + str(unsupported))
        write_json(ROOT / 'build/metadata/android-build-acceptance.json', {
            'complete': passed, 'status': 'passed' if passed else 'failed', 'cold_gradle_cache': args.cold,
            'sdk': str(SDK), 'patch_manifest_sha256': marker['patch_manifest_sha256'],
            'dm_package_sha256': marker['dm_package_sha256'], 'android_maven_sha256': marker['android_maven_sha256'],
            'probes': selected, 'cmake_cache_files': [str(p.relative_to(ROOT)) for p in cache_files],
            'limits': 'Android APK/AAB packaging; emulator verification is tools/verify_android_device.py.'})
    finally:
        report['probes'] = records
        write_json(report_path, report)
    raise SystemExit(0 if passed else 1)


if __name__ == '__main__': main()
