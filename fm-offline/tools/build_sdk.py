"""Build all FM SDK components and publish a verified standalone distribution."""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys

from import_flutter import ROOT, digest
from dm_inputs import find_sdk

TARGETS = ("android", "ios", "ios-simulator")


def run(script, *arguments):
    command = [sys.executable, "-B", str(ROOT / "tools" / script), *arguments]
    if script != "publish_sdk.py":
        command = ["/usr/bin/sandbox-exec", "-f", str(ROOT / "tools/offline.sb"), *command]
    # publish_sdk only copies/hashes local files; it starts all tool probes
    # under its own stricter profile, which also denies the builder inputs.
    subprocess.run(command, cwd=ROOT, check=True)


def non_native(entry):
    return (entry.get("native_rebuild_required") is False
            or isinstance(entry.get("files"), dict) and bool(entry["files"]) and all(
                name.startswith("packages/flutter_tools/") for name in entry["files"])
            or entry.get("format") in {"locked-pub-packages", "locked-app-pub-packages"})


def compatible_lock(path, key, previous_digest):
    """A retained build may predate appended Tools/Pub-only adaptations."""
    if digest(path) == previous_digest:
        return True
    document = json.loads(path.read_text())
    entries = document[key]
    for count in range(len(entries) - 1, -1, -1):
        if not non_native(entries[count]):
            break
        earlier = dict(document, **{key: entries[:count]})
        if hashlib.sha256((json.dumps(earlier, indent=2) + "\n").encode()).hexdigest() == previous_digest:
            return True
    return False


def verify_retained(provider):
    """Consume proven build outputs; never infer success from file existence."""
    for target in TARGETS:
        directory = ROOT / "build/artifacts" / ("fm_" + target.replace("-", "_") + "_release_arm64")
        manifest = json.loads((directory / "manifest.json").read_text())
        record = json.loads((ROOT / "build/metadata" / ("engine-build-" + target + ".json")).read_text())
        if (record.get("status") != "passed" or record.get("exit_code") != 0
                or record.get("sha256") != manifest["sha256"]
                or record.get("dm_package_sha256") != provider["package_sha256"]
                or manifest.get("dm_package_sha256") != provider["package_sha256"]
                or manifest.get("target") != target + "-arm64-release"
                or manifest.get("link_exit_code") != 0
                or manifest.get("defined_vm_api_counts") != {
                    "Dart_Initialize": 1, "Dart_Cleanup": 1, "Dart_CreateIsolateGroup": 1}
                or manifest.get("source_vm_or_cxx_implementation_dependencies") != []):
            raise RuntimeError("Retained Engine verification/provider mismatch: " + target)
        # Individual configure invocations can replace the current GN metadata.
        # Match the actual successful build record, never a newer configuration.
        configurations = [json.loads(p.read_text()) for p in (ROOT / "build/metadata").glob("gn-configurations*.json")]
        configuration = record.get("gn_configuration") or next(
            (c for c in configurations if c["input_fingerprint"] == record["configuration_fingerprint"]), None)
        if configuration is None:
            raise RuntimeError("Missing original GN build provenance for " + target + "; rebuild native artifacts")
        inputs = configuration["inputs"]
        for name, expected in inputs.items():
            if name == "dm-published-package":
                if expected != provider["package_sha256"]:
                    raise RuntimeError("Retained Engine dm provider changed")
                continue
            path = ROOT.parent / name
            if name == "fm-offline/required/patches/manifest.json":
                valid = compatible_lock(path, "patches", expected)
            elif name == "fm-offline/required/sources.lock.json":
                valid = compatible_lock(path, "sources", expected)
            elif name in {"fm-offline/tools/generate.py", "fm-offline/tools/dm_inputs.py"}:
                # Explicit --reuse-native keeps the recorded GN settings. These
                # two configuration generators are not rerun in this mode.
                continue
            else:
                valid = path.is_file() and digest(path) == expected
            if not valid:
                raise RuntimeError("Retained native input changed: " + name + "; run ./build.sh build")
        flags = next(c["gn_args"] for c in configuration["configurations"] if c["target"] == target)
        if (flags["target_cpu"] != "arm64" or flags["flutter_runtime_mode"] != "release"
                or flags["dart_version"] != provider["dart_revision"]
                or flags["dart_use_compressed_pointers"] is not False
                or (target.startswith("ios") and flags["ios_use_simulator"] != (target == "ios-simulator"))):
            raise RuntimeError("Unsupported retained Engine configuration: " + target)
        for name, spec in manifest["files"].items():
            relative = Path(name)
            if relative.is_absolute() or ".." in relative.parts:
                raise RuntimeError("Invalid retained Engine manifest path")
            path = directory / relative
            if not path.is_file() or digest(path) != spec["sha256"]:
                raise RuntimeError("Retained Engine file changed: " + str(path))
        if "gn_configuration" not in record:
            # Preserve verified provenance before a later configure replaces
            # the shared GN metadata, without changing the native artifacts.
            record["gn_configuration"] = configuration
            (ROOT / "build/metadata" / ("engine-build-" + target + ".json")).write_text(
                json.dumps(record, indent=2) + "\n")
        print("Verified retained Engine:", target, flush=True)
    if not (ROOT / "build/artifacts/fm_host_tools_arm64/manifest.json").is_file():
        raise RuntimeError("--reuse-native requires retained host tools; run ./build.sh build")
    # package_sdk.build_host additionally checks native input fingerprint and
    # every host payload hash before staging and running the font integration.


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reuse-native", action="store_true")
    args = parser.parse_args()
    provider = find_sdk(ios_simulator=True)
    if args.reuse_native:
        verify_retained(provider)
    else:
        run("generate.py", "--target", "all")
        run("build_engine.py", "--target", "all")
    run("prepare_tools.py")
    run("package_sdk.py")
    run("publish_sdk.py")


if __name__ == "__main__":
    main()
