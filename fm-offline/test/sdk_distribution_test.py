"""Reject stale native inputs, corrupt embedded dm resources and nonportable SDKs."""

import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from build_sdk import compatible_lock
from publish_sdk import inventory, verify_dm


def checksum(data):
    return hashlib.sha256(data).hexdigest()


class SDKDistributionTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)

    def test_native_reuse_allows_only_appended_tools_changes(self):
        path = self.root / "manifest.json"
        native = {"files": {"engine/src/vm.cc": {}}, "sha256": "old"}
        initial = {"schema": 1, "patches": [native]}
        data = (json.dumps(initial, indent=2) + "\n").encode()
        expected = checksum(data)
        tools = {"files": {"packages/flutter_tools/lib/src/build.dart": {}}}
        path.write_text(json.dumps(dict(initial, patches=[native, tools]), indent=2) + "\n")
        self.assertTrue(compatible_lock(path, "patches", expected))
        path.write_text(json.dumps(dict(initial, patches=[native, tools, native]), indent=2) + "\n")
        self.assertFalse(compatible_lock(path, "patches", expected))
        changed = dict(native, sha256="modified")
        path.write_text(json.dumps(dict(initial, patches=[changed, tools]), indent=2) + "\n")
        self.assertFalse(compatible_lock(path, "patches", expected))

    def test_native_reuse_rejects_new_native_source_material(self):
        path = self.root / "sources.json"
        initial = {"sources": [{"id": "flutter", "sha256": "base"}]}
        expected = checksum((json.dumps(initial, indent=2) + "\n").encode())
        for extra, accepted in [({"format": "locked-pub-packages"}, True),
                                ({"id": "new-native-library", "files": 42}, False)]:
            path.write_text(json.dumps({"sources": [*initial["sources"], extra]}, indent=2) + "\n")
            self.assertEqual(compatible_lock(path, "sources", expected), accepted)

    def make_dm(self):
        sdk = self.root / "fm-sdk"
        dm = sdk / "bin/cache/dart-sdk"
        files = {}
        for name in ("bin/dm", "bin/dart", "bin/dmr", "runtimes/ios/libdm_runtime.a"):
            path = dm / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(name.encode())
            path.chmod(0o755)
            files[name] = checksum(path.read_bytes())
        package = json.dumps({"files": files}).encode()
        (dm / "package.json").write_bytes(package)
        return sdk, dm, checksum(package)

    def test_dm_verification_checks_runtime_beyond_executable(self):
        sdk, dm, expected = self.make_dm()
        verify_dm(sdk, expected)
        (dm / "runtimes/ios/libdm_runtime.a").write_bytes(b"corrupt")
        with self.assertRaisesRegex(RuntimeError, "Embedded dm file changed"):
            verify_dm(sdk, expected)

    def test_dm_manifest_cannot_escape_embedded_sdk(self):
        sdk, dm, _ = self.make_dm()
        package = json.dumps({"files": {"../../outside": "hash"}}).encode()
        (dm / "package.json").write_bytes(package)
        with self.assertRaisesRegex(RuntimeError, "Invalid SDK manifest path"):
            verify_dm(sdk, checksum(package))

    def test_inventory_rejects_external_and_broken_links(self):
        sdk = self.root / "sdk"
        sdk.mkdir()
        outside = self.root / "outside"
        outside.write_text("borrowed resource")
        link = sdk / "resource"
        for target in (str(outside), "../outside", "missing"):
            link.symlink_to(target)
            with self.assertRaisesRegex(RuntimeError, "nonportable or broken symlink"):
                inventory(sdk)
            link.unlink()
        (sdk / "internal").write_text("local")
        link.symlink_to("internal")
        self.assertEqual(inventory(sdk)["resource"], {"symlink": "internal"})

    def test_inventory_rejects_external_git_object_store(self):
        path = self.root / ".git/objects/info/alternates"
        path.parent.mkdir(parents=True)
        path.write_text("/external/git/objects\n")
        with self.assertRaisesRegex(RuntimeError, "external object store"):
            inventory(self.root)


if __name__ == "__main__":
    unittest.main()
