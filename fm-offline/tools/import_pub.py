#!/usr/bin/env python3
"""Import only Flutter Tools packages absent from dm's authoritative package set."""

import argparse
import io
import json
from pathlib import Path
import subprocess
import tarfile

from import_flutter import ROOT, digest
from dm_inputs import find_sdk
from compiler_packages import prepare


def yaml_documents(documents):
    dart = ROOT / "build/workspace/flutter/engine/src/flutter/third_party/dart"
    packages = prepare(dart)
    provider = find_sdk()
    result = subprocess.run(
        [str(Path(provider["sdk"]) / "bin/dart"), "run", "--packages=" + str(packages),
         str(ROOT / "tools/read_package_yaml.dart")],
        input=json.dumps(documents), capture_output=True, text=True, check=True,
    )
    return json.loads(result.stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", required=True, type=Path)
    args = parser.parse_args()
    materials = json.loads((ROOT / "required/materials.json").read_text())
    expected = next(x for x in materials["reference_kit"]["source_archive_payloads"]
                    if x["Path"] == "inputs/pub.tar.gz")
    if digest(args.archive) != expected["SHA256"]:
        raise RuntimeError("Reference Pub archive checksum mismatch")
    flutter = ROOT / "build/workspace/flutter"
    vendor = json.loads((ROOT.parent / "dm-offline/required/metadata/vendor.json").read_text())["packages"]
    destination = ROOT / "required/sources/flutter-tools-pub.tar.gz"
    lock_path = ROOT / "required/packages.lock.json"
    if destination.exists() or lock_path.exists():
        raise RuntimeError("Pub import already exists; inspect before replacing")
    with tarfile.open(args.archive) as archive:
        members = archive.getmembers()
        pubspecs = {m.name.split("/")[4]: m for m in members
                    if m.isfile() and len(m.name.split("/")) == 6
                    and m.name.startswith("cache/pub/hosted/pub.dev/")
                    and m.name.endswith("/pubspec.yaml")}
        names = sorted(pubspecs)
        documents = [(flutter / "pubspec.lock").read_text(),
                     (flutter / "packages/flutter_tools/pubspec.yaml").read_text()]
        documents += [archive.extractfile(pubspecs[name]).read().decode() for name in names]
        local_paths = sorted((flutter / "engine/src/flutter/third_party/pkg").glob("*/pubspec.yaml"))
        documents += [path.read_text() for path in local_paths]
        values = yaml_documents(documents)
        locked, tool = values[:2]
        specs = dict(zip(names, values[2:2 + len(names)]))
        local_specs = {spec["name"]: {"path": str(path.parent.relative_to(flutter)), "pubspec": spec}
                       for path, spec in zip(local_paths, values[2 + len(names):])}
        pending = ["flutter_tools"]
        chosen = {}
        dm = set()
        while pending:
            name = pending.pop()
            if name in chosen or name in dm:
                continue
            if name in vendor:
                dm.add(name)
                pending.extend(vendor[name]["pubspec"].get("dependencies", {}))
                continue
            if name == "flutter_tools":
                spec = tool
            else:
                item = locked["packages"].get(name)
                pinned = tool.get("dependencies", {}).get(name)
                if isinstance(pinned, str) and pinned and pinned[0].isdigit():
                    version = pinned
                elif item is not None and item["source"] == "hosted":
                    version = item["version"]
                else:
                    raise RuntimeError("Missing locked hosted package: " + name)
                local = local_specs.get(name)
                if local and str(local["pubspec"].get("version")) == version:
                    chosen[name] = local["pubspec"]
                    pending.extend(local["pubspec"].get("dependencies", {}))
                    continue
                key = name + "-" + version
                if key not in specs:
                    raise RuntimeError("Missing offline Flutter package: " + key)
                spec = specs[key]
                if spec["name"] != name or str(spec["version"]) != version:
                    raise RuntimeError("Flutter package identity mismatch: " + key)
            chosen[name] = spec
            pending.extend(spec.get("dependencies", {}))
        chosen.pop("flutter_tools")
        local_chosen = {name: local_specs[name] for name in chosen if name in local_specs
                        and chosen[name] == local_specs[name]["pubspec"]}
        chosen = {name: spec for name, spec in chosen.items() if name not in local_chosen}
        prefixes = {"cache/pub/hosted/pub.dev/" + name + "-" + str(spec["version"]): name
                    for name, spec in chosen.items()}
        files = 0
        with tarfile.open(destination, "w:gz", format=tarfile.PAX_FORMAT) as output:
            for member in members:
                prefix = "/".join(member.name.split("/")[:5])
                if prefix not in prefixes:
                    continue
                if not (member.isfile() or member.isdir()):
                    raise RuntimeError("Unexpected Pub archive member type: " + member.name)
                relative = Path(member.name).relative_to(prefix)
                if ".." in relative.parts:
                    raise RuntimeError("Unsafe Pub archive member: " + member.name)
                info = tarfile.TarInfo(str(Path(prefixes[prefix]) / relative))
                info.mode = member.mode
                info.type = member.type
                info.size = member.size
                output.addfile(info, io.BytesIO(archive.extractfile(member).read()) if member.isfile() else None)
                files += member.isfile()
    data = {"schema": 1, "selection": "Flutter Tools production dependency closure; dm packages always authoritative",
            "reference_archive_sha256": expected["SHA256"],
            "flutter_lock_sha256": digest(flutter / "pubspec.lock"),
            "dm_vendor_sha256": digest(ROOT.parent / "dm-offline/required/metadata/vendor.json"),
            "packages": chosen, "local_packages": local_chosen, "dm_packages": sorted(dm)}
    lock_path.write_text(json.dumps(data, indent=2) + "\n")
    lock = ROOT / "required/sources.lock.json"
    data = json.loads(lock.read_text())
    data["sources"].append({"id": "flutter-tools-pub", "archive": str(destination.relative_to(ROOT / "required")),
                            "sha256": digest(destination), "bytes": destination.stat().st_size,
                            "packages_lock_sha256": digest(lock_path),
                            "files": files, "format": "locked-pub-packages"})
    lock.write_text(json.dumps(data, indent=2) + "\n")
    print("Imported", len(chosen), "Flutter-only packages; reused", len(dm), "dm packages;", destination.stat().st_size, "bytes")


if __name__ == "__main__":
    main()
