"""Host dependency failures must be actionable and stop before compilation."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = next(p for p in Path(__file__).resolve().parents if (p / 'build.sh').is_file())
sys.path.insert(0, str(ROOT / 'dm/native/tool'))
sys.path.insert(0, str(ROOT / 'dm/native/runtime/tools'))
import host_preflight
import host_tools
import offline_host


class PreflightTests(unittest.TestCase):
    def setUp(self):
        temporary = ROOT / 'build/tmp'
        temporary.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(prefix='host-preflight-', dir=temporary)
        self.addCleanup(self.temp.cleanup)
        self.ndk = Path(self.temp.name) / 'ndk'
        self.ndk.mkdir()
        (self.ndk / 'source.properties').write_text('Pkg.Revision = 28.0.0\n')
        (self.ndk / 'oh-uni-package.json').write_text('{"version":"test"}\n')
        self.policy = json.loads((ROOT / 'required/host-tools.json').read_text())
        self.commands = []
        self.failures = {}
        self.versions = {}
        for target, name, value in [
            ('host_preflight.platform', 'system', 'Darwin'),
            ('host_preflight.platform', 'machine', 'arm64'),
            ('host_tools', 'android_ndk', self.ndk),
            ('host_tools', 'llvm_bin', self.ndk / 'bin'),
            ('host_tools', 'ohos_native_sdk', self.ndk),
        ]:
            mock = patch(target + '.' + name, return_value=value)
            mock.start()
            self.addCleanup(mock.stop)
        self.access = patch('host_preflight.os.access', return_value=True).start()
        self.addCleanup(patch.stopall)
        patch('host_preflight.subprocess.run', side_effect=self.run_command).start()

    def run_command(self, command, **kwargs):
        command = [str(v) for v in command]
        self.commands.append(command)
        key = ' '.join(command)
        for match, error in self.failures.items():
            if match in key:
                if isinstance(error, Exception):
                    raise error
                return subprocess.CompletedProcess(command, 1, '', error)
        output = self.versions.get(command[0], 'tool 99.0.0')
        if command[0].endswith('/gn'):
            output = self.policy['gn']['revision']
        return subprocess.CompletedProcess(command, 0, output, '')

    def inspect(self, reuse=False):
        return host_preflight.inspect_tools(ROOT / 'required', self.policy, reuse)

    def test_complete_host_and_reuse_require_cross_toolchains(self):
        full = self.inspect()
        self.assertTrue({'ninja', 'cmake', 'gn', 'android_ndk', 'ohos_native_sdk', 'iOS SDK', 'iOS Simulator SDK'} <= full.keys())
        self.commands.clear()
        reused = self.inspect(reuse=True)
        self.assertTrue({'android_ndk', 'ohos_native_sdk', 'iOS SDK', 'iOS Simulator SDK'} <= reused.keys())
        self.assertFalse({'ninja', 'cmake', 'gn'} & reused.keys())

    def test_missing_tools_reported_together(self):
        self.failures = {'ninja': FileNotFoundError(), 'cmake': FileNotFoundError()}
        with self.assertRaises(host_preflight.HostToolsError) as caught:
            self.inspect()
        message = str(caught.exception)
        for required in ['ninja', 'cmake', 'brew install ninja', 'brew install cmake', '未开始编译']:
            self.assertIn(required, message)

    def test_old_versions_have_current_and_required_versions(self):
        self.versions = {'ninja': '1.11.1', 'cmake': 'cmake version 3.15.0'}
        with self.assertRaises(host_preflight.HostToolsError) as caught:
            self.inspect()
        for value in ['1.12.0', '1.11.1', '3.16.3', '3.15.0', 'brew upgrade ninja']:
            self.assertIn(value, str(caught.exception))

    def test_xcode_and_sdk_errors_explain_setup(self):
        self.failures = {'-checkFirstLaunchStatus': 'First launch tasks pending',
                         '--sdk iphoneos --show-sdk-path': 'SDK not found'}
        with self.assertRaises(host_preflight.HostToolsError) as caught:
            self.inspect(reuse=True)
        for value in ['iOS SDK', '-license accept', '-runFirstLaunch', 'xcode-select --switch', 'DEVELOPER_DIR']:
            self.assertIn(value, str(caught.exception))

    def test_missing_ndk_in_reuse_mode_has_install_and_environment_steps(self):
        with patch('host_tools.android_ndk', side_effect=RuntimeError('NDK not found')):
            with self.assertRaises(host_preflight.HostToolsError) as caught:
                self.inspect(reuse=True)
        for value in ['Android NDK', 'SDK Manager', 'ANDROID_NDK_HOME']:
            self.assertIn(value, str(caught.exception))

    def test_missing_ohos_is_required_without_an_enable_option(self):
        for reuse in [False, True]:
            with patch('host_tools.ohos_native_sdk', side_effect=RuntimeError('SDK not found')):
                with self.assertRaises(host_preflight.HostToolsError) as caught:
                    self.inspect(reuse=reuse)
            for value in ['OHOS Native SDK', 'DevEco Studio', 'SDK Manager', 'OHOS_NATIVE_HOME', '未开始编译']:
                self.assertIn(value, str(caught.exception))

    def test_incomplete_ndk_names_missing_binary(self):
        self.access.side_effect = lambda name, mode: not str(name).endswith('/llvm-objcopy')
        with self.assertRaises(host_preflight.HostToolsError) as caught:
            self.inspect(reuse=True)
        self.assertIn('llvm-objcopy', str(caught.exception))

    def test_command_timeout_has_remedy(self):
        self.failures = {'ninja': subprocess.TimeoutExpired('ninja', 30)}
        with self.assertRaises(host_preflight.HostToolsError) as caught:
            self.inspect()
        self.assertIn('brew install ninja', str(caught.exception))

    def test_bad_host_is_explicit(self):
        with patch('host_preflight.platform.machine', return_value='x86_64'):
            with self.assertRaisesRegex(host_preflight.HostToolsError, 'Rosetta'):
                self.inspect()

    def test_preflight_failure_prevents_source_or_workspace_work(self):
        with patch('host_preflight.inspect_tools', side_effect=host_preflight.HostToolsError('missing ninja')):
            with patch('offline_host.digest') as digest:
                with self.assertRaisesRegex(host_preflight.HostToolsError, 'missing ninja'):
                    offline_host.check(False)
                digest.assert_not_called()


class ShellPreflightTests(unittest.TestCase):
    def test_python_missing_and_too_old(self):
        temporary = ROOT / 'build/tmp'
        temporary.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='host-shell-', dir=temporary) as folder:
            bin_dir = Path(folder)
            for name in ['dirname', 'mkdir']:
                (bin_dir / name).symlink_to('/usr/bin/' + name if name == 'dirname' else '/bin/' + name)
            for python in [None, '#!/bin/sh\nexit 1\n']:
                if python:
                    (bin_dir / 'python3').write_text(python)
                    (bin_dir / 'python3').chmod(0o755)
                result = subprocess.run(['/bin/sh', str(ROOT / 'build.sh'), '--resume'],
                                        env={'PATH': str(bin_dir)}, capture_output=True, text=True)
                self.assertEqual(result.returncode, 1)
                self.assertIn('brew install python', result.stderr)
                self.assertNotIn('Traceback', result.stderr)
                self.assertNotIn('Compiling', result.stdout)


if __name__ == '__main__':
    unittest.main()
