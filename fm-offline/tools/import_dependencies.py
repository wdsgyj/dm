#!/usr/bin/env python3
"""Maintenance import of Flutter-only committed dependencies, excluding dm providers."""

import argparse
import gzip
import json
import importlib.util
from pathlib import Path, PurePosixPath
import subprocess
import tarfile
import tempfile

from import_flutter import ROOT, digest, git


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-kit", required=True, type=Path)
    args = parser.parse_args()
    kit = args.reference_kit.resolve()
    materials = json.loads((ROOT / "required/materials.json").read_text())
    reference = materials["reference_kit"]
    if digest(kit / "manifest.json") != reference["manifest_sha256"]:
        raise RuntimeError("Reference manifest changed")
    manifest = json.loads((kit / "manifest.json").read_text())
    configured = json.loads((ROOT / "build/metadata/configured-sources.json").read_text())
    aliases = configured["shared_aliases"]
    flutter = ROOT / "build/workspace/flutter"
    baseline = ROOT / "build/metadata/Flutter.DEPS.original"
    baseline.write_bytes(subprocess.run(
        ["git", "-C", str(flutter), "show", "HEAD:DEPS"],
        check=True, stdout=subprocess.PIPE).stdout)
    spec = importlib.util.spec_from_file_location("flutter_deps_parser",
        flutter / "engine/src/tools/dart/create_updated_flutter_deps.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    _, dependencies = module.ParseDepsFile(baseline)
    selected = []
    omitted = []
    deviations = []
    for entry in manifest["Repositories"]:
        path = entry["Path"].removeprefix("flutter/")
        if (not entry["Path"].startswith("flutter/engine/")
                or path.startswith("engine/src/flutter/third_party/dart")
                or path in aliases
                or "/prebuilts/emsdk" in path):
            omitted.append(entry["Path"])
        else:
            declared = dependencies.get(path)
            declared = declared.get("url") if isinstance(declared, dict) else declared
            if isinstance(declared, str) and "@" in declared:
                revision = declared.rsplit("@", 1)[1]
                if revision != entry["Revision"]:
                    deviations.append({"path": path, "baseline_revision": revision,
                                    "reference_revision": entry["Revision"],
                                    "status": "use-reference-kit-fixed-version; user-authorized"})
            selected.append(entry)
    expected = next(x for x in reference["source_archive_payloads"]
                    if x["Path"] == "inputs/sources.tar.gz")
    source = kit / expected["Path"]
    if digest(source) != expected["SHA256"]:
        raise RuntimeError("Reference archive changed")
    stage_root = ROOT / "build/import"
    stage_root.mkdir(parents=True, exist_ok=True)
    report = []
    with tempfile.TemporaryDirectory(dir=stage_root, prefix="dependencies-") as temporary:
        stage = Path(temporary)
        paths = {entry["Path"] + "/.git/": stage / str(i)
                 for i, entry in enumerate(selected)}
        for directory in paths.values():
            directory.mkdir()
            (directory / "refs").mkdir()
            (directory / "config").write_text("[core]\n\tbare = true\n")
        with tarfile.open(source, "r|gz") as archive:
            for member in archive:
                if not member.isfile() or "/.git/" not in member.name:
                    continue
                name = member.name.removeprefix("./")
                prefix = name.split("/.git/", 1)[0] + "/.git/"
                if prefix not in paths:
                    continue
                relative = name[len(prefix):]
                if ".." in PurePosixPath(relative).parts:
                    raise RuntimeError("Unsafe Git member")
                if relative in {"objects/info/alternates", "objects/info/http-alternates"}:
                    raise RuntimeError("External Git dependencies are not allowed")
                if relative.startswith(("objects/", "refs/")) or relative in {"HEAD", "shallow", "packed-refs", "index"}:
                    target = paths[prefix] / relative
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(archive.extractfile(member).read())
        output = ROOT / "required/sources/flutter-dependencies.tar.gz"
        if output.exists():
            raise RuntimeError("Dependency archive already exists; refusing to overwrite")
        temporary_archive = stage / "sources.tar.gz"
        with temporary_archive.open("wb") as raw, gzip.GzipFile(
                filename="", fileobj=raw, mode="wb", mtime=0) as compressed:
            with tarfile.open(fileobj=compressed, mode="w|", format=tarfile.PAX_FORMAT) as archive:
                for entry in selected:
                    directory = paths[entry["Path"] + "/.git/"]
                    revision = entry["Revision"]
                    # Dependency snapshots retain an index and its tree/blobs,
                    # but may intentionally omit the original commit object.
                    tree = git(directory, "write-tree")
                    destination = entry["Path"].removeprefix("flutter/")
                    process = subprocess.Popen(
                        ["git", "--git-dir=" + str(directory), "archive",
                         "--prefix=" + destination + "/", tree],
                        stdout=subprocess.PIPE,
                    )
                    count = 0
                    try:
                        with tarfile.open(fileobj=process.stdout, mode="r|") as original:
                            for member in original:
                                archive.addfile(member, original.extractfile(member)
                                                if member.isfile() else None)
                                count += member.isfile()
                    finally:
                        process.stdout.close()
                    if process.wait():
                        raise RuntimeError("Git archive failed: " + destination)
                    report.append({
                        "path": destination, "revision": revision, "tree": tree,
                        "url": entry["URL"], "files": count,
                        "tree_identity": "archived-index-and-Git-objects; original-commit-object-not-required",
                    })
                    print("Imported", destination, count, "files", flush=True)
        temporary_archive.replace(output)
    lock_path = ROOT / "required/sources.lock.json"
    lock = json.loads(lock_path.read_text())
    lock["sources"].append({
        "id": "flutter-dependencies",
        "archive": "sources/flutter-dependencies.tar.gz",
        "format": "committed-worktrees",
        "sha256": digest(output), "bytes": output.stat().st_size,
        "repositories": report,
        "omitted_reference_repositories": omitted,
        "reference_archive_sha256": expected["SHA256"],
        "legacy_custom_patch_applied": False,
        "dm_providers_excluded": sorted(aliases),
        "baseline_deviations": deviations,
    })
    lock_path.write_text(json.dumps(lock, indent=2) + "\n")
    print("Flutter-only dependency archive:", output.stat().st_size, "bytes")


if __name__ == "__main__":
    main()
