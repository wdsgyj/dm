#!/usr/bin/env python3
"""Maintenance-only import of a clean, single-commit Flutter Git snapshot."""

import argparse
import gzip
import hashlib
import json
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
REVISION = "6b182d2c7585eba26d4edce0f97630effd256c33"
TAG = "3.44.9"


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def git(directory, *args, data=None):
    return subprocess.run(
        ["git", "--git-dir=" + str(directory), "-c", "core.hooksPath=/dev/null",
         "-c", "core.fsmonitor=false", *args],
        input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True,
    ).stdout.decode().strip()


def import_snapshot(kit):
    inventory = json.loads((ROOT / "required/materials.json").read_text())
    reference = inventory["reference_kit"]
    if digest(kit / "manifest.json") != reference["manifest_sha256"]:
        raise RuntimeError("Reference manifest identity changed; review it before importing")
    source = kit / "inputs/sources.tar.gz"
    expected = next(x for x in reference["source_archive_payloads"]
                    if x["Path"] == "inputs/sources.tar.gz")
    if source.stat().st_size != expected["Bytes"] or digest(source) != expected["SHA256"]:
        raise RuntimeError("Reference source archive identity mismatch")
    stage_root = ROOT / "build/import"
    stage_root.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=stage_root, prefix="flutter-") as temporary:
        stage = Path(temporary)
        original = stage / "original.git"
        original.mkdir()
        with tarfile.open(source, "r|gz") as package:
            for member in package:
                name = member.name.removeprefix("./")
                if not name.startswith("flutter/.git/") or not member.isfile():
                    continue
                name = name.removeprefix("flutter/.git/")
                relative = PurePosixPath(name)
                if relative.is_absolute() or ".." in relative.parts:
                    raise RuntimeError("Unsafe Git archive member")
                if name in {"objects/info/alternates", "objects/info/http-alternates"}:
                    raise RuntimeError("External Git object dependencies are not permitted")
                if name.startswith(("objects/", "refs/")) or name in {"HEAD", "packed-refs", "shallow"}:
                    target = original / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(package.extractfile(member).read())
        (original / "config").write_text("[core]\n\tbare = true\n")
        if git(original, "rev-parse", "refs/tags/" + TAG + "^{commit}") != REVISION:
            raise RuntimeError("Archived Flutter tag differs from selected baseline")
        tree = git(original, "rev-parse", REVISION + "^{tree}")
        minimal = stage / "snapshot.git"
        (minimal / "objects/pack").mkdir(parents=True)
        (minimal / "refs/heads").mkdir(parents=True)
        (minimal / "refs/tags").mkdir(parents=True)
        (minimal / "config").write_text("[core]\n\tbare = true\n")
        (minimal / "HEAD").write_text("ref: refs/heads/stable\n")
        (minimal / "refs/heads/stable").write_text(REVISION + "\n")
        (minimal / "refs/tags" / TAG).write_text(REVISION + "\n")
        (minimal / "shallow").write_text(REVISION + "\n")
        objects = set(git(original, "rev-list", "--objects", "--no-object-names",
                          REVISION + "^{tree}").splitlines())
        objects.add(REVISION)
        git(original, "pack-objects", "--threads=1", "--compression=6",
            str(minimal / "objects/pack/pack"),
            data=("\n".join(sorted(objects)) + "\n").encode())
        git(minimal, "fsck", "--full", "--no-reflogs")
        candidate = stage / "flutter.git.tar.gz"
        with candidate.open("wb") as raw, gzip.GzipFile(
                filename="", fileobj=raw, mode="wb", mtime=0) as compressed:
            with tarfile.open(fileobj=compressed, mode="w|", format=tarfile.PAX_FORMAT) as package:
                for path in sorted(minimal.rglob("*")):
                    name = path.relative_to(minimal).as_posix()
                    info = package.gettarinfo(str(path), arcname=name)
                    info.uid = info.gid = 0
                    info.uname = info.gname = ""
                    info.mtime = 0
                    info.mode = 0o755 if path.is_dir() else 0o644
                    if path.is_file():
                        with path.open("rb") as stream:
                            package.addfile(info, stream)
                    else:
                        package.addfile(info)
        destination = ROOT / "required/sources/flutter-3.44.9.git.tar.gz"
        destination.parent.mkdir(parents=True, exist_ok=True)
        checksum = digest(candidate)
        if destination.exists() and digest(destination) != checksum:
            raise RuntimeError("Existing Flutter snapshot differs; refusing to replace it")
        if not destination.exists():
            shutil.copyfile(candidate, destination)
        lock_path = ROOT / "required/sources.lock.json"
        lock = json.loads(lock_path.read_text()) if lock_path.exists() else {"schema": 1, "sources": []}
        entry = {
            "id": "flutter", "version": TAG, "revision": REVISION, "tree": tree,
            "archive": "sources/flutter-3.44.9.git.tar.gz",
            "sha256": checksum, "bytes": destination.stat().st_size,
            "format": "single-commit-shallow-git",
            "provenance": {
                "reference_kit_revision": reference["revision"],
                "reference_archive_sha256": expected["SHA256"],
                "tag_verified_against_archived_git_objects": True,
                "independent_network_verification": False,
                "legacy_custom_patch_applied": False,
            },
        }
        lock["sources"] = [x for x in lock["sources"] if x["id"] != "flutter"] + [entry]
        lock_path.write_text(json.dumps(lock, indent=2) + "\n")
        plan_path = ROOT / "required/plan.json"
        plan = json.loads(plan_path.read_text())
        plan["flutter"]["target_revision"] = REVISION
        plan["flutter"]["target_tree"] = tree
        plan["flutter"]["selection"] = "archived-official-tag-and-tree-verified; clean-single-commit-snapshot"
        plan["phases"][0]["source_verification_pending"] = []
        plan_path.write_text(json.dumps(plan, ensure_ascii=False, indent=2) + "\n")
        print(json.dumps(entry, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-kit", required=True, type=Path)
    args = parser.parse_args()
    import_snapshot(args.reference_kit.resolve())


if __name__ == "__main__":
    main()
