"""Run focused Flutter Tools backport regressions using dm's pinned test runner."""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
from urllib.parse import unquote, urlparse

from import_flutter import ROOT, digest


def verify(provider, config, resolve_dm_package, *, record_use_only=False):
    flutter = ROOT / "build/workspace/flutter"
    tools = flutter / "packages/flutter_tools"
    out = ROOT / "build/tests/flutter-tools"
    vendor_path = ROOT.parent / "dm-offline/required/metadata/vendor.json"
    vendor = json.loads(vendor_path.read_text())["packages"]
    lock = json.loads((ROOT / "required/packages.lock.json").read_text())
    if digest(vendor_path) != lock["dm_vendor_sha256"]:
        raise RuntimeError("Test package authority differs from verified production packages")
    data = json.loads(config.read_text())
    packages = {item["name"]: item for item in data["packages"]}
    pending = ["test"]
    visited = set()
    added = []
    while pending:
        name = pending.pop()
        if name in visited:
            continue
        visited.add(name)
        if name not in packages:
            if name not in vendor:
                raise RuntimeError("Missing authoritative dm test package: " + name)
            item = vendor[name]
            path = resolve_dm_package(item)
            if not (path / "pubspec.yaml").is_file():
                raise RuntimeError("Missing local test package: " + name)
            language = re.search(r"(\d+)\.(\d+)", item["pubspec"]["environment"]["sdk"])
            packages[name] = {"name": name, "rootUri": path.resolve().as_uri() + "/",
                              "packageUri": "lib/", "languageVersion": language[1] + "." + language[2]}
            added.append(name)
        if name in vendor:
            pending.extend(vendor[name]["pubspec"].get("dependencies", {}))
        elif name in lock["packages"]:
            pending.extend(lock["packages"][name].get("dependencies", {}))
        elif name in lock.get("local_packages", {}):
            pending.extend(lock["local_packages"][name]["pubspec"].get("dependencies", {}))
        else:
            raise RuntimeError("Unverified test dependency: " + name)
    # package:test locates its root package from this configuration's URI.
    test_config = tools / ".dart_tool/package_config.json"
    test_config.parent.mkdir(parents=True, exist_ok=True)
    test_config.write_text(json.dumps({"configVersion": 2,
                                      "packages": [packages[n] for n in sorted(packages)]}, indent=2) + "\n")
    runner = Path(unquote(urlparse(packages["test"]["rootUri"]).path)) / "bin/test.dart"
    tests = [ROOT / "test/flutter_tools_compatibility_test.dart",
             tools / "test/general.shard/fm_product_test.dart",
             tools / "test/general.shard/base/build_test.dart",
             tools / "test/general.shard/dart/analysis_test.dart",
             tools / "test/general.shard/isolated/native_assets_manifest_test.dart",
             tools / "test/general.shard/isolated/macos/native_assets_host_test.dart",
             tools / "test/general.shard/base/io_test.dart",
             tools / "test/general.shard/build_system/targets/icon_tree_shaker_test.dart",
             tools / "test/general.shard/build_system/targets/common_test.dart",
             tools / "test/general.shard/artifacts_test.dart"]
    if record_use_only:
        tests = [ROOT / "test/record_use_integration_test.dart"]
    command = [str(Path(provider["sdk"]) / "bin/dart"), "--packages=" + str(test_config),
               str(runner), "--reporter=expanded", "--concurrency=1", "--timeout=60s",
               *map(str, tests)]
    name = "record-use-integration" if record_use_only else "compatibility"
    log = out / (name + "-tests.log")
    print("Running offline Flutter Tools compatibility tests; log:", log.relative_to(ROOT), flush=True)
    with log.open("w") as stream:
        result = subprocess.run(command, cwd=tools, stdout=stream, stderr=subprocess.STDOUT,
                                env=dict(os.environ, FM_TEST_ROOT=str(ROOT), FM_TEST_DM_SDK=provider["sdk"],
                                         FLUTTER_ROOT=str(flutter)))
    report = {"status": "passed" if result.returncode == 0 else "failed",
              "exit_code": result.returncode, "command": command,
              "dm_sdk": provider["sdk"], "dm_sha256": provider["consumed_files"]["bin/dm"],
              "dm_vendor_sha256": digest(vendor_path), "test_only_dm_packages": sorted(added),
              "patch_manifest_sha256": digest(ROOT / "required/patches/manifest.json"),
              "package_config_sha256": digest(test_config), "tests": list(map(str, tests)),
              "test_source_sha256": {str(path): digest(path) for path in tests},
              "log": str(log.relative_to(ROOT)),
              "full_app_or_device_acceptance": False}
    completed = re.search(r"\+(\d+): All tests passed!", log.read_text(errors="replace"))
    report["passed_tests"] = int(completed[1]) if completed else None
    cache = tools / ".dart_tool/test"
    if result.returncode == 0 and cache.is_dir():
        report["removed_test_cache_bytes"] = sum(
            path.stat().st_size for path in cache.rglob("*") if path.is_file())
        shutil.rmtree(cache)
    (out / (name + "-result.json")).write_text(json.dumps(report, indent=2) + "\n")
    if result.returncode:
        print(log.read_text(errors="replace")[-16000:])
        raise SystemExit(result.returncode)
    print(log.read_text(errors="replace")[-3000:])


if __name__ == "__main__":
    import argparse
    from dm_inputs import find_sdk
    from prepare_tools import external_dm_package
    dart = ROOT / "build/workspace/flutter/engine/src/flutter/third_party/dart"

    def resolve(item):
        source = item["source"]
        return ((dart if source == "dart-sdk" else dart / source) / item["prefix"]
                if source == "dart-sdk" or source.startswith("third_party/")
                else external_dm_package(item))

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--record-use", action="store_true")
    args = parser.parse_args()
    verify(find_sdk(), ROOT / "build/tests/flutter-tools/package_config.json", resolve,
           record_use_only=args.record_use)
