"""Regression checks for verified patch boundaries, including new source files."""

import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import flutter_patches


class FlutterPatchesTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.flutter = self.root / "flutter"
        self.flutter.mkdir()
        self.directory = self.root / "required/patches"
        self.directory.mkdir(parents=True)
        self.addCleanup(patch.stopall)
        patch.object(flutter_patches, "ROOT", self.root).start()
        # Keep patch paths relative to this fixture's own repository.
        import subprocess
        subprocess.run(["git", "init", "-q", str(self.flutter)], check=True)
        self.entries = []
        self.add_patch("create.patch", None, b"first\n")
        self.add_patch("update.patch", b"first\n", b"second\n")

    def add_patch(self, filename, before, after):
        import difflib
        name = "new.dart"
        data = "diff --git a/new.dart b/new.dart\n"
        if before is None:
            data += "new file mode 100644\n"
        data += "".join(difflib.unified_diff(
            (before or b"").decode().splitlines(True), after.decode().splitlines(True),
            fromfile="a/" + name if before is not None else "/dev/null", tofile="b/" + name))
        (self.directory / filename).write_text(data)
        digest = lambda value: hashlib.sha256(value).hexdigest()
        self.entries.append({"file": filename, "sha256": digest(data.encode()),
                             "files": {name: {"before_sha256": digest(before) if before is not None else None,
                                              "after_sha256": digest(after)}}})
        (self.directory / "manifest.json").write_text(json.dumps({"patches": self.entries}))

    def test_create_update_and_repeated_application(self):
        flutter_patches.apply(self.flutter)
        self.assertEqual((self.flutter / "new.dart").read_bytes(), b"second\n")
        flutter_patches.apply(self.flutter)
        self.assertEqual((self.flutter / "new.dart").read_bytes(), b"second\n")

    def test_resume_at_intermediate_verified_boundary(self):
        (self.flutter / "new.dart").write_bytes(b"first\n")
        flutter_patches.apply(self.flutter)
        self.assertEqual((self.flutter / "new.dart").read_bytes(), b"second\n")

    def test_reject_unverified_existing_file_before_applying(self):
        target = self.flutter / "new.dart"
        target.write_bytes(b"user changes\n")
        with self.assertRaisesRegex(RuntimeError, "no verified patch boundary"):
            flutter_patches.apply(self.flutter)
        self.assertEqual(target.read_bytes(), b"user changes\n")

    def test_reject_symlink_even_if_its_content_matches(self):
        outside = self.root / "outside.dart"
        outside.write_bytes(b"first\n")
        (self.flutter / "new.dart").symlink_to(outside)
        with self.assertRaisesRegex(RuntimeError, "symlink"):
            flutter_patches.apply(self.flutter)
        self.assertEqual(outside.read_bytes(), b"first\n")

    def test_reject_modified_patch_without_creating_file(self):
        (self.directory / "create.patch").write_text("changed")
        with self.assertRaisesRegex(RuntimeError, "checksum mismatch"):
            flutter_patches.apply(self.flutter)
        self.assertFalse((self.flutter / "new.dart").exists())


if __name__ == "__main__":
    unittest.main()
