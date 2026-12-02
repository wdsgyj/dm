#!/usr/bin/env python3
"""Bootstrap archive round-trip, corruption and extraction boundary checks."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest

ROOT = next(parent for parent in Path(__file__).resolve().parents
            if (parent / 'build.sh').is_file() and (parent / 'required').is_dir())
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('dm_bootstrap_resources', ROOT / 'dm/native/tool/bootstrap_resources.py')
resources = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resources)

class ResourceTests(unittest.TestCase):
    def setUp(self):
        temporary = ROOT / 'build/tmp'
        temporary.mkdir(parents=True, exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(prefix='bootstrap-resources-', dir=temporary)
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.source = self.root / 'input'
        for name, content in {'sdk.json': b'{"schema":3}', 'native/command.a': b'command archive',
                              'runtimes/macos-arm64/release/libdm_runtime.a': b'runtime with DWARF',
                              'licenses/Dart-LICENSE': b'license',
                              **{name: b'unused' for name in resources.EXCLUDED}}.items():
            self.write(name, content)
        for name, original in resources.ALIASES.items():
            self.write(original, name.encode())
            self.write(name, name.encode())
        self.archive = self.root / 'resources.tar.xz'
        self.manifest = self.root / 'resources.json'
        self.out = self.root / 'restored'

    def write(self, name, data):
        path = self.source / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    def pack(self):
        return resources.pack(self.source, self.archive, self.manifest)

    def test_round_trip_preserves_link_inputs_symbols_and_notices(self):
        metadata = self.pack()
        resources.restore(self.archive, self.manifest, self.out)
        expected = {p.relative_to(self.source).as_posix(): p.read_bytes()
                    for p in self.source.rglob('*') if p.is_file() and p.relative_to(self.source).as_posix() not in resources.EXCLUDED}
        actual = {p.relative_to(self.out).as_posix(): p.read_bytes() for p in self.out.rglob('*') if p.is_file()}
        self.assertEqual(actual, expected)
        self.assertTrue(set(resources.ALIASES).isdisjoint(metadata['files']))

    def test_archive_is_reproducible(self):
        self.pack()
        other = self.root / 'second'
        other.mkdir()
        resources.pack(self.source, other / self.archive.name, other / self.manifest.name)
        self.assertEqual(self.archive.read_bytes(), (other / self.archive.name).read_bytes())
        self.assertEqual(self.manifest.read_bytes(), (other / self.manifest.name).read_bytes())

    def test_corrupt_archive_preserves_previous_resources(self):
        self.pack()
        self.out.mkdir()
        (self.out / 'keep').write_text('previous valid resources')
        self.archive.write_bytes(self.archive.read_bytes() + b'corrupt')
        with self.assertRaisesRegex(RuntimeError, 'checksum mismatch'):
            resources.restore(self.archive, self.manifest, self.out)
        self.assertEqual((self.out / 'keep').read_text(), 'previous valid resources')

    def test_platform_mismatch_is_rejected(self):
        self.write(next(iter(resources.ALIASES)), b'wrong platform')
        with self.assertRaisesRegex(RuntimeError, 'Kernel mismatch'):
            self.pack()
        self.assertFalse(self.archive.exists())

    def test_member_hash_mismatch_preserves_previous_resources(self):
        self.pack()
        metadata = json.loads(self.manifest.read_text())
        metadata['files']['sdk.json']['sha256'] = '0' * 64
        self.manifest.write_text(json.dumps(metadata))
        self.out.mkdir()
        (self.out / 'keep').write_text('keep')
        with self.assertRaisesRegex(RuntimeError, 'checksum mismatch'):
            resources.restore(self.archive, self.manifest, self.out)
        self.assertTrue((self.out / 'keep').exists())
        self.assertFalse(self.out.with_name(self.out.name + '-unpack').exists())

    def test_traversal_and_symlink_members_are_rejected(self):
        for name, kind in [('../escape', tarfile.REGTYPE), ('link', tarfile.SYMTYPE)]:
            with self.subTest(name=name):
                member = tarfile.TarInfo(name)
                member.type = kind
                member.linkname = '../escape' if kind == tarfile.SYMTYPE else ''
                with tarfile.open(self.archive, 'w:xz') as archive:
                    archive.addfile(member, io.BytesIO(b'') if member.isfile() else None)
                self.manifest.write_text(json.dumps({'schema': 1, 'archive': self.archive.name,
                    'sha256': hashlib.sha256(self.archive.read_bytes()).hexdigest(), 'files': {}, 'copies': {}}))
                with self.assertRaisesRegex(RuntimeError, 'Invalid.*path|Unexpected.*member'):
                    resources.restore(self.archive, self.manifest, self.out)
                self.assertFalse(self.out.exists())
                self.assertFalse((self.root / 'escape').exists())

if __name__ == '__main__':
    unittest.main()
