#!/usr/bin/env python3
"""Offline dependency reconstruction, source drift and path boundary checks."""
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
spec = importlib.util.spec_from_file_location('dm_vendor_sources', ROOT / 'dm/native/tool/vendor_sources.py')
vendor = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vendor)

class VendorSourceTests(unittest.TestCase):
    def setUp(self):
        temporary = ROOT / 'build/tmp'
        temporary.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(prefix='vendor-source-', dir=temporary)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.required = self.root / 'required'
        (self.required / 'metadata').mkdir(parents=True)
        self.archive = self.required / 'source.tar.gz'
        with tarfile.open(self.archive, 'w:gz') as archive:
            for name, data in {'pkg/example/lib/value.dart': b'const value = 42;',
                               'pkg/example/LICENSE': b'license',
                               'pkg/example/test/unused.dart': b'not a build input'}.items():
                info = tarfile.TarInfo(name)
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
        self.pubspec = {'name': 'example', 'environment': {'sdk': '^3.14.0'}}
        self.contents = {'example/lib/value.dart': b'const value = 42;',
                         'example/LICENSE': b'license',
                         'example/pubspec.yaml': (json.dumps(self.pubspec, indent=2) + '\n').encode()}
        self.metadata = {'schema': 2, 'packages': {'example': {'source': 'dart-sdk', 'prefix': 'pkg/example',
            'implementation': ['lib', 'bin'], 'pubspec': self.pubspec,
            'extra_files': {'LICENSE': {'source': 'dart-sdk', 'path': 'pkg/example/LICENSE'}}}},
            'files': {name: hashlib.sha256(content).hexdigest() for name, content in self.contents.items()}}
        self.save_metadata()
        (self.required / 'sources.lock.json').write_text(json.dumps({'sources': [{
            'id': 'dart-sdk', 'archive': self.archive.name, 'sha256': vendor.digest(self.archive)}]}))
        self.out = self.root / 'vendor'

    def save_metadata(self):
        (self.required / 'metadata/vendor.json').write_text(json.dumps(self.metadata))

    def test_source_only_restore_keeps_metadata_and_license(self):
        vendor.restore(self.required, self.out)
        actual = {p.relative_to(self.out).as_posix(): p.read_bytes() for p in self.out.rglob('*') if p.is_file()}
        self.assertEqual(actual, self.contents)

    def test_corrupt_source_preserves_previous_output(self):
        self.out.mkdir()
        (self.out / 'keep').write_text('previous')
        self.archive.write_bytes(self.archive.read_bytes() + b'changed')
        with self.assertRaisesRegex(RuntimeError, 'archive checksum mismatch'):
            vendor.restore(self.required, self.out)
        self.assertEqual((self.out / 'keep').read_text(), 'previous')
        self.assertFalse(self.out.with_name('vendor-unpack').exists())

    def test_source_file_drift_is_rejected(self):
        self.metadata['files']['example/lib/value.dart'] = '0' * 64
        self.save_metadata()
        with self.assertRaisesRegex(RuntimeError, 'source checksum mismatch'):
            vendor.restore(self.required, self.out)
        self.assertFalse(self.out.exists())

    def test_missing_file_is_rejected(self):
        self.metadata['files']['example/lib/missing.dart'] = '0' * 64
        self.save_metadata()
        with self.assertRaisesRegex(RuntimeError, 'missing files'):
            vendor.restore(self.required, self.out)
        self.assertFalse(self.out.exists())

    def test_traversal_is_rejected(self):
        self.metadata['files']['../escape'] = '0' * 64
        self.save_metadata()
        with self.assertRaisesRegex(RuntimeError, 'Invalid vendor path'):
            vendor.restore(self.required, self.out)
        self.assertFalse((self.root / 'escape').exists())

if __name__ == '__main__':
    unittest.main()
