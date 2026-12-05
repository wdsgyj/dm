#!/usr/bin/env python3
"""Compile patched Flutter Tools and verify compatibility with the published dm SDK."""

import json
from pathlib import Path
import re
import subprocess
import tarfile

from import_flutter import ROOT, digest
from dm_inputs import find_sdk
from restore_inputs import restore
from flutter_patches import apply
from verify_tools_compatibility import verify as verify_compatibility


def external_dm_package(item):
    required = ROOT.parent / "dm-offline/required"
    source = next(x for x in json.loads((required / "sources.lock.json").read_text())["sources"]
                  if x["id"] == item["source"])
    archive = required / source["archive"]
    if digest(archive) != source["sha256"]:
        raise RuntimeError("Shared dm package archive checksum mismatch")
    destination = ROOT / "build/resources/dm-packages" / item["source"]
    marker = destination / (item["prefix"].replace("/", "_") + ".fm-source.json")
    if marker.is_file():
        if json.loads(marker.read_text()) != source:
            raise RuntimeError("Shared dm package identity changed")
    else:
        if (destination / item["prefix"]).exists():
            raise RuntimeError("Unverified shared dm package directory")
        with tarfile.open(archive) as package:
            members = [m for m in package.getmembers()
                       if m.name.startswith(item["prefix"] + "/")]
            if not members:
                raise RuntimeError("Shared package prefix absent from dm archive")
            destination.mkdir(parents=True, exist_ok=True)
            package.extractall(destination, members=members, filter="data")
        marker.write_text(json.dumps(source, indent=2) + "\n")
    return destination / item["prefix"]


def main():
    flutter = ROOT / "build/workspace/flutter"
    patches = apply(flutter)
    lock_path = ROOT / "required/packages.lock.json"
    lock = json.loads(lock_path.read_text())
    vendor_path = ROOT.parent / "dm-offline/required/metadata/vendor.json"
    if digest(vendor_path) != lock["dm_vendor_sha256"]:
        raise RuntimeError("Dart package authority changed; refresh the package closure")
    if digest(flutter / "pubspec.lock") != lock["flutter_lock_sha256"]:
        raise RuntimeError("Flutter package lock changed")
    source_lock = json.loads((ROOT / "required/sources.lock.json").read_text())
    entry = next(x for x in source_lock["sources"] if x["id"] == "flutter-tools-pub")
    if digest(lock_path) != entry["packages_lock_sha256"]:
        raise RuntimeError("Flutter Tools package metadata checksum mismatch")
    external = ROOT / "build/resources/flutter-tools-packages"
    restore(entry, external)
    vendor = json.loads(vendor_path.read_text())["packages"]
    dart = flutter / "engine/src/flutter/third_party/dart"

    def resolve_dm_package(item):
        source = item["source"]
        return ((dart if source == "dart-sdk" else dart / source) / item["prefix"]
                if source == "dart-sdk" or source.startswith("third_party/")
                else external_dm_package(item))

    specs = {name: (external / name, spec) for name, spec in lock["packages"].items()}
    for name, item in lock.get("local_packages", {}).items():
        specs[name] = (flutter / item["path"], item["pubspec"])
    for name in lock["dm_packages"]:
        item = vendor[name]
        path = resolve_dm_package(item)
        specs[name] = (path, item["pubspec"])
    specs["flutter_tools"] = (flutter / "packages/flutter_tools", {"environment": {"sdk": "^3.10.0"}})
    packages = []
    for name, (path, spec) in sorted(specs.items()):
        if not (path / "pubspec.yaml").is_file():
            raise RuntimeError("Missing local package: " + str(path))
        version = re.search(r"(\d+)\.(\d+)", spec["environment"]["sdk"])
        if version is None:
            raise RuntimeError("Unsupported package language constraint: " + name)
        packages.append({"name": name, "rootUri": path.resolve().as_uri() + "/",
                         "packageUri": "lib/", "languageVersion": version[1] + "." + version[2]})
    out = ROOT / "build/tests/flutter-tools"
    out.mkdir(parents=True, exist_ok=True)
    config = out / "package_config.json"
    config.write_text(json.dumps({"configVersion": 2, "packages": packages}, indent=2) + "\n")
    provider = find_sdk()
    kernel = out / "flutter_tools.dill"
    if kernel.exists():
        kernel.unlink()
    command = [str(Path(provider["sdk"]) / "bin/dart"), "compile", "kernel",
               "--packages=" + str(config), "-o", str(kernel),
               str(flutter / "packages/flutter_tools/bin/flutter_tools.dart")]
    log = out / "compile.log"
    print("Compiling Flutter Tools with verified compatibility patches and", len(packages), "local packages; log:", log.relative_to(ROOT), flush=True)
    with log.open("w") as stream:
        result = subprocess.run(command, cwd=flutter, stdout=stream, stderr=subprocess.STDOUT)
    report = {"command": command, "exit_code": result.returncode,
              "dm_sdk": provider["sdk"], "dm_sha256": provider["consumed_files"]["bin/dm"],
              "dm_package_sha256": provider["package_sha256"],
              "package_config_sha256": digest(config), "package_lock_sha256": digest(lock_path),
              "flutter_revision": "6b182d2c7585eba26d4edce0f97630effd256c33",
              "status": "passed" if result.returncode == 0 else "blocked-source-compatibility-review",
              "kernel_exists": kernel.is_file(), "source_changes": True,
              "patch_manifest_sha256": digest(ROOT / "required/patches/manifest.json"),
              "compatibility_patches": [item["file"] for item in patches
                                         if item["kind"] == "approved-flutter-tools-upstream-compatibility-backport"],
              "full_sdk_complete": False, "packages": packages}
    (out / "result.json").write_text(json.dumps(report, indent=2) + "\n")
    if result.returncode:
        print(log.read_text(errors="replace")[-14000:])
        raise SystemExit(result.returncode)
    verify_compatibility(provider, config, resolve_dm_package)
    print("Flutter Tools kernel and compatibility tests passed; SDK packaging and application builds remain pending.")


if __name__ == "__main__":
    main()
