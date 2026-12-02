"""Default toolchain discovery and the OHOS reuse cache must never omit OHOS."""
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = next(p for p in Path(__file__).resolve().parents if (p / 'build.sh').is_file())
sys.path.insert(0, str(ROOT / 'dm/native/runtime/tools'))
sys.path.insert(0, str(ROOT / 'dm/native/tool'))
import host_tools
import rebuild_core


class OhosDefaultsTests(unittest.TestCase):
    def test_discovery_without_configuration_and_invalid_environment_fallback(self):
        default = Path('/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native')
        for environment in [{}, {'DM_OHOS_SDK': '', 'OHOS_NATIVE_HOME': '/missing', 'OHOS_NDK_HOME': ''}]:
            with patch.dict(os.environ, environment, clear=True), patch.object(Path, 'is_file', lambda p: default in p.parents):
                self.assertEqual(host_tools.ohos_native_sdk(), default)
                with self.assertRaisesRegex(RuntimeError, 'Searched: /explicit-missing'):
                    host_tools.ohos_native_sdk('/explicit-missing')

    def test_cache_requires_matching_source_patch_and_archive_checksums(self):
        temporary = ROOT / 'build/tmp'
        temporary.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=temporary, prefix='ohos-cache-') as folder:
            root = Path(folder)
            out = root / 'build'
            for name in ['sources.lock.json', 'patches/manifest.json']:
                file = root / 'required' / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text('{}')
            source = out / 'resources/rebuilt'
            source.mkdir(parents=True)
            info = {'runtimes': {'ohos-arm64': {}}, 'native_commands': {}}
            for mode in ['release', 'profile']:
                for kind in ['runtime', 'backend']:
                    relative = f'{kind}-{mode}.a'
                    file = source / relative
                    file.write_bytes(relative.encode())
                    entry = {'archive': relative, 'sha256': rebuild_core.digest(file)}
                    if kind == 'runtime':
                        info['runtimes']['ohos-arm64'][mode] = entry
                    else:
                        info['native_commands']['dm_gen_snapshot_linux_' + mode] = entry
            (source / 'sdk.json').write_text(json.dumps(info))
            proof = {'complete': True, 'source_lock_sha256': hashlib.sha256(b'{}').hexdigest(),
                     'patch_manifest_sha256': hashlib.sha256(b'{}').hexdigest(),
                     'resources_sha256': rebuild_core.digest(source / 'sdk.json')}
            record = out / 'metadata/core-rebuild.json'
            record.parent.mkdir()
            record.write_text(json.dumps(proof))
            with patch.object(rebuild_core, 'ROOT', root), patch.object(rebuild_core, 'OUT', out):
                cache, actual, _ = rebuild_core.cached_ohos()
                self.assertEqual(actual, info)
                self.assertEqual(len(list(cache.glob('*.a'))), 4)
                for key in ['source_lock_sha256', 'patch_manifest_sha256', 'resources_sha256']:
                    record.write_text(json.dumps({**proof, key: 'stale'}))
                    with self.assertRaisesRegex(RuntimeError, 'requires verified OHOS'):
                        rebuild_core.cached_ohos()
                record.write_text(json.dumps(proof))
                (source / 'backend-release.a').write_bytes(b'tampered')
                with self.assertRaisesRegex(RuntimeError, 'checksum mismatch'):
                    rebuild_core.cached_ohos()


if __name__ == '__main__':
    unittest.main()
