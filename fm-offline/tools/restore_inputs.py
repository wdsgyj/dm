#!/usr/bin/env python3
"""Restore FM-owned locked inputs locally; never access the reference kit or network."""

import argparse
import json
from pathlib import Path
import tarfile

from configure_dart import main as configure_dart
from import_flutter import ROOT, digest


def restore(entry, destination):
    archive = ROOT / "required" / entry["archive"]
    if not archive.is_file():
        raise RuntimeError("Missing offline input: " + entry["archive"])
    if archive.stat().st_size != entry["bytes"] or digest(archive) != entry["sha256"]:
        raise RuntimeError("Offline input checksum mismatch: " + entry["archive"])
    markers = ROOT / "build/metadata/restored-inputs"
    markers.mkdir(parents=True, exist_ok=True)
    marker = markers / (entry["id"] + ".json")
    if marker.exists():
        if json.loads(marker.read_text()) != entry:
            raise RuntimeError("Restored input identity changed: " + entry["id"])
        return
    destination.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive) as package:
        # Source archives only contain independent dependency roots. Tools and
        # sources must not overwrite tracked Flutter code or existing dm aliases.
        for member in package.getmembers():
            relative = Path(member.name)
            if relative.is_absolute() or ".." in relative.parts:
                raise RuntimeError("Unsafe offline member: " + member.name)
            target = destination / relative
            if member.isfile() and (target.exists() or target.is_symlink()):
                raise RuntimeError("Existing file needs review before restore: " + str(relative))
        package.extractall(destination, filter="data")
    marker.write_text(json.dumps(entry, indent=2) + "\n")
    print("Restored", entry["id"], flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sources-only", action="store_true")
    args = parser.parse_args()
    configure_dart()
    flutter = ROOT / "build/workspace/flutter"
    lock = json.loads((ROOT / "required/sources.lock.json").read_text())
    for entry in lock["sources"]:
        if entry.get("format") == "committed-worktrees":
            restore(entry, flutter)
        elif entry.get("format") == "locked-app-pub-packages":
            restore(entry, ROOT / "build/resources/flutter-app-packages")
        elif entry.get("format") == "locked-pub-packages":
            restore(entry, ROOT / "build/resources/flutter-tools-packages")
    if not args.sources_only:
        lock = json.loads((ROOT / "required/tools.lock.json").read_text())
        for entry in lock["tools"]:
            destination = ROOT / "build/resources" if entry["layout"] == "support-root" else flutter
            restore(entry, destination)
    from android_app_tools import restore as restore_app_tools
    restore_app_tools()
    print("Offline input restoration complete; SDK compilation is a separate step.")


if __name__ == "__main__":
    main()
