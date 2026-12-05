#!/usr/bin/env python3
"""Restore dm dependencies once and save Flutter dependency changes as a patch."""

import ast
import difflib
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

from import_flutter import digest
from prepare_sources import restore_dart, restore_flutter
from flutter_patches import apply as apply_flutter_patches

ROOT = Path(__file__).resolve().parents[1]
DM = ROOT / "../dm-offline/required"
DART_PATH = "engine/src/flutter/third_party/dart"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def mapping(sources, flutter):
    rows = json.loads((ROOT / "required/dependency-audit.json").read_text())["rows"]
    aliases = {x["id"]: x["flutter_path"].removeprefix("flutter/")
               for x in rows if x["flutter_path"]}
    result = {}
    # A dependency may also appear outside Dart under a different directory name.
    # Compare repository identities, e.g. llvm_libc and the Engine vector_math.
    import runpy
    parser = runpy.run_path(str(flutter / "engine/src/tools/dart/create_updated_flutter_deps.py"))
    _, dependencies = parser["ParseDepsFile"](str(flutter / "DEPS"))
    def repository(url):
        return url.rstrip("/").removesuffix(".git").replace("https://", "").replace("http://", "")
    by_repository = {repository(item["url"]): item for item in sources if "url" in item}
    for path, value in dependencies.items():
        value = value.get("url") if isinstance(value, dict) else value
        if isinstance(value, str) and "@" in value:
            provider = by_repository.get(repository(value.rsplit("@", 1)[0]))
            if provider is not None:
                result[path] = provider
    for source in sources:
        identifier = source["id"]
        if identifier == "dart-sdk":
            result[DART_PATH] = source
        elif identifier.startswith("third_party/"):
            result[DART_PATH + "/" + identifier] = source
            if identifier in aliases:
                result[aliases[identifier]] = source
    vendor = json.loads((DM / "metadata/vendor.json").read_text())["packages"]
    for path in dependencies:
        if not path.startswith("engine/src/flutter/third_party/pkg/"):
            continue
        package = vendor.get(path.rsplit("/", 1)[-1])
        if package:
            provider = dict(next(x for x in sources if x["id"] == package["source"]))
            provider["mount_subdir"] = package["prefix"]
            result[path] = provider
    return result


