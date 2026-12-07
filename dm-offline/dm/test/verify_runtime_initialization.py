#!/usr/bin/env python3
"""Real closed pipes and native rollback tests (Python restores SIGPIPE on exec)."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

PROJECT = Path(__file__).resolve().parents[1]
CORE = PROJECT / 'native/runtime/core'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--resources', required=True, type=Path)
    parser.add_argument('--out', required=True, type=Path)
    args = parser.parse_args()
    out, resources = args.out.resolve(), args.resources.resolve()
    checks = []

    def run(command, contains=None, env=None, closed_pipe=False):
        environment = {**os.environ, 'DART_VM_OPTIONS': '', **(env or {})}
        read_fd = write_fd = None
        try:
            if closed_pipe:
                read_fd, write_fd = os.pipe()
                os.close(read_fd)
                read_fd = None
            result = subprocess.run(list(map(str, command)), env=environment,
                                    stdout=write_fd if closed_pipe else subprocess.PIPE,
                                    stderr=subprocess.PIPE, text=True, timeout=90,
                                    restore_signals=True)
        finally:
            if write_fd is not None:
                os.close(write_fd)
        text = (result.stdout or '') + result.stderr
        passed = result.returncode == 0 and (contains is None or contains in text)
        checks.append(dict(command=list(map(str, command)), exit_code=result.returncode,
                           closed_pipe=closed_pipe, passed=passed, output=text))
        (out / 'verification.json').write_text(json.dumps(dict(complete=False, checks=checks), indent=2) + '\n')
        if not passed:
            raise RuntimeError(f'{command}: {result.returncode}\n{text}')
        return text

    for binary in json.loads((out / 'binaries.json').read_text()):
        exe = binary['path']
        for pattern, value in [(r'\p{Emoji}', '😀'), (r'\p{Letter}', '字'),
                               (r'\p{Script=Greek}', 'Ω'), (r'\p{Number}', '9')]:
            run([exe, 'unicode', pattern, value], 'UNICODE_OK')
        identity = run([exe, 'identity'], 'IDENTITY_OK:')
        run([exe, 'live-child'], 'CHILD_READY')
        if binary['host'] == 'embedded':
            if 'dm-embedded-identity|/dm/embedded/resolved|[--deterministic]' not in identity:
                raise RuntimeError('Explicit process identity was not retained')
            run([exe, 'identity'], 'HOST_SHUTDOWN_OK', env={'DM_TEST_CUSTOM_PIPE': '1'})
        run([exe, 'pipe'], 'PIPE_CAUGHT', closed_pipe=True)
        if binary['host'] == 'embedded':
            run([exe, 'pipe'], 'HOST_SHUTDOWN_OK', closed_pipe=True,
                env={'DM_TEST_CUSTOM_PIPE': '1'})
        if binary['host'] == 'standalone':
            if binary['mode'] == 'profile':
                timeline = out / 'profile-timeline.json'
                run([exe, 'timeline'], 'TIMELINE_OK', env={'DART_VM_OPTIONS':
                    f'--timeline_recorder=file:{timeline},--timeline_streams=Dart'})
                events = json.loads(timeline.read_text())
                if not any(event.get('name') == 'DM_INITIALIZATION_TIMELINE' for event in events):
                    raise RuntimeError('Timeline file did not flush the Dart event at VM cleanup')

    # Restore ONLY headers + locked ICU data; supports clean offline builds too.
    sys.path.insert(0, str(PROJECT / 'native/tool'))
    from rebuild_core import restore_headers
    sdk = restore_headers()
    cc = subprocess.check_output(['xcrun', '--find', 'clang++'], text=True).strip()
    sysroot = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    base = [cc, '-std=c++20', '-Wall', '-Wextra', '-Werror', '-O2',
            '-target', 'arm64-apple-macos14.0', '-isysroot', sysroot,
            '-DHOST_ARCH_ARM64', '-DTARGET_ARCH_ARM64', '-DDART_PRECOMPILED_RUNTIME',
            '-DSUPPORT_PERFETTO', '-isystem', sdk / 'runtime', '-isystem', sdk / 'runtime/include',
            '-isystem', sdk / 'third_party/boringssl/src/include',
            '-I', CORE / 'include', '-I', CORE / 'src']
    # Instrument a temporary translation unit, keeping production code free of
    # failure switches. Calls still forward to real VM and IO cleanup routines.
    adapter = CORE / 'src/dart_adapter.cc'
    extension = out / 'instrumented_extension.cc'
    extension.write_text('void dm_test_io_cleanup();\n' +
                         (CORE / 'src/dm_api.cc').read_text().replace(
                             'dart::embedder::Cleanup()', 'dm_test_io_cleanup()'))
    metadata = json.loads((resources / 'sdk.json').read_text())
    base += ['-DDM_RUNTIME_BUILD_ID=' + json.dumps(metadata['runtimes']['macos-arm64']['profile']['build_id']),
             '-DDM_PUBLIC_HEADERS_ID=' + json.dumps(metadata['extension_api']['public_headers_id']),
             '-DDM_DART_REVISION=' + json.dumps(metadata['dart_revision']),
             '-DDM_TARGET_ABI="macos-arm64"']
    extension_obj = out / 'instrumented_extension.o'
    run([*base, '-DDart_SetServiceStreamCallbacks=dm_test_stream_callbacks',
         '-c', extension, '-o', extension_obj])
    obj = out / 'instrumented_adapter.o'
    run([*base, '-DDart_SetServiceStreamCallbacks=dm_test_stream_callbacks',
         '-DDart_Cleanup=dm_test_vm_cleanup', '-c', adapter, '-o', obj])
    failure_exe = out / 'failure-test'
    run([*base, PROJECT / 'native/test/initialization_failure.cc', obj, extension_obj,
         resources / 'runtimes/macos-arm64/profile/libdm_runtime.a',
         '-framework', 'CoreFoundation', '-framework', 'Foundation',
         '-framework', 'Security', '-framework', 'CoreServices', '-lc++', '-o', failure_exe])
    run([failure_exe], 'POST_VM_ROLLBACK_OK')
    run([failure_exe, 'invalid-flags'], 'PRE_VM_ROLLBACK_OK')
    run([failure_exe, 'cleanup-failure'], 'VM_CLEANUP_FAILURE_RETAINED_IO_OK')
    task_exe = out / 'task-runner-test'
    run([*base, PROJECT / 'native/test/task_runner_shutdown.cc',
         CORE / 'src/task_runner.cc', '-o', task_exe])
    run([task_exe], 'TASK_RUNNERS_JOINED_OK')
    terminal_exe = out / 'shutdown-contract-test'
    run([*base, PROJECT / 'native/test/shutdown_contract.cc',
         resources / 'runtimes/macos-arm64/profile/libdm_runtime.a',
         '-framework', 'CoreFoundation', '-framework', 'Foundation',
         '-framework', 'Security', '-framework', 'CoreServices', '-lc++', '-o', terminal_exe])
    run([terminal_exe], 'SHUTDOWN_TERMINAL_OK')
    # Full public session lifecycle: requests, close/reopen, live children,
    # errors, timeout, thread affinity and final irreversible shutdown.
    business = out / 'business'
    checks_obj = out / 'session-checks.o'
    native = [cc, '-target', 'arm64-apple-macos14.0', '-isysroot', sysroot]
    run([*native, '-x', 'c', '-std=c11', '-Wall', '-Wextra', '-Werror', '-I', business, '-I', CORE / 'include',
         '-c', PROJECT / 'native/test/checks.c', '-o', checks_obj])
    checks_exe = out / 'session-checks'
    run([*native, checks_obj, business / 'libbusiness.a',
         '-framework', 'CoreFoundation', '-framework', 'Foundation',
         '-framework', 'Security', '-framework', 'CoreServices', '-lc++', '-o', checks_exe])
    run([checks_exe], 'DM_C_SDK_CHECKS=0')
    checks_obj.unlink()
    run([*native, '-x', 'c', '-std=c11', '-Wall', '-Wextra', '-Werror', '-I', business, '-I', CORE / 'include',
         '-c', PROJECT / 'native/test/initialization_failed_session.c', '-o', checks_obj])
    failed_exe = out / 'failed-session-test'
    run([*native, checks_obj, business / 'libbusiness.a',
         '-framework', 'CoreFoundation', '-framework', 'Foundation',
         '-framework', 'Security', '-framework', 'CoreServices', '-lc++', '-o', failed_exe])
    run([failed_exe], 'FAILED_SESSION_TERMINAL_OK')
    checks_obj.unlink()
    (business / 'libbusiness.a').unlink()  # executable + logs retain the proof
    obj.unlink()
    extension.unlink()
    extension_obj.unlink()
    (out / 'verification.json').write_text(json.dumps(dict(complete=True, checks=checks), indent=2) + '\n')
    print(f'DM_RUNTIME_INITIALIZATION_PASS {len(checks)} checks')


if __name__ == '__main__':
    main()
