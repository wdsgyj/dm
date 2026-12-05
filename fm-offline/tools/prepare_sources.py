#!/usr/bin/env python3
"""Restore the locked Flutter source and authoritative dm Dart into build only."""

import argparse
import json
from pathlib import Path
import subprocess
import tarfile

from import_flutter import digest, git

ROOT = Path(__file__).resolve().parents[1]


def restore_flutter():
    lock = json.loads((ROOT / "required/sources.lock.json").read_text())
    source = next(x for x in lock["sources"] if x["id"] == "flutter")
    archive = ROOT / "required" / source["archive"]
    if digest(archive) != source["sha256"]:
        raise RuntimeError("Flutter source archive checksum mismatch")
    target = ROOT / "build/workspace/flutter"
    identity = target / ".fm-source.json"
    if identity.exists():
        if json.loads(identity.read_text()) != source:
            raise RuntimeError("Existing workspace has a different source identity")
        return target
    if target.exists() and any(target.iterdir()):
        raise RuntimeError("Refusing to overwrite an existing unverified workspace")
    gitdir = target / ".git"
    gitdir.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive) as package:
        package.extractall(gitdir, filter="data")
    if git(gitdir, "rev-parse", "HEAD") != source["revision"]:
        raise RuntimeError("Restored Flutter Git revision mismatch")
    if git(gitdir, "rev-parse", "HEAD^{tree}") != source["tree"]:
        raise RuntimeError("Restored Flutter Git tree mismatch")
    # Archive reads committed blobs directly: no hooks, smudge filters or downloads.
    process = subprocess.Popen(
        ["git", "--git-dir=" + str(gitdir), "archive", source["revision"]],
        stdout=subprocess.PIPE,
    )
    try:
        with tarfile.open(fileobj=process.stdout, mode="r|") as package:
            package.extractall(target, filter="data")
    finally:
        process.stdout.close()
    if process.wait() != 0:
        raise RuntimeError("Flutter source restoration failed")
    (gitdir / "config").write_text("[core]\n\tbare = false\n\thooksPath = /dev/null\n")
    git(gitdir, "read-tree", source["revision"])
    identity.write_text(json.dumps(source, indent=2) + "\n")
    return target


def restore_dart(flutter):
    required = ROOT / "../dm-offline/required"
    lock = json.loads((required / "sources.lock.json").read_text())
    source = next(x for x in lock["sources"] if x["id"] == "dart-sdk")
    target = flutter / "engine/src/flutter/third_party/dart"
    identity = target / ".fm-source.json"
    if identity.exists():
        if json.loads(identity.read_text()) != source:
            raise RuntimeError("Existing Dart workspace has a different source identity")
        return target
    archive = required / source["archive"]
    if digest(archive) != source["sha256"]:
        raise RuntimeError("Authoritative dm Dart archive checksum mismatch")
    if target.exists() and any(target.iterdir()):
        raise RuntimeError("Refusing to overwrite existing Dart source")
    target.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive) as package:
        package.extractall(target, filter="data")
    identity.write_text(json.dumps(source, indent=2) + "\n")
    return target


def main():
    argparse.ArgumentParser(description=__doc__).parse_args()
    flutter = restore_flutter()
    dart = restore_dart(flutter)
    print("Restored clean Flutter:", flutter)
    print("Restored authoritative Dart:", dart)
    print("Dependency restoration, patches and compilation remain pending.")


if __name__ == "__main__":
    main()
