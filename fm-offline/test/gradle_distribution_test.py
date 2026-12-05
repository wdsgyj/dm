"""Gradle offline cache identity and extraction boundary regressions."""

import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import gradle_distribution as gradle


class GradleDistributionTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.sdk = self.root / 'sdk'
        patcher = patch.object(gradle, 'ROOT', self.root)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.archive = self.root / 'required/tools/gradle-9.1.0-all.zip'
        self.archive.parent.mkdir(parents=True)
        self.entry = {'version': '9.1.0', 'type': 'all',
                      'distribution_url': 'https://services.gradle.org/distributions/gradle-9.1.0-all.zip',
                      'archive': 'tools/gradle-9.1.0-all.zip'}
        self.make_archive()

    def make_archive(self, extra=None):
        with zipfile.ZipFile(self.archive, 'w') as archive:
            item = zipfile.ZipInfo('gradle-9.1.0/bin/gradle')
            item.external_attr = 0o100755 << 16
            archive.writestr(item, b'#!/bin/sh\nexit 0\n')
            archive.writestr('gradle-9.1.0/lib/gradle-launcher-9.1.0.jar', b'test launcher')
            if extra:
                archive.writestr(extra, b'unexpected')
        self.entry.update(bytes=self.archive.stat().st_size,
                          sha256=hashlib.sha256(self.archive.read_bytes()).hexdigest())
        (self.root / 'required/gradle.lock.json').write_text(json.dumps(self.entry))

    def test_stage_and_seed_original_wrapper_url_idempotently(self):
        relative = gradle.wrapper_directory(self.entry)
        self.assertEqual(relative.as_posix(),
                         'wrapper/dists/gradle-9.1.0-all/7wzd0jkjit61aq2p43wpjgij9')
        metadata = gradle.stage_sdk(self.sdk)
        self.assertEqual(gradle.stage_sdk(self.sdk), metadata)
        home = self.root / 'isolated-cache'
        gradle.seed_wrapper_cache(self.sdk, home)
        gradle.seed_wrapper_cache(self.sdk, home)
        launcher = home / relative / 'gradle-9.1.0/bin/gradle'
        self.assertEqual(launcher.stat().st_mode & 0o777, 0o755)
        self.assertEqual(launcher.read_bytes(), b'#!/bin/sh\nexit 0\n')
        self.assertTrue((home / relative / (self.archive.name + '.ok')).is_file())

    def test_reject_corrupt_archive_before_installing(self):
        self.archive.write_bytes(b'corrupt')
        with self.assertRaisesRegex(RuntimeError, 'archive identity'):
            gradle.stage_sdk(self.sdk)
        self.assertFalse((self.sdk / 'bin/cache/fm-gradle-home').exists())

    def test_reject_archive_path_traversal(self):
        self.make_archive('gradle-9.1.0/../../escaped')
        with self.assertRaisesRegex(RuntimeError, 'Unsafe'):
            gradle.stage_sdk(self.sdk)
        self.assertFalse((self.sdk / 'bin/cache/fm-gradle.json').exists())
        self.assertFalse((self.root / 'escaped').exists())

    def test_reject_tampered_sdk_distribution(self):
        gradle.stage_sdk(self.sdk)
        launcher = (self.sdk / 'bin/cache/fm-gradle-home' / gradle.wrapper_directory(self.entry)
                    / 'gradle-9.1.0/lib/gradle-launcher-9.1.0.jar')
        launcher.write_bytes(b'tampered')
        with self.assertRaisesRegex(RuntimeError, 'file identity'):
            gradle.seed_wrapper_cache(self.sdk, self.root / 'isolated-cache')

    def test_reject_extra_jar_in_existing_isolated_cache(self):
        gradle.stage_sdk(self.sdk)
        home = self.root / 'isolated-cache'
        gradle.seed_wrapper_cache(self.sdk, home)
        extra = home / gradle.wrapper_directory(self.entry) / 'gradle-9.1.0/lib/injected.jar'
        extra.write_bytes(b'extra')
        with self.assertRaisesRegex(RuntimeError, 'inventory'):
            gradle.seed_wrapper_cache(self.sdk, home)


if __name__ == '__main__':
    unittest.main()
