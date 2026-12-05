"""Regression checks for immutable Pub inputs and verified metadata overlays."""

import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import app_pub


class AppPubTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.destination = self.root / 'sdk/bin/cache/packages'
        self.original = self.root / 'immutable/pubspec.yaml'
        self.original.parent.mkdir(parents=True)
        self.before = b'name: fixture\ndependencies:\n  lints: ^6.0.0\n'
        self.after = self.before.replace(b'^6.0.0', b'7.0.0-wip')
        self.original.write_bytes(self.before)
        target = self.destination / 'fixture/pubspec.yaml'
        target.parent.mkdir(parents=True)
        target.write_bytes(self.before)
        import difflib
        content = ''.join(difflib.unified_diff(self.before.decode().splitlines(True), self.after.decode().splitlines(True),
                          fromfile='a/fixture/pubspec.yaml', tofile='b/fixture/pubspec.yaml'))
        self.patch_file = self.root / 'required/fixture.patch'
        self.patch_file.parent.mkdir()
        self.patch_file.write_text(content)
        sha = lambda data: hashlib.sha256(data).hexdigest()
        self.overlay = {'patch': 'fixture.patch', 'sha256': sha(content.encode()),
                        'files': {'fixture/pubspec.yaml': {'before_sha256': sha(self.before), 'after_sha256': sha(self.after)}}}
        self.scope = patch.object(app_pub, 'ROOT', self.root)
        self.scope.start()
        self.addCleanup(self.scope.stop)

    def test_patch_only_sdk_copy_even_inside_ignored_enclosing_git_directory(self):
        import subprocess
        subprocess.run(['git', 'init', '-q', str(self.root)], check=True)
        (self.root / '.gitignore').write_text('sdk/\n')
        app_pub.apply_overlay(self.destination, self.overlay)
        self.assertEqual((self.destination / 'fixture/pubspec.yaml').read_bytes(), self.after)
        self.assertEqual(self.original.read_bytes(), self.before)

    def test_changed_input_is_rejected_without_mutation(self):
        target = self.destination / 'fixture/pubspec.yaml'
        target.write_bytes(b'local change\n')
        with self.assertRaisesRegex(RuntimeError, 'Unverified.*input'):
            app_pub.apply_overlay(self.destination, self.overlay)
        self.assertEqual(target.read_bytes(), b'local change\n')

    def test_changed_patch_is_rejected(self):
        self.patch_file.write_text('bad patch\n')
        with self.assertRaisesRegex(RuntimeError, 'checksum mismatch'):
            app_pub.apply_overlay(self.destination, self.overlay)
        self.assertEqual((self.destination / 'fixture/pubspec.yaml').read_bytes(), self.before)

    def test_wrong_output_hash_does_not_modify_sdk_copy(self):
        self.overlay['files']['fixture/pubspec.yaml']['after_sha256'] = '0' * 64
        with self.assertRaisesRegex(RuntimeError, 'output mismatch'):
            app_pub.apply_overlay(self.destination, self.overlay)
        self.assertEqual((self.destination / 'fixture/pubspec.yaml').read_bytes(), self.before)

    def test_traversal_is_rejected(self):
        self.overlay['files']['../escape'] = self.overlay['files'].pop('fixture/pubspec.yaml')
        with self.assertRaisesRegex(RuntimeError, 'Unsafe'):
            app_pub.apply_overlay(self.destination, self.overlay)


if __name__ == '__main__':
    unittest.main()
