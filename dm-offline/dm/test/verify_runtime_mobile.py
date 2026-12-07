#!/usr/bin/env python3
"""Run candidate DM runtime lifecycle regressions on arm64 mobile simulators.

Uses installed toolchains/devices only. APKs/apps are temporary and removed on exit;
verification.json retains commands, outputs, runtime hashes and device identities.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shlex
import subprocess
import sys
import time
import zipfile

PROJECT = Path(__file__).resolve().parents[1]
CORE = PROJECT / 'native/runtime/core'
NATIVE = PROJECT / 'native/test'


def main():
    parser = argparse.ArgumentParser()
    for option in ['resources', 'out', 'android-device', 'ios-simulator']:
        parser.add_argument('--' + option, required=True)
    args = parser.parse_args()
    out, resources = Path(args.out).resolve(), Path(args.resources).resolve()
    sdk = json.loads((resources / 'sdk.json').read_text())
    checks = []
    proof = dict(complete=False, core_sha256=sdk['core_sha256'],
                 icu_data_sha256=sdk['icu_data_sha256'], runtimes={}, checks=checks)

    def save():
        (out / 'verification.json').write_text(json.dumps(proof, indent=2, ensure_ascii=False) + '\n')

    def run(command, contains=None, timeout=120):
        command = list(map(str, command))
        result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, timeout=timeout,
                                env={**os.environ, 'DART_VM_OPTIONS': ''})
        output = result.stdout + result.stderr
        passed = result.returncode == 0 and (contains is None or contains in output)
        checks.append(dict(command=command, exit_code=result.returncode, passed=passed, output=output))
        save()
        if not passed:
            raise RuntimeError(f'{shlex.join(command)}: {result.returncode}\n{output}')
        return output

    android_sdk = Path(os.environ.get('ANDROID_SDK_ROOT', Path.home() / 'Library/Android/sdk'))
    adb = [android_sdk / 'platform-tools/adb', '-s', args.android_device]
    sim = ['xcrun', 'simctl']
    remote = '/data/local/tmp/dm-runtime-init-' + str(os.getpid())
    run([*adb, 'shell', 'mkdir', '-p', remote])
    proof['android'] = dict(serial=args.android_device,
                            abi=run([*adb, 'shell', 'getprop', 'ro.product.cpu.abi']).strip(),
                            version=run([*adb, 'shell', 'getprop', 'ro.build.version.release']).strip())
    assert proof['android']['abi'] == 'arm64-v8a'
    devices = json.loads(run([*sim, 'list', 'devices', '--json']))['devices']
    selected = [(runtime, device) for runtime, group in devices.items() for device in group
                if device['udid'] == args.ios_simulator]
    assert len(selected) == 1 and selected[0][1]['state'] == 'Booted'
    proof['ios'] = dict(udid=args.ios_simulator, architecture='arm64',
                       runtime=selected[0][0], device=selected[0][1]['name'])
    ndk = sorted((p for p in (android_sdk / 'ndk').iterdir() if p.is_dir() and p.name[0].isdigit()), key=lambda p: tuple(map(int, p.name.split('.'))))[-1]
    llvm = ndk / 'toolchains/llvm/prebuilt/darwin-x86_64/bin'
    ios_cc = run(['xcrun', '--sdk', 'iphonesimulator', '--find', 'clang']).strip()
    ios_cxx = run(['xcrun', '--sdk', 'iphonesimulator', '--find', 'clang++']).strip()
    ios_root = run(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path']).strip()
    sys.path.insert(0, str(PROJECT / 'native/tool'))
    from rebuild_core import restore_headers
    headers = restore_headers()
    adapter = CORE / 'src/dart_adapter.cc'
    extension = out / 'instrumented_extension.cc'
    extension.write_text('void dm_test_io_cleanup();\n' +
                         (CORE / 'src/dm_api.cc').read_text().replace(
                             'dart::embedder::Cleanup()', 'dm_test_io_cleanup()'))
    installed_android, installed_ios = set(), set()

    try:
        for build in json.loads((out / 'builds.json').read_text()):
            target, mode = build['target'], build['mode']
            android = target == 'android-arm64'
            folder = out / target / mode
            main_archive, business_archive = Path(build['main']), Path(build['business'])
            entry = sdk['runtimes'][target][mode]
            runtime = resources / entry['archive']
            assert hashlib.sha256(runtime.read_bytes()).hexdigest() == entry['sha256']
            proof['runtimes'][target + '/' + mode] = entry
            cc = [llvm / 'clang', '--target=aarch64-linux-android24', '-fPIC'] if android else [
                ios_cc, '-target', 'arm64-apple-ios15.0-simulator', '-isysroot', ios_root]
            cxx = [llvm / 'clang++', *cc[1:]] if android else [ios_cxx, *cc[1:]]
            flags = ['-nostdlib++', '-llog', '-ldl', '-lm', '-lunwind',
                     '-Wl,-z,max-page-size=16384', '-Wl,--build-id=sha1'] if android else [
                     '-lc++', '-framework', 'Foundation', '-framework', 'CoreFoundation',
                     '-framework', 'Security', '-Wl,-dead_strip']
            cflags = ['-std=c11', '-Wall', '-Wextra', '-Werror', '-O2']
            base = [*cxx, '-std=c++20', '-Wall', '-Wextra', '-Werror', '-O2',
                    '-DHOST_ARCH_ARM64', '-DTARGET_ARCH_ARM64', '-DDART_PRECOMPILED_RUNTIME',
                    '-DSUPPORT_PERFETTO', '-isystem', headers / 'runtime', '-isystem', headers / 'runtime/include',
                    '-isystem', headers / 'third_party/boringssl/src/include',
                    '-I', CORE / 'include', '-I', CORE / 'src']
            if android:
                base += ['-fno-exceptions', '-fno-rtti', '-nostdinc++', '-D_LIBCPP_DISABLE_AVAILABILITY=1']
                for path in ['third_party/libcxx/include', 'third_party/libcxxabi/include',
                             'build/secondary/third_party/libcxx/config']:
                    base += ['-isystem', headers / path]

            deployed = set()

            def execute(binary, arguments=(), contains=None, env=None):
                if android:
                    dest = remote + '/' + target + '-' + mode + '-' + binary.name
                    if dest not in deployed:
                        run([*adb, 'push', binary, dest])
                        run([*adb, 'shell', 'chmod', '700', dest])
                        deployed.add(dest)
                    return run([*adb, 'shell', shlex.join(['env', *[f'{k}={v}' for k, v in (env or {}).items()],
                                                        dest, *arguments])], contains)
                launch_env = [f'SIMCTL_CHILD_{k}={v}' for k, v in (env or {}).items()]
                return run(['env', *launch_env, *sim, 'spawn', '--arch=arm64', args.ios_simulator,
                            binary, *arguments], contains)

            print(f'TEST {target}/{mode}', flush=True)
            for host in ['embedded', 'standalone']:
                binary = folder / host
                obj = folder / (host + '.o')
                run([*cc, *cflags, '-I', main_archive.parent,
                     '-I', resources / 'include',
                     *(['-DDM_TEST_STANDALONE'] if host == 'standalone' else []),
                     '-c', NATIVE / 'initialization_mobile_host.c', '-o', obj])
                run([*cxx, obj, main_archive, *flags, '-o', binary])
                for pattern, value in [(r'\p{Emoji}', '😀'), (r'\p{Letter}', '字'),
                                       (r'\p{Script=Greek}', 'Ω'), (r'\p{Number}', '9')]:
                    execute(binary, ['unicode', pattern, value], 'UNICODE_OK')
                identity = execute(binary, ['identity'], 'IDENTITY_OK')
                assert 'MOBILE_HOST_SHUTDOWN_OK' in identity
                if host == 'embedded':
                    assert 'dm-embedded-identity|/dm/embedded/resolved|[--deterministic]' in identity
                    execute(binary, ['identity'], 'HOST_SHUTDOWN_OK', {'DM_TEST_CUSTOM_PIPE': '1'})
                execute(binary, ['live-child'], 'CHILD_READY')
                execute(binary, ['pipe'], 'PIPE_CAUGHT', {'DM_TEST_CLOSED_PIPE': '1'})
                if host == 'embedded':
                    execute(binary, ['pipe'], 'HOST_SHUTDOWN_OK',
                            {'DM_TEST_CLOSED_PIPE': '1', 'DM_TEST_CUSTOM_PIPE': '1'})
                if host == 'standalone' and mode == 'profile':
                    timeline = remote + '/timeline.json' if android else str(folder / 'timeline.json')
                    execute(binary, ['timeline'], 'TIMELINE_OK', {'DART_VM_OPTIONS':
                            f'--timeline_recorder=file:{timeline},--timeline_streams=Dart'})
                    if android:
                        run([*adb, 'pull', timeline, folder / 'timeline.json'])
                    events = json.loads((folder / 'timeline.json').read_text())
                    assert any(e.get('name') == 'DM_INITIALIZATION_TIMELINE' for e in events)
                obj.unlink()

            checks_obj = folder / 'checks.o'
            run([*cc, *cflags, '-I', business_archive.parent, '-c', NATIVE / 'checks.c', '-o', checks_obj])
            checks_bin = folder / 'session-checks'
            run([*cxx, checks_obj, business_archive, *flags, '-o', checks_bin])
            execute(checks_bin, contains='DM_C_SDK_CHECKS=0')
            run([*cc, *cflags, '-I', business_archive.parent, '-c',
                 NATIVE / 'initialization_failed_session.c', '-o', checks_obj])
            failed_bin = folder / 'failed-session-test'
            run([*cxx, checks_obj, business_archive, *flags, '-o', failed_bin])
            execute(failed_bin, contains='FAILED_SESSION_TERMINAL_OK')
            checks_obj.unlink()
            # Run the identical C lifecycle suite from a real mobile application sandbox.
            run([*cc, *cflags, '-Dmain=dm_checks_main', '-I', business_archive.parent,
                 '-c', NATIVE / 'checks.c', '-o', checks_obj])
            package = 'org.dartmobile.initialization.' + mode
            if android:
                app_obj = folder / 'app.o'
                run([*cc, *cflags, '-c', NATIVE / 'android_app.c', '-o', app_obj])
                shared = folder / 'libdmchecks.so'
                run([*cxx, '-shared', app_obj, checks_obj, business_archive, *flags,
                     '-Wl,--exclude-libs,ALL', '-Wl,--no-undefined', '-landroid', '-o', shared])
                manifest = folder / 'AndroidManifest.xml'
                manifest.write_text((NATIVE / 'AndroidManifest.xml').read_text().replace(
                    'org.dartmobile.checks', package).replace('<uses-permission',
                    '<uses-sdk android:minSdkVersion="24" android:targetSdkVersion="36" />\n  <uses-permission', 1))
                bt = sorted((p for p in (android_sdk / 'build-tools').iterdir() if p.is_dir() and p.name[0].isdigit()), key=lambda p: tuple(map(int, p.name.split('.'))))[-1]
                unsigned, aligned, apk = [folder / n for n in ['unsigned.apk', 'aligned.apk', 'checks.apk']]
                run([bt / 'aapt', 'package', '-f', '-M', manifest, '-I', android_sdk / 'platforms/android-36/android.jar', '-F', unsigned])
                with zipfile.ZipFile(unsigned, 'a', zipfile.ZIP_DEFLATED) as archive:
                    archive.write(shared, 'lib/arm64-v8a/libdmchecks.so')
                run([bt / 'zipalign', '-f', '-p', '4', unsigned, aligned])
                keystore = out / 'test.keystore'
                java_home = run(['/usr/libexec/java_home']).strip()
                if not keystore.exists():
                    run([Path(java_home) / 'bin/keytool', '-genkeypair', '-keystore', keystore,
                         '-storepass', 'android', '-keypass', 'android', '-alias', 'test',
                         '-keyalg', 'RSA', '-validity', '30', '-dname', 'CN=DM Runtime Test'])
                run(['env', 'JAVA_HOME=' + java_home, bt / 'apksigner', 'sign', '--ks', keystore,
                     '--ks-pass', 'pass:android', '--out', apk, aligned])
                run([*adb, 'install', '-r', apk], 'Success')
                installed_android.add(package)
                run([*adb, 'shell', 'am', 'start', '-W', '-n', package + '/android.app.NativeActivity'])
                deadline = time.monotonic() + 90
                while time.monotonic() < deadline:
                    result = subprocess.run([*map(str, adb), 'exec-out', 'run-as', package, 'cat', 'files/result.txt'],
                                            capture_output=True, text=True, timeout=10)
                    if result.returncode == 0 and 'DM_APP_CHECKS=' in result.stdout:
                        break
                    time.sleep(.5)
                result_text = run([*adb, 'exec-out', 'run-as', package, 'cat', 'files/result.txt'], 'DM_APP_CHECKS=0')
                log = run([*adb, 'exec-out', 'run-as', package, 'cat', 'files/checks.log'], 'DM_C_SDK_CHECKS=0')
                for file in [unsigned, aligned, shared, app_obj]:
                    file.unlink()
                run([*adb, 'uninstall', package], 'Success')
                installed_android.remove(package)
            else:
                app = folder / 'Checks.app'
                app.mkdir(exist_ok=True)
                run([*cc, '-fobjc-arc', '-c', NATIVE / 'ios_app.m', '-o', folder / 'app.o'])
                run([*cxx, folder / 'app.o', checks_obj, business_archive, *flags,
                     '-framework', 'UIKit', '-o', app / 'Checks'])
                info = dict(CFBundleExecutable='Checks', CFBundleIdentifier=package,
                            CFBundleName='DM Runtime Checks', CFBundlePackageType='APPL',
                            CFBundleVersion='1', CFBundleShortVersionString='1.0', MinimumOSVersion='15.0',
                            UIDeviceFamily=[1, 2], CFBundleSupportedPlatforms=['iPhoneSimulator'],
                            UIApplicationSceneManifest={'UIApplicationSupportsMultipleScenes': False})
                (app / 'Info.plist').write_bytes(plistlib.dumps(info))
                run(['codesign', '--force', '--sign', '-', app])
                run([*sim, 'install', args.ios_simulator, app])
                installed_ios.add(package)
                run([*sim, 'launch', args.ios_simulator, package])
                data = Path(run([*sim, 'get_app_container', args.ios_simulator, package, 'data']).strip())
                deadline = time.monotonic() + 90
                while time.monotonic() < deadline and not (data / 'Documents/result.txt').exists():
                    time.sleep(.5)
                result_text = run(['cat', data / 'Documents/result.txt'], 'DM_APP_CHECKS=0')
                log = run(['cat', data / 'Documents/checks.log'], 'DM_C_SDK_CHECKS=0')
                run([*sim, 'terminate', args.ios_simulator, package])
                run([*sim, 'uninstall', args.ios_simulator, package])
                installed_ios.remove(package)
                (folder / 'app.o').unlink()
            (folder / 'app-result.txt').write_text(result_text)
            (folder / 'app-checks.log').write_text(log)
            checks_obj.unlink()

            if mode == 'profile':
                base += ['-DDM_RUNTIME_BUILD_ID=' + json.dumps(entry['build_id']),
                         '-DDM_PUBLIC_HEADERS_ID=' + json.dumps(sdk['extension_api']['public_headers_id']),
                         '-DDM_DART_REVISION=' + json.dumps(sdk['dart_revision']),
                         '-DDM_TARGET_ABI=' + json.dumps(target)]
                extension_obj = folder / 'instrumented_extension.o'
                run([*base, '-DDart_SetServiceStreamCallbacks=dm_test_stream_callbacks',
                     '-c', extension, '-o', extension_obj])
                obj = folder / 'instrumented_adapter.o'
                run([*base, '-DDart_SetServiceStreamCallbacks=dm_test_stream_callbacks',
                     '-DDart_Cleanup=dm_test_vm_cleanup', '-c', adapter, '-o', obj])
                binary = folder / 'failure-test'
                run([*base, NATIVE / 'initialization_failure.cc', obj, extension_obj, runtime, *flags, '-o', binary])
                execute(binary, contains='POST_VM_ROLLBACK_OK')
                execute(binary, ['invalid-flags'], 'PRE_VM_ROLLBACK_OK')
                execute(binary, ['cleanup-failure'], 'VM_CLEANUP_FAILURE_RETAINED_IO_OK')
                obj.unlink()
                extension_obj.unlink()
                binary = folder / 'task-runner-test'
                run([*base, NATIVE / 'task_runner_shutdown.cc', CORE / 'src/task_runner.cc',
                     runtime, *flags, '-o', binary])
                execute(binary, contains='TASK_RUNNERS_JOINED_OK')
                binary = folder / 'shutdown-contract-test'
                run([*base, NATIVE / 'shutdown_contract.cc', runtime, *flags, '-o', binary])
                execute(binary, contains='SHUTDOWN_TERMINAL_OK')
            print(f'PASS {target}/{mode}', flush=True)
        # Huge merged archives are reproducible from the recorded candidates.
        for build in json.loads((out / 'builds.json').read_text()):
            for name in ['main', 'business']:
                Path(build[name]).unlink()
        # Keep runnable evidence without hundreds of MiB of ELF debug sections.
        for mode in ['profile', 'release']:
            folder = out / 'android-arm64' / mode
            for name in ['embedded', 'standalone', 'session-checks', 'failure-test',
                         'task-runner-test', 'shutdown-contract-test', 'failed-session-test']:
                binary = folder / name
                if binary.exists():
                    subprocess.run([str(llvm / 'llvm-strip'), '--strip-unneeded', str(binary)], check=True)
        proof['complete'] = True
        save()
        extension.unlink()
        print(f'DM_RUNTIME_MOBILE_PASS {len(checks)} checks', flush=True)
    finally:
        for package in installed_android:
            subprocess.run([*map(str, adb), 'uninstall', package], capture_output=True, timeout=30)
        for package in installed_ios:
            subprocess.run([*sim, 'terminate', args.ios_simulator, package], capture_output=True, timeout=30)
            subprocess.run([*sim, 'uninstall', args.ios_simulator, package], capture_output=True, timeout=30)
        subprocess.run([*map(str, adb), 'shell', 'rm', '-rf', remote], capture_output=True, timeout=30)


if __name__ == '__main__':
    main()
