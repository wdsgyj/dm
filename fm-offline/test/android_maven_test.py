"""Maven material identity checks and relocation-safe Gradle wiring."""
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
from android_maven import verify_repository, wire_home


class AndroidMavenTest(unittest.TestCase):
    def test_identity_rejects_tampering_and_extra_binaries(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            path = root / 'a.jar'
            path.write_bytes(b'verified jar')
            files = {'a.jar': {'bytes': path.stat().st_size,
                               'sha256': hashlib.sha256(path.read_bytes()).hexdigest()}}
            verify_repository(root, files)
            path.write_bytes(b'changed  jar')
            with self.assertRaisesRegex(RuntimeError, 'identity'): verify_repository(root, files)
            path.write_bytes(b'verified jar')
            (root / 'untracked.jar').touch()
            with self.assertRaisesRegex(RuntimeError, 'inventory'): verify_repository(root, files)

    def test_repository_paths_survive_sdk_relocation(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            sdk = root / 'SDK 中文'
            home = sdk / 'bin/cache/fm-gradle-home'
            repo = sdk / 'bin/cache/fm-android-maven'
            wire_home(home, repo, '// script')
            moved = root / 'moved SDK'
            sdk.rename(moved)
            home = moved / 'bin/cache/fm-gradle-home'
            config = json.loads((home / 'init.d/fm-repositories.json').read_text())
            for key, path in config.items():
                self.assertFalse(Path(path).is_absolute())
                self.assertEqual((home / path).resolve(), (moved / 'bin/cache/fm-android-maven' / ('engine' if key == 'engine' else 'maven')).resolve())
            self.assertIn('offline = true', (home / 'init.d/fm-repositories.gradle').read_text())


if __name__ == '__main__': unittest.main()