def patch_deps(flutter, paths, sources):
    original = subprocess.run(
        ["git", "-C", str(flutter), "show", "HEAD:DEPS"],
        check=True, stdout=subprocess.PIPE,
    ).stdout.decode()
    lines = original.splitlines(keepends=True)
    offsets = [0]
    for line in lines:
        offsets.append(offsets[-1] + len(line))
    changes = []
    found = set()
    deps_node = None
    source_by_id = {x["id"]: x for x in sources}
    version_vars = {"dart_revision": source_by_id["dart-sdk"]["revision"]}
    for source in sources:
        name = source["id"].split("/")[-1]
        if name == "src":
            name = source["id"].split("/")[-2]
        version_vars["dart_" + name + "_rev"] = source["revision"]
    for node in ast.parse(original).body:
        if not isinstance(node, ast.Assign) or not isinstance(node.value, ast.Dict):
            continue
        names = {x.id for x in node.targets if isinstance(x, ast.Name)}
        for key, value in zip(node.value.keys, node.value.values):
            if not isinstance(key, ast.Constant):
                continue
            replacement = None
            if "vars" in names:
                if key.value in version_vars:
                    replacement = repr(version_vars[key.value])
                elif key.value in {"download_dart_sdk", "download_emsdk"}:
                    replacement = "False"
            elif "deps" in names and key.value in paths:
                source = paths[key.value]
                if isinstance(value, ast.Dict):
                    value = next(v for k, v in zip(value.keys, value.values)
                                 if isinstance(k, ast.Constant) and k.value == "url")
                replacement = repr(source["url"] + "@" + source["revision"])
                found.add(key.value)
            elif ("deps" in names and str(key.value).startswith(DART_PATH + "/")
                  and isinstance(value, (ast.Constant, ast.BinOp))):
                # An unprovided Dart repository is outside the dm source lock.
                # Never silently fetch or reuse its old Flutter version.
                replacement = "None"
            if replacement is not None:
                changes.append((offsets[value.lineno - 1] + value.col_offset,
                                offsets[value.end_lineno - 1] + value.end_col_offset,
                                replacement))
        if "deps" in names:
            deps_node = node.value
    if deps_node is None:
        raise RuntimeError("Flutter DEPS dictionary not found")
    missing = sorted(set(paths) - found)
    if missing:
        position = offsets[deps_node.end_lineno - 1] + deps_node.end_col_offset - 1
        separator = "\n" if original[:position].rstrip().endswith(",") else ",\n"
        addition = separator + "  # dm authoritative source dependencies.\n"
        for path in missing:
            source = paths[path]
            addition += "  " + repr(path) + ": " + repr(
                source["url"] + "@" + source["revision"]) + ",\n"
        position = offsets[deps_node.end_lineno - 1] + deps_node.end_col_offset - 1
        changes.append((position, position, addition))
    updated = original
    for start, end, replacement in sorted(changes, reverse=True):
        updated = updated[:start] + replacement + updated[end:]
    ast.parse(updated)
    patch = "".join(difflib.unified_diff(
        original.splitlines(keepends=True), updated.splitlines(keepends=True),
        fromfile="a/DEPS", tofile="b/DEPS",
    ))
    patchdir = ROOT / "required/patches"
    patchdir.mkdir(parents=True, exist_ok=True)
    path = patchdir / "0001-authoritative-dart-dependencies.patch"
    if path.exists() and path.read_text() != patch:
        raise RuntimeError("Existing dependency patch differs; review before replacing")
    path.write_text(patch)
    source_lock = json.loads((ROOT / "required/sources.lock.json").read_text())
    entry = {
        "file": path.name, "sha256": digest(path), "kind": "dependency-versions-and-paths",
        "baseline_revision": next(x["revision"] for x in source_lock["sources"]
                                  if x["id"] == "flutter"),
        "files": {"DEPS": {"before_sha256": sha(original.encode()),
                           "after_sha256": sha(updated.encode())}},
    }
    manifest_path = patchdir / "manifest.json"
    manifest = json.loads(manifest_path.read_text()) if manifest_path.exists() else {
        "schema": 1, "patches": [],
        "dart_patches_authority": "../../../dm-offline/required/patches/manifest.json",
    }
    previous = next((x for x in manifest["patches"] if x["file"] == entry["file"]), None)
    if previous is not None and previous != entry:
        raise RuntimeError("Existing dependency patch manifest differs")
    if previous is None:
        manifest["patches"].insert(0, entry)
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n")
    apply_flutter_patches(flutter)
    return entry


def restore_dependencies(dart, sources):
    for source in sources:
        if not source["id"].startswith("third_party/"):
            continue
        target = dart / source["id"]
        identity = target / ".fm-source.json"
        if identity.is_file():
            if json.loads(identity.read_text()) != source:
                raise RuntimeError("Dependency workspace identity mismatch: " + source["id"])
            continue
        if target.exists() and any(target.iterdir()):
            raise RuntimeError("Refusing to merge an existing dependency: " + source["id"])
        archive = DM / source["archive"]
        if digest(archive) != source["sha256"]:
            raise RuntimeError("dm archive checksum mismatch: " + source["id"])
        target.mkdir(parents=True, exist_ok=True)
        with tarfile.open(archive) as package:
            package.extractall(target, filter="data")
        identity.write_text(json.dumps(source, indent=2) + "\n")


