#!/usr/bin/env python3
"""Check the standard Release APK on an existing Android arm64 device."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import time
import xml.etree.ElementTree as ET
import zipfile

from import_flutter import ROOT, digest
from package_sdk import write_json


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--adb', type=Path, required=True)
    parser.add_argument('--serial', required=True)
    args = parser.parse_args()
    out = ROOT / 'build/tests/android-emulator'
    out.mkdir(parents=True, exist_ok=True)
    apk = ROOT / 'build/tests/end-to-end/fm_acceptance/build/app/outputs/flutter-apk/app-release.apk'
    aab = ROOT / 'build/tests/end-to-end/fm_acceptance/build/app/outputs/bundle/release/app-release.aab'
    manifest = json.loads((ROOT / 'build/artifacts/fm_android_release_arm64/manifest.json').read_text())
    report = {'complete': False, 'serial': args.serial, 'mode': 'release', 'architecture': 'arm64-v8a',
              'artifact_checks': [], 'device_checks': [],
              'dm_package_sha256': manifest['dm_package_sha256'],
              'flutter_revision': '6b182d2c7585eba26d4edce0f97630effd256c33'}
    package = 'com.example.fm_acceptance'

    def adb(*command, check=True):
        result = subprocess.run([str(args.adb), '-s', args.serial, *command],
                                capture_output=True, text=True, timeout=90)
        with (out / 'commands.log').open('a') as stream:
            stream.write(json.dumps(command) + '\n' + result.stdout + result.stderr + '\n')
        if check and result.returncode:
            raise RuntimeError('ADB command failed: ' + ' '.join(command) + '\n' + result.stderr)
        return result.stdout

    def ui(name):
        adb('shell', 'uiautomator', 'dump', '/sdcard/fm-window.xml')
        data = adb('shell', 'cat', '/sdcard/fm-window.xml')
        (out / (name + '.xml')).write_text(data)
        return ET.fromstring(data)

    def screenshot(name):
        with (out / (name + '.png')).open('wb') as stream:
            subprocess.run([str(args.adb), '-s', args.serial, 'exec-out', 'screencap', '-p'],
                           stdout=stream, check=True, timeout=30)

    def has_label(tree, label):
        return any(node.get('text') == label or node.get('content-desc') == label for node in tree.iter('node'))

    try:
        for artifact in (apk, aab):
            with zipfile.ZipFile(artifact) as archive:
                libraries = [n for n in archive.namelist() if '/lib/' in '/' + n and n.endswith('.so')]
                if not libraries or any('/arm64-v8a/' not in n for n in libraries):
                    raise RuntimeError('Unexpected packaged architecture: ' + str(libraries))
                engines = [n for n in libraries if n.endswith('/libflutter.so')]
                if len(engines) != 1:
                    raise RuntimeError('Expected exactly one packaged Engine')
                identity = hashlib.sha256(archive.read(engines[0])).hexdigest()
                # AGP may strip ELF symbols during packaging, so compare the
                # retained stripped binary as well as the unstripped identity.
                expected = {manifest['sha256']}
                stripped = ROOT / 'build/artifacts/fm_android_release_arm64/lib.stripped/libflutter.so'
                if stripped.is_file(): expected.add(digest(stripped))
                if identity not in expected:
                    raise RuntimeError('Packaged Engine differs from verified custom Engine: ' + identity)
                report['artifact_checks'].append({'path': str(artifact.relative_to(ROOT)),
                    'sha256': digest(artifact), 'bytes': artifact.stat().st_size,
                    'libraries': libraries, 'engine_sha256': identity,
                    'defined_vm_api_counts': manifest['defined_vm_api_counts']})
        abi = adb('shell', 'getprop', 'ro.product.cpu.abi').strip()
        if abi != 'arm64-v8a': raise RuntimeError('Device ABI mismatch: ' + abi)
        report['api_level'] = adb('shell', 'getprop', 'ro.build.version.sdk').strip()
        adb('install', '-r', str(apk))
        adb('shell', 'am', 'force-stop', package)
        adb('logcat', '-c')
        started = adb('shell', 'am', 'start', '-W', '-n', package + '/.MainActivity')
        if 'Status: ok' not in started: raise RuntimeError('Activity did not start: ' + started)
        time.sleep(3)
        tree = ui('counter-before')
        if not has_label(tree, '0'): raise RuntimeError('Initial counter not rendered')
        button = next((n for n in tree.iter('node') if n.get('content-desc') == 'Increment'), None)
        if button is None: raise RuntimeError('Increment semantics missing')
        bounds = [int(p) for p in re.findall(r'\d+', button.get('bounds', ''))]
        if len(bounds) != 4: raise RuntimeError('Invalid button bounds')
        adb('shell', 'input', 'tap', str((bounds[0]+bounds[2])//2), str((bounds[1]+bounds[3])//2))
        time.sleep(1)
        if not has_label(ui('counter-after'), '1'): raise RuntimeError('Counter tap did not update Dart state')
        screenshot('counter-after')
        report['device_checks'].append('launch-render-counter-0-to-1')
        adb('shell', 'input', 'keyevent', 'KEYCODE_HOME')
        adb('shell', 'am', 'start', '-W', '-n', package + '/.MainActivity')
        if not has_label(ui('counter-resumed'), '1'): raise RuntimeError('Background/resume lost state')
        report['device_checks'].append('background-foreground-retains-state')
        adb('shell', 'am', 'force-stop', package)
        adb('shell', 'am', 'start', '-W', '-n', package + '/.MainActivity')
        if not has_label(ui('counter-restarted'), '0'): raise RuntimeError('Fresh process failed')
        report['device_checks'].append('process-restart-reinitializes-vm-and-isolate')
        pid = adb('shell', 'pidof', package).strip()
        if not pid: raise RuntimeError('Application process exited')
        logs = adb('logcat', '-d', '--pid=' + pid)
        (out / 'application.log').write_text(logs)
        if any(word in logs for word in ('FATAL EXCEPTION', 'Fatal signal', 'Dart Error', 'VM initialization failed')):
            raise RuntimeError('Application crash in logs')
        report.update(complete=True, status='passed', pid=pid,
                      limits='Emulator launch/interaction/process lifecycle; physical Android device and signed iOS remain separate.')
    except Exception as error:
        report.update(status='failed', error=str(error))
        raise
    finally:
        write_json(out / 'result.json', report)


if __name__ == '__main__':
    main()
