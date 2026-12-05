#!/usr/bin/env python3
"""Generate host and mobile Release GN configurations using upstream build logic."""

import argparse
import hashlib
import importlib.machinery
import importlib.util
import json
from pathlib import Path
import subprocess
import sys

from import_flutter import ROOT, digest
from dm_inputs import prepare as prepare_dm
from compiler_packages import prepare as prepare_compiler_packages


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", choices=("host", "android", "ios", "ios-simulator", "all"), default="all")
    args = parser.parse_args()
    flutter = ROOT / "build/workspace/flutter"
    engine = flutter / "engine/src"
    simulator = args.target == "ios-simulator"
    dm_inputs = prepare_dm(ios_simulator=simulator or args.target == "all")
    if args.target == "all":
        # all uses the regular configuration/provider records, including the
        # simulator runtime. The explicit simulator target keeps its own record.
        (ROOT / "build/metadata/dm-inputs.json").write_text(json.dumps(dm_inputs, indent=2) + "\n")
    source_lock = json.loads((ROOT / "required/sources.lock.json").read_text())
    dm = ROOT / "../dm-offline/required"
    dart_source = next(x for x in json.loads((dm / "sources.lock.json").read_text())["sources"]
                       if x["id"] == "dart-sdk")
    source = next(x for x in source_lock["sources"] if x["id"] == "flutter")
    deps = next(x for x in source_lock["sources"] if x["id"] == "flutter-dependencies")
    skia = next(x for x in deps["repositories"] if x["path"].endswith("/third_party/skia"))
    # Worktree-only dependencies have no redundant Git object database. Resolve
    # version labels from their audited source locks instead of a parent repo.
    versions = {
        (engine / "flutter").resolve(): source["revision"],
        (engine / "flutter/third_party/dart").resolve(): dart_source["revision"],
        (engine / "flutter/third_party/skia").resolve(): skia["revision"],
    }
    inputs = {str(p.relative_to(ROOT.parent)): digest(p) for p in (
        ROOT / "required/sources.lock.json", ROOT / "required/tools.lock.json",
        ROOT / "required/patches/manifest.json", dm / "sources.lock.json",
        dm / "patches/manifest.json", Path(__file__).resolve(),
        ROOT / "tools/dm_inputs.py",
        ROOT / "tools/compiler_packages.py", dm / "metadata/vendor.json",
        ROOT / "tools/stage_frontend.py",
    )}
    inputs["dm-published-package"] = dm_inputs["package_sha256"]
    fingerprint = hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()
    loader = importlib.machinery.SourceFileLoader("fm_upstream_gn", str(engine / "flutter/tools/gn"))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    upstream = importlib.util.module_from_spec(spec)
    loader.exec_module(upstream)
    upstream.get_repository_version = lambda path: versions[Path(path).resolve()]
    upstream.get_content_hash = lambda: fingerprint[:40]
    # The hook form deletes the shared SDK link directory first. Ordinary
    # setup atomically refreshes each link, avoiding transient missing headers.
    subprocess.run([sys.executable, str(engine / "build/mac/darwin_sdk.py")],
                   cwd=flutter, check=True)
    dart = engine / "flutter/third_party/dart"
    if digest(dart / "runtime/include/dart_api.h") != dm_inputs["consumed_files"]["include/dart_api.h"]:
        raise RuntimeError("Published dm API header differs from the locked compiler sources")
    bootstrap = dart / "tools/sdks/dart-sdk"
    sdk = Path(dm_inputs["sdk"])
    if bootstrap.is_symlink():
        if bootstrap.resolve() != sdk.resolve():
            previous = bootstrap.resolve()
            distributions = (ROOT.parent / "dm-offline/dist").resolve()
            if previous.name != "dart-sdk" or previous.parent.parent != distributions:
                raise RuntimeError("Existing Dart bootstrap link is not a published dm SDK")
            # An older published distribution may have been cleaned up. The
            # replacement provider has already passed prepare_dm verification.
            if previous.exists():
                package = json.loads((previous / "package.json").read_text())
                if (package.get("verification", {}).get("complete") is not True
                        or package.get("dart_revision") != dm_inputs["dart_revision"]):
                    raise RuntimeError("Existing Dart bootstrap provider identity is not verified")
                for name in ("bin/dm", "bin/dart", "sdk.json"):
                    if digest(previous / name) != package["files"].get(name):
                        raise RuntimeError("Existing Dart bootstrap provider was modified: " + name)
            replacement = bootstrap.with_name("dart-sdk.new")
            if replacement.exists() or replacement.is_symlink():
                raise RuntimeError("Unexpected temporary Dart SDK link: " + str(replacement))
            replacement.symlink_to(sdk, target_is_directory=True)
            replacement.replace(bootstrap)
    elif bootstrap.exists():
        raise RuntimeError("Refusing to replace an existing Dart bootstrap SDK")
    else:
        bootstrap.parent.mkdir(parents=True, exist_ok=True)
        bootstrap.symlink_to(sdk, target_is_directory=True)
    # The full SDK development workspace also includes unrelated test/DevTools
    # packages. Build the locked compiler closure without a Pub solve instead.
    prepare_compiler_packages(dart)
    (dart / "build/config/gclient_args.gni").write_text("build_devtools_from_source = false\n")
    dart_version = json.loads((dm / "metadata/upstream.json").read_text())["dart"]["version"]
    (dart / "sdk/version").write_text(dart_version + "\n")
    gn = dm / "tools/gn"
    targets = ("host", "android", "ios", "ios-simulator") if args.target == "all" else (args.target,)
    reports = []
    metadata = ROOT / "build/metadata"
    metadata.mkdir(parents=True, exist_ok=True)
    logs = ROOT / "build/logs"
    logs.mkdir(parents=True, exist_ok=True)
    for target in targets:
        options = ["gn", "--runtime-mode", "release", "--no-rbe", "--no-prebuilt-dart-sdk",
                   "--no-enable-unittests", "--no-build-glfw-shell", "--no-build-embedder-examples",
                   "--disable-desktop-embeddings"]
        if target == "host":
            options += ["--mac-cpu", "arm64"]
        elif target == "android":
            options += ["--target-os", "android", "--android-cpu", "arm64"]
        else:
            options += ["--target-os", "ios"]
            if target == "ios-simulator":
                options += ["--simulator", "--simulator-cpu", "arm64"]
        flags = upstream.to_gn_args(upstream.parse_args(options))
        flags["fm_apple_clang_path"] = flags["mac_host_toolchain_path"] + "/usr/bin"
        # New Dart renamed the old platform-only SDK switch. It is handled
        # separately when defining the host SDK target closure.
        flags.pop("dart_platform_sdk", None)
        flags["flutter_prebuilt_dart_sdk"] = True
        flags["fm_dm_prebuilt_sdk"] = dm_inputs["sdk"]
        flags["fm_dm_frontend_stage_script"] = str(ROOT / "tools/stage_frontend.py")
        dm_target = "macos-arm64" if target == "host" else target + "-arm64"
        flags["fm_dm_gen_snapshot"] = dm_inputs["gen_snapshot"][dm_target]
        flags["fm_dm_runtime_archive"] = dm_inputs["runtime_archives"].get(dm_target, "")
        flags["fm_dm_runtime_supplies_cxx"] = target != "host"
        # The integrated dm Release backends and runtime archives use the
        # upstream uncompressed-pointer ABI; retain that format in the embedder.
        flags["dart_use_compressed_pointers"] = False
        out = engine / "out" / ("fm_" + target.replace("-", "_") + "_release_arm64")
        command = [str(gn.resolve()), "gen", str(out), "--check",
                   "--args=" + " ".join(upstream.to_command_line(flags))]
        log = logs / ("gn-" + target + ".log")
        print("Generating", target, "Release arm64; log:", log.relative_to(ROOT), flush=True)
        with log.open("w") as stream:
            result = subprocess.run(command, cwd=engine, stdout=stream, stderr=subprocess.STDOUT)
        reports.append({"target": target, "exit_code": result.returncode,
                        "out": str(out.relative_to(ROOT)), "log": str(log.relative_to(ROOT)),
                        "gn_args": flags})
        record = "gn-configurations-ios-simulator.json" if simulator else "gn-configurations.json"
        (metadata / record).write_text(json.dumps({
            "input_fingerprint": fingerprint, "inputs": inputs, "versions": {
                str(p.relative_to(flutter)): rev for p, rev in versions.items()},
            "configurations": reports, "compilation_started": False,
        }, indent=2) + "\n")
        if result.returncode:
            print(log.read_text()[-12000:])
            raise SystemExit(result.returncode)
    print("GN generation complete; compilation and SDK packaging remain pending.")


if __name__ == "__main__":
    main()