def apply_dm_patches(dart):
    path = DM / "patches/upstream_patches.py"
    spec = importlib.util.spec_from_file_location("dm_authoritative_patches", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    component = module.manifest()["components"]["dart-sdk"]
    files = {name: identity for patch in component["patches"]
             for name, identity in patch["files"].items()}
    if not all(digest(dart / name) == identity["after_sha256"]
               for name, identity in files.items()):
        # Refresh only verified generated files when the authoritative dm
        # patch set changes. Patches always consume immutable archive inputs.
        previous_path = ROOT / "build/metadata/configured-sources.json"
        previous = (json.loads(previous_path.read_text()).get("dm_patches", {}).get("files", {})
                    if previous_path.is_file() else {})
        source = next(item for item in json.loads((DM / "sources.lock.json").read_text())["sources"]
                      if item["id"] == "dart-sdk")
        archive = DM / source["archive"]
        if digest(archive) != source["sha256"]:
            raise RuntimeError("Authoritative Dart archive checksum mismatch")
        overlay = ROOT / "build/overlays/dart-sdk"
        with tempfile.TemporaryDirectory(prefix="fm-dart-patch-") as temporary:
            baseline = Path(temporary)
            with tarfile.open(archive) as package:
                for name, identity in files.items():
                    member = package.getmember(name)
                    if not member.isfile():
                        raise RuntimeError("Dart patch input is not a regular file: " + name)
                    original = package.extractfile(member).read()
                    accepted = {sha(original), identity["after_sha256"]}
                    if name in previous:
                        accepted.add(previous[name]["after_sha256"])
                    if digest(dart / name) not in accepted:
                        raise RuntimeError("Unverified changes to generated Dart patch input: " + name)
                    destination = baseline / name
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    destination.write_bytes(original)
            module.prepare("dart-sdk", baseline, revision=component["revision"], output=overlay)
        for name in files:
            shutil.copy2(overlay / name, dart / name)
    return {"manifest_sha256": digest(DM / "patches/manifest.json"),
            "revision": component["revision"], "files": files}


def main():
    flutter = restore_flutter()
    dart = restore_dart(flutter)
    sources = json.loads((DM / "sources.lock.json").read_text())["sources"]
    paths = mapping(sources, flutter)
    patch = patch_deps(flutter, paths, sources)
    restore_dependencies(dart, sources)
    for alias, source in paths.items():
        if alias == DART_PATH or alias.startswith(DART_PATH + "/"):
            continue
        link = flutter / alias
        canonical = (dart if source["id"] == "dart-sdk" else dart / source["id"]) / source.get("mount_subdir", ".")
        link.parent.mkdir(parents=True, exist_ok=True)
        relative = os.path.relpath(canonical, link.parent)
        if link.is_symlink() and link.resolve() == canonical.resolve():
            continue
        if link.exists() or link.is_symlink():
            raise RuntimeError("Existing Flutter shared dependency needs review: " + alias)
        link.symlink_to(relative, target_is_directory=True)
    patches = apply_dm_patches(dart)
    report = {
        "status": "sources-configured-not-built",
        "dm_source_lock_sha256": digest(DM / "sources.lock.json"),
        "dm_patches": patches, "flutter_dependency_patch": patch,
        "sources": [{"id": x["id"], "revision": x["revision"], "sha256": x["sha256"],
                     "archive": "../dm-offline/required/" + x["archive"]}
                    for x in sources if x["id"] != "dart-git-identity"],
        "shared_aliases": {path: str(((Path(DART_PATH) if item["id"] == "dart-sdk" else Path(DART_PATH) / item["id"]) / item.get("mount_subdir", "."))) for path, item in paths.items()
                           if path != DART_PATH and not path.startswith(DART_PATH + "/")},
        "reference_kit_required": False,
    }
    (ROOT / "build/metadata/configured-sources.json").write_text(
        json.dumps(report, indent=2) + "\n")
    print("Configured", len(paths), "dependency paths with one dm source per dependency.")
    print("Flutter dependency patch:", patch["file"])
    print("Existing dm Dart patches applied without adding source adaptations.")


if __name__ == "__main__":
    main()
