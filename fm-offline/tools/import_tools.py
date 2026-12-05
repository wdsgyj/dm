#!/usr/bin/env python3
"""Maintenance-only, local import of the reference kit's selected build tools."""

import argparse
from contextlib import ExitStack
import copy
import gzip
import json
from pathlib import Path, PurePosixPath
import tarfile
import tempfile

from import_flutter import ROOT, digest

PREFIX = "flutter/engine/src/flutter/"
GROUPS = {
    "flutter-clang": ("buildtools/mac-arm64/clang/",),
    "flutter-android": (
        "third_party/android_tools/sdk/ndk/28.2.13676358/",
        "third_party/android_tools/sdk/platforms/android-36/",
        "third_party/android_tools/sdk/build-tools/36.1.0/",
        "third_party/android_tools/sdk/platform-tools/",
        "third_party/android_tools/sdk/cmdline-tools/latest/",
        "third_party/android_tools/sdk/licenses/",
        "third_party/android_embedding_dependencies/",
        "third_party/java/openjdk/",
        "third_party/gradle/bin/", "third_party/gradle/lib/",
        "third_party/gradle/LICENSE", "third_party/gradle/NOTICE",
        "third_party/gradle/README",
    ),
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-kit", type=Path, required=True)
    args = parser.parse_args()
    kit = args.reference_kit.resolve()
    reference = json.loads((ROOT / "required/materials.json").read_text())["reference_kit"]
    if digest(kit / "manifest.json") != reference["manifest_sha256"]:
        raise RuntimeError("Reference manifest changed")
    payload = next(x for x in reference["source_archive_payloads"]
                   if x["Path"] == "inputs/tools.tar.gz")
    source = kit / payload["Path"]
    if digest(source) != payload["SHA256"]:
        raise RuntimeError("Reference tools archive checksum mismatch")
    destination = ROOT / "required/tools"
    destination.mkdir(parents=True, exist_ok=True)
    for name in (*GROUPS, "flutter-support"):
        if (destination / (name + ".tar.gz")).exists():
            raise RuntimeError("Refusing to overwrite imported tools: " + name)
    stage = ROOT / "build/import"
    stage.mkdir(parents=True, exist_ok=True)
    reports = {name: {"files": 0, "uncompressed_bytes": 0, "cipd_stamps": {}}
               for name in (*GROUPS, "flutter-support")}
    with tempfile.TemporaryDirectory(dir=stage, prefix="tools-") as temporary:
        temporary = Path(temporary)
        with ExitStack() as stack:
            outputs = {}
            for name in reports:
                raw = stack.enter_context((temporary / (name + ".tar.gz")).open("wb"))
                gz = stack.enter_context(gzip.GzipFile(filename="", fileobj=raw,
                                                       mode="wb", mtime=0, compresslevel=3))
                outputs[name] = stack.enter_context(tarfile.open(fileobj=gz, mode="w|"))
            with tarfile.open(source, "r|gz") as archive:
                for member in archive:
                    path = member.name.removeprefix("./")
                    group = None
                    if path.startswith(PREFIX):
                        relative = path[len(PREFIX):]
                        group = next((name for name, prefixes in GROUPS.items()
                                      if any(relative.startswith(p) if p.endswith("/")
                                             else relative == p for p in prefixes)), None)
                        target = "engine/src/flutter/" + relative
                    elif path.startswith("store/downloads/support/"):
                        group = "flutter-support"
                        target = path.removeprefix("store/downloads/")
                    if group is None:
                        continue
                    if PurePosixPath(target).is_absolute() or ".." in PurePosixPath(target).parts:
                        raise RuntimeError("Unsafe tool archive member")
                    info = copy.copy(member)
                    info.name = target
                    info.uid = info.gid = info.mtime = 0
                    info.uname = info.gname = ""
                    stream = archive.extractfile(member) if member.isfile() else None
                    if member.isfile():
                        reports[group]["files"] += 1
                        reports[group]["uncompressed_bytes"] += member.size
                        if "/.versions/" in target and target.endswith(".cipd_version"):
                            data = stream.read()
                            import io
                            stream = io.BytesIO(data)
                            reports[group]["cipd_stamps"][target] = json.loads(data)
                    outputs[group].addfile(info, stream)
        lock_path = ROOT / "required/tools.lock.json"
        if lock_path.exists():
            raise RuntimeError("Refusing to replace existing tool lock")
        entries = []
        for name, report in reports.items():
            if not report["files"]:
                raise RuntimeError("No files found for tool group: " + name)
            candidate = temporary / (name + ".tar.gz")
            entries.append({"id": name, "archive": "tools/" + candidate.name,
                            "sha256": digest(candidate), "bytes": candidate.stat().st_size,
                            "layout": "support-root" if name == "flutter-support" else "flutter-root",
                            "reference_archive_sha256": payload["SHA256"],
                            "selection": "fixed-reference-tools; Android-36-build-tools-36.1.0-NDK-28.2.13676358",
                            **report})
            candidate.replace(destination / candidate.name)
            print("Imported", name, report["files"], "files,", entries[-1]["bytes"], "archive bytes", flush=True)
        lock_path.write_text(json.dumps({"schema": 1, "tools": entries,
                                        "reference_kit_required_at_build": False}, indent=2) + "\n")


if __name__ == "__main__":
    main()
