"""Stable-version discovery must not change pins or require an online build."""
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = next(p for p in Path(__file__).resolve().parents if (p / 'build.sh').is_file())
sys.path.insert(0, str(ROOT / 'dm/native/tool'))
import offline_build
import stable_version as stable


class StableVersionTests(unittest.TestCase):
    def setUp(self):
        temporary = ROOT / 'build/tmp'
        temporary.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(prefix='stable-version-', dir=temporary)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.pin = self.root / 'required/metadata/upstream.json'
        self.pin.parent.mkdir(parents=True)
        self.pin.write_text(json.dumps({'dart': {'version': '3.9.2', 'commit': 'a' * 40}}))
        self.original = self.pin.read_bytes()

    def check(self, latest=None, error=None, skip=False):
        output = io.StringIO()
        with patch.object(stable, 'latest_release', return_value=latest, side_effect=error) as lookup:
            with redirect_stdout(output):
                result = stable.check(self.root, skip=skip)
        self.assertEqual(self.pin.read_bytes(), self.original)
        self.assertEqual(sorted(p.relative_to(self.root).as_posix()
                                for p in self.root.rglob('*') if p.is_file()),
                         ['required/metadata/upstream.json'])
        return result, output.getvalue(), lookup

    def test_newer_numeric_version_notifies_without_reading_stdin(self):
        with patch('builtins.input', side_effect=AssertionError('must not prompt')):
            result, output, _ = self.check({'version': '3.10.0', 'revision': 'b' * 40})
        self.assertEqual(result[1]['version'], '3.10.0')
        self.assertIn('3.9.2 → 3.10.0', output)
        self.assertIn('不会自动升级', output)

    def test_equal_or_older_does_not_suggest_upgrade_or_downgrade(self):
        for version in ['3.9.2', '3.9.1', '3.8.99', '2.99.99']:
            result, output, _ = self.check({'version': version, 'revision': 'b' * 40})
            self.assertIsNone(result)
            self.assertIn('无需升级', output)
            self.assertNotIn('发现 Dart SDK 源码新稳定版', output)

    def test_offline_invalid_and_timeout_are_nonfatal_and_hide_credentials(self):
        for error in [OSError('https://user:secret@proxy'), ValueError('bad response'),
                      subprocess.TimeoutExpired('fetch', stable.CHECK_TIMEOUT),
                      subprocess.CalledProcessError(1, 'fetch')]:
            result, output, _ = self.check(error=error)
            self.assertIsNone(result)
            self.assertIn('继续使用锁定版本', output)
            self.assertNotIn('secret', output)

    def test_skip_never_accesses_network_or_metadata(self):
        with patch.object(stable, 'latest_release') as lookup:
            with redirect_stdout(io.StringIO()):
                self.assertIsNone(stable.check(self.root / 'missing', skip=True))
        lookup.assert_not_called()

    def test_invalid_local_metadata_is_not_treated_as_a_network_failure(self):
        self.pin.write_text('{}')
        with patch.object(stable, 'latest_release') as lookup:
            with self.assertRaisesRegex(RuntimeError, '工程锁定'):
                stable.check(self.root)
        lookup.assert_not_called()

    def test_rejects_nonstable_or_malformed_release_metadata(self):
        for version in ['3.10.0-1.0.dev', '3.10.0-beta', 'v3.10.0', '03.10.0',
                        '3.10', '3.10.0\n', None, 310]:
            with self.assertRaises(ValueError):
                stable.release_metadata({'version': version, 'revision': 'b' * 40})
        for value in [[], None, {}, {'version': '3.10.0', 'revision': '../invalid'}]:
            with self.assertRaises(ValueError):
                stable.release_metadata(value)

    def test_official_endpoint_response_size_and_short_socket_timeout(self):
        data = {'version': '3.10.0', 'revision': 'b' * 40, 'date': '2026-01-01'}
        for body in [json.dumps(data).encode(), b'x' * (stable.MAX_RESPONSE + 1), b'[]', b'{bad']:
            with patch.object(stable, 'urlopen') as request:
                response = request.return_value.__enter__.return_value
                response.read.return_value = body
                if body == json.dumps(data).encode():
                    self.assertEqual(stable.fetch_latest()['version'], '3.10.0')
                else:
                    with self.assertRaises(ValueError):
                        stable.fetch_latest()
                self.assertEqual(request.call_args.args[0].full_url, stable.VERSION_URL)
                self.assertEqual(request.call_args.kwargs['timeout'], 3)
                response.read.assert_called_once_with(stable.MAX_RESPONSE + 1)

    def test_subprocess_bounds_total_time_including_dns(self):
        data = {'version': '3.10.0', 'revision': 'b' * 40}
        with patch.object(stable.subprocess, 'run') as run:
            run.return_value.stdout = json.dumps(data)
            self.assertEqual(stable.latest_release(), data)
        self.assertEqual(run.call_args.kwargs['timeout'], stable.CHECK_TIMEOUT)
        self.assertEqual(run.call_args.args[0][-1], '--fetch')

    def test_check_only_does_not_acquire_build_lock_or_run_preflight(self):
        with patch.object(sys, 'argv', ['offline_build.py', '--check-version']):
            with patch.object(stable, 'check') as check:
                with patch.object(offline_build, 'build_lock') as lock:
                    with patch.object(offline_build, 'OfflineBuild') as build:
                        offline_build.main()
        check.assert_called_once_with(offline_build.ROOT)
        lock.assert_not_called()
        build.assert_not_called()

    def test_normal_build_checks_and_skip_option_is_forwarded(self):
        for options in [[], ['--skip-version-check']]:
            with patch.object(sys, 'argv', ['offline_build.py', '--resume', *options]):
                with patch.object(stable, 'check') as check:
                    with patch.object(offline_build, 'build_lock'):
                        with patch('offline_host.check') as preflight:
                            with patch.object(offline_build, 'OfflineBuild') as build:
                                offline_build.main()
            check.assert_called_once_with(offline_build.ROOT, skip=bool(options))
            preflight.assert_called_once_with(False)
            build.return_value.run.assert_called_once_with()

    def test_shell_help_conflicting_options_and_forwarding(self):
        script = self.root / 'build.sh'
        script.write_bytes((ROOT / 'build.sh').read_bytes())
        (self.root / 'build/stages').mkdir(parents=True)
        bin_dir = self.root / 'bin'
        bin_dir.mkdir()
        python = bin_dir / 'python3'
        python.write_text('#!/bin/sh\nif [ "$1" != "-c" ]; then printf "%s\\n" "$@"; fi\n')
        python.chmod(0o755)
        for name in ['dirname', 'mkdir']:
            (bin_dir / name).symlink_to('/usr/bin/dirname' if name == 'dirname' else '/bin/mkdir')
        for args, expected in [(['--help'], 0), (['--check-version'], 0),
                               (['--check-version', '--skip-version-check'], 64),
                               (['--resume', '--skip-version-check'], 0)]:
            result = subprocess.run(['/bin/sh', str(script), *args], env={'PATH': str(bin_dir)},
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, expected, result.stderr)
            if args == ['--help']:
                self.assertIn('--check-version', result.stdout)
            elif expected == 0:
                self.assertIn(args[-1], result.stdout)


if __name__ == '__main__':
    unittest.main()
