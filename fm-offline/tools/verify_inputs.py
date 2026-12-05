#!/usr/bin/env python3
"""Read-only identity audit of the local FM inputs and authoritative dm references."""

import argparse
import hashlib
import json
from pathlib import Path


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(block)
    return checksum.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archives", action="store_true", help="also hash all FM archives and referenced dm source archives")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    materials = json.loads((root / "required/materials.json").read_text())
    plan = json.loads((root / "required/plan.json").read_text())
    checked = 0
    for item in materials["dm_metadata_refs"] + (materials["dm_source_archives"] if args.archives else []):
        path = root / item["path"]
        if not path.is_file():
            raise SystemExit("Missing referenced input: " + item["path"])
        if digest(path) != item["sha256"]:
            raise SystemExit("Changed referenced input; refresh analysis: " + item["path"])
        if "bytes" in item and path.stat().st_size != item["bytes"]:
            raise SystemExit("Size mismatch: " + item["path"])
        checked += 1
    authoritative = json.loads((root / "../dm-offline/required/metadata/upstream.json").read_text())
    if plan["dart"]["revision"] != authoritative["dart"]["commit"]:
        raise SystemExit("Plan Dart revision differs from dm authority")
    for lock_name, key in (("sources.lock.json", "sources"), ("tools.lock.json", "tools")):
        lock = root / "required" / lock_name
        if not lock.is_file():
            raise SystemExit("Missing FM input lock: " + lock_name)
        for item in json.loads(lock.read_text())[key]:
            archive = root / "required" / item["archive"]
            if not archive.is_file() or archive.stat().st_size != item["bytes"]:
                raise SystemExit("Missing or incorrect FM input size: " + item["archive"])
            if args.archives and digest(archive) != item["sha256"]:
                raise SystemExit("FM archive checksum mismatch: " + item["archive"])
            if item.get("format") in {"locked-pub-packages", "locked-app-pub-packages"}:
                package_lock = root / "required" / item.get("packages_lock", "packages.lock.json")
                if digest(package_lock) != item["packages_lock_sha256"]:
                    raise SystemExit("Flutter Tools package metadata checksum mismatch")
                packages = json.loads(package_lock.read_text())
                vendor_path = root / "../dm-offline/required/metadata/vendor.json"
                if digest(vendor_path) != packages["dm_vendor_sha256"]:
                    raise SystemExit("Flutter Tools shared package authority changed")
                shared = json.loads(vendor_path.read_text())["packages"]
                if set(packages["packages"]) & (set(shared) | set(packages.get("dm_source_packages", {}))):
                    raise SystemExit("Flutter Pub archive duplicates dm package providers")
                if item.get("format") == "locked-app-pub-packages":
                    if digest(root / "../dm-offline/required/sources.lock.json") != packages["dm_sources_sha256"]:
                        raise SystemExit("Application shared source authority changed")
                    overlay = packages["metadata_overlay"]
                    if digest(root / "required" / overlay["patch"]) != overlay["sha256"]:
                        raise SystemExit("Application Pub metadata patch checksum mismatch")
                    checked += 1
            checked += 1
    gradle = json.loads((root / "required/gradle.lock.json").read_text())
    archive = root / "required" / gradle["archive"]
    if not archive.is_file() or archive.stat().st_size != gradle["bytes"]:
        raise SystemExit("Missing or incorrect Gradle distribution size")
    if args.archives and digest(archive) != gradle["sha256"]:
        raise SystemExit("Gradle distribution checksum mismatch")
    checked += 1
    for item in json.loads((root / "required/android-app-tools.lock.json").read_text())["tools"]:
        archive = root / "required" / item["archive"]
        if archive.stat().st_size != item["bytes"] or (args.archives and digest(archive) != item["sha256"]):
            raise SystemExit("Android application tool identity mismatch: " + item["id"])
        if digest(root / "required" / item["package_metadata"]) != item["package_metadata_sha256"]:
            raise SystemExit("Android application package metadata changed")
        checked += 1
    maven = json.loads((root / "required/android-maven.lock.json").read_text())
    archive = root / "required" / maven["archive"]
    if not archive.is_file() or archive.stat().st_size != maven["bytes"]:
        raise SystemExit("Missing or incorrect Android Maven archive size")
    if args.archives and digest(archive) != maven["sha256"]:
        raise SystemExit("Android Maven archive checksum mismatch")
    checked += 1
    manifest = json.loads((root / "required/patches/manifest.json").read_text())
    for item in manifest["patches"]:
        if digest(root / "required/patches" / item["file"]) != item["sha256"]:
            raise SystemExit("FM patch checksum mismatch: " + item["file"])
        checked += 1
    print("Verified", checked, "FM/dm input records.")
    print("FM archives and patches verified; compilation and full SDK offline acceptance remain pending.")


if __name__ == "__main__":
    main()
