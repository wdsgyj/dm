"""Android SDK delta restoration verifies preexisting files and ZIP boundaries."""
import hashlib
import json
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import android_app_tools as tools


class AndroidAppToolsTest(unittest.TestCase):
    def fixture(self, root, member='prefix/bin/tool', mode=0o100755):
        archive = root / 'required/tools/tool.zip'
        archive.parent.mkdir(parents=True)
        with zipfile.ZipFile(archive, 'w') as package:
            info = zipfile.ZipInfo(member)
            info.external_attr = mode << 16
            package.writestr(info, b'payload')
        metadata = root / 'required/package.xml'
        metadata.write_text('<package/>')
        sha = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
        entry = {'id': 'test;1', 'archive': 'tools/tool.zip', 'bytes': archive.stat().st_size,
                 'sha256': sha(archive), 'install': 'cmake/1', 'prefix': 'prefix',
                 'package_metadata': 'package.xml', 'package_metadata_sha256': sha(metadata)}
        (root / 'required/android-app-tools.lock.json').write_text(json.dumps({'tools': [entry]}))
        return root / 'build/workspace/flutter/engine/src/flutter/third_party/android_tools/sdk/cmake/1/bin/tool'

    def test_restore_permissions_idempotence_and_modified_install_rejection(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            executable = self.fixture(root)
            with patch.object(tools, 'ROOT', root):
                tools.restore()
                self.assertEqual(executable.read_bytes(), b'payload')
                self.assertEqual(executable.stat().st_mode & 0o777, 0o755)
                tools.restore()
                executable.write_bytes(b'changed')
                with self.assertRaisesRegex(RuntimeError, 'differs'): tools.restore()

    def test_traversal_and_symlink_rejected(self):
        for member, mode in [('prefix/../escape', 0o100644), ('prefix/link', 0o120777)]:
            with self.subTest(member=member), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                self.fixture(root, member, mode)
                with patch.object(tools, 'ROOT', root), self.assertRaisesRegex(RuntimeError, 'Unsafe'):
                    tools.restore()


if __name__ == '__main__': unittest.main()
