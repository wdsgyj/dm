#!/usr/bin/env python3
"""Assemble a local release SDK candidate; acceptance determines usability."""

from datetime import datetime, timezone
import json
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
from urllib.parse import unquote, urlparse
import zipfile
import tarfile

from import_flutter import ROOT, digest
from dm_inputs import find_sdk
from gradle_distribution import stage_sdk

SDK = ROOT / "build/sdk/flutter"
FLUTTER = ROOT / "build/workspace/flutter"
HOST_LABELS = ["flutter/impeller/compiler:impellerc", "flutter/tools/font_subset:_font-subset",
               "flutter/sky/packages/sky_engine"]


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2) + "\n")


def copy(source, destination):
    """Use APFS clones, never mutable hard links into verified input trees."""
    destination.parent.mkdir(parents=True, exist_ok=True)
    if source.is_dir():
        if destination.exists():
            shutil.rmtree(destination)
        subprocess.run(["/bin/cp", "-cR", str(source), str(destination)], check=True)
    else:
        subprocess.run(["/bin/cp", "-c", str(source), str(destination)], check=True)


def assemble():
    provider = find_sdk(ios_simulator=True)
    tool_dir = ROOT / "build/tests/flutter-tools"
    result = json.loads((tool_dir / "result.json").read_text())
    if (result["status"] != "passed" or result["dm_package_sha256"] != provider["package_sha256"]
            or result["patch_manifest_sha256"] != digest(ROOT / "required/patches/manifest.json")
            or result["package_config_sha256"] != digest(tool_dir / "package_config.json")):
        raise RuntimeError("Flutter Tools verification is stale; run ./build.sh tools")
    SDK.mkdir(parents=True, exist_ok=True)
    marker = SDK / "fm-sdk.json"
    if marker.exists():
        previous = json.loads(marker.read_text())
        if previous["dm_package_sha256"] != provider["package_sha256"]:
            raise RuntimeError("Provider changed; remove the SDK candidate before assembling")
    for name in (".git", "bin", "packages", "dev", "examples", "LICENSE", "AUTHORS", "README.md",
                 "pubspec.yaml", "pubspec.lock", "analysis_options.yaml"):
        source = FLUTTER / name
        if name == "bin":
            # Do not inherit download attempts or stamps from the source probe.
            for item in source.iterdir():
                if item.name != "cache":
                    copy(item, SDK / name / item.name)
        else:
            copy(source, SDK / name)
    cache = SDK / "bin/cache"
    cache.mkdir(parents=True, exist_ok=True)
    dm_sdk = cache / "dart-sdk"
    if not dm_sdk.exists():
        copy(Path(provider["sdk"]), dm_sdk)
    # Preserve all published dm files; verify that copying has not changed the VM.
    for name, expected in provider["consumed_files"].items():
        if digest(dm_sdk / name) != expected:
            raise RuntimeError("SDK provider copy mismatch: " + name)
    # Public dm entrypoints share Flutter's single embedded SDK. Keep the
    # published dm wrappers intact and use paths relative to this SDK root.
    for tool in ("dm", "dmr"):
        wrapper = SDK / "bin" / tool
        wrapper.write_text('#!/bin/sh\nset -eu\n'
                           'FM_BIN_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)\n'
                           'exec "$FM_BIN_DIR/cache/dart-sdk/bin/' + tool + '" "$@"\n')
        wrapper.chmod(0o755)

    revision = subprocess.check_output(["git", "-C", str(FLUTTER), "rev-parse", "HEAD"], text=True).strip()
    revision_date = subprocess.check_output(
        ["git", "-C", str(FLUTTER), "show", "-s", "--format=%cI", "HEAD"], text=True).strip()
    manifests = {}
    for target in ("android", "ios", "ios-simulator"):
        artifact = ROOT / "build/artifacts" / ("fm_" + target.replace("-", "_") + "_release_arm64")
        manifest = json.loads((artifact / "manifest.json").read_text())
        if manifest["dm_package_sha256"] != provider["package_sha256"]:
            raise RuntimeError("Engine/provider mismatch: " + target)
        for name, spec in manifest["files"].items():
            if digest(artifact / name) != spec["sha256"]:
                raise RuntimeError("Engine artifact checksum mismatch: " + name)
        manifests[target] = manifest
    # This is the version embedded in the locally built Maven artifacts.
    engine_version = revision
    (SDK / "bin/internal/bootstrap.sh").write_text(
        "# Local FM Engine; never select official Engine/Dart artifacts.\n"
        "export FLUTTER_PREBUILT_ENGINE_VERSION=" + engine_version + "\n"
        "export DM_OFFLINE=1\n"
        'export PUB_CACHE="${PUB_CACHE:-$FLUTTER_ROOT/bin/cache/fm-pub-cache}"\n'
        'export GRADLE_USER_HOME="${GRADLE_USER_HOME:-$FLUTTER_ROOT/bin/cache/fm-gradle-home}"\n')
    (cache / "engine.stamp").write_text(engine_version + "\n")
    (cache / "engine.realm").write_text("\n")
    # Describe the actual retained Engine build, not this packaging invocation.
    now = datetime.fromtimestamp(max(
        (ROOT / "build/artifacts/fm_android_release_arm64/libflutter.so").stat().st_mtime,
        (ROOT / "build/artifacts/fm_ios_release_arm64/libFlutter.dylib").stat().st_mtime,
    ), timezone.utc)
    write_json(cache / "engine_stamp.json", {
        "build_date": now.isoformat(), "build_time_ms": int(now.timestamp() * 1000),
        "git_revision": revision, "git_revision_date": revision_date,
        "content_hash": json.loads((ROOT / "build/metadata/engine-build-android.json").read_text())["configuration_fingerprint"][:40],
        "fm_engines": {t: m["sha256"] for t, m in manifests.items()},
        "fm_dm_package_sha256": provider["package_sha256"],
    })
    (cache / "engine_stamp.stamp").write_text(engine_version + "\n")
    (cache / "flutter.version.json").unlink(missing_ok=True)
    (cache / "engine-dart-sdk.stamp").write_text(engine_version + "\n")
    copy(tool_dir / "flutter_tools.dill", cache / "flutter_tools.snapshot")
    (cache / "flutter_tools.stamp").write_text(revision + ":\n")
    tools_package = SDK / "packages/flutter_tools"
    # The unmodified launcher compares these timestamps before running pub.
    if not (tools_package / "pubspec.lock").exists():
        copy(FLUTTER / "pubspec.lock", tools_package / "pubspec.lock")
    os.utime(tools_package / "pubspec.lock", None)
    packages = json.loads((tool_dir / "package_config.json").read_text())
    config = tools_package / ".dart_tool/package_config.json"
    for package in packages["packages"]:
        source = Path(unquote(urlparse(package["rootUri"]).path))
        if source.is_relative_to(FLUTTER / "packages"):
            destination = SDK / source.relative_to(FLUTTER)
        else:
            destination = SDK / "bin/cache/fm-packages" / package["name"]
            copy(source, destination)
        package["rootUri"] = Path(os.path.relpath(destination, config.parent)).as_posix() + "/"
    write_json(config, packages)

    from app_pub import stage as stage_app_pub
    stage_app_pub(SDK, copy)

    engine_cache = cache / "artifacts/engine"
    for target, dirname in (("android", "android-arm64-release"), ("ios", "ios-release")):
        artifact = ROOT / "build/artifacts" / ("fm_" + target + "_release_arm64")
        destination = engine_cache / dirname
        destination.mkdir(parents=True, exist_ok=True)
        if target == "android":
            copy(artifact / "flutter.jar", destination / "flutter.jar")
            copy(artifact / "icudtl.dat", destination / "icudtl.dat")
            (destination / "darwin-x64").mkdir(exist_ok=True)
            wrapper = destination / "darwin-x64/gen_snapshot"
            relative = "../../../../dart-sdk/bin/dm"
        else:
            xcframework = destination / "Flutter.xcframework"
            if xcframework.exists():
                shutil.rmtree(xcframework)
            simulator = ROOT / "build/artifacts/fm_ios_simulator_release_arm64/Flutter.framework"
            subprocess.run(["xcrun", "xcodebuild", "-create-xcframework",
                            "-framework", str(artifact / "Flutter.framework"),
                            "-framework", str(simulator), "-output", str(xcframework)], check=True)
            import plistlib
            with (xcframework / "Info.plist").open("rb") as stream:
                libraries = plistlib.load(stream)["AvailableLibraries"]
            if {x["LibraryIdentifier"] for x in libraries} != {"ios-arm64", "ios-arm64-simulator"}:
                raise RuntimeError("Unexpected iOS XCFramework slices")
            for key, variant in (("ios", "ios-arm64"), ("ios-simulator", "ios-arm64-simulator")):
                if digest(xcframework / variant / "Flutter.framework/Flutter") != manifests[key]["sha256"]:
                    raise RuntimeError("Packaged iOS Engine identity mismatch: " + key)
            copy(artifact / "LICENSE", destination / "LICENSE")
            wrapper = destination / "gen_snapshot_arm64"
            relative = "../../../dart-sdk/bin/dm"
        wrapper.write_text('#!/bin/sh\nset -eu\nFM_TOOL_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)\n'
                           'exec "$FM_TOOL_DIR/' + relative + '" run gen_snapshot --target=' + target
                           + '-arm64 --runtime-mode=release "$@"\n')
        wrapper.chmod(0o755)
    # Only Product platform is published. No placeholder Debug/Profile artifacts.
    copy(ROOT / "build/artifacts/fm_android_release_arm64/flutter_patched_sdk",
         engine_cache / "common/flutter_patched_sdk_product")
    copy(FLUTTER / "engine/src/flutter/lib/gpu", cache / "pkg/flutter_gpu")
    # Sign only the supported mobile cache groups, after checking real payloads.
    mobile_cache_files = {
        "android-sdk": ["android-arm64-release/darwin-x64/gen_snapshot"],
        "android-internal-build-artifacts": ["android-arm64-release/flutter.jar",
                                             "android-arm64-release/icudtl.dat"],
        "ios-sdk": ["ios-release/gen_snapshot_arm64", "ios-release/LICENSE",
                    "ios-release/Flutter.xcframework/ios-arm64-simulator/Flutter.framework/Flutter",
                    "ios-release/Flutter.xcframework/ios-arm64/Flutter.framework/Flutter"],
    }
    for group, names in mobile_cache_files.items():
        stamp = cache / (group + ".stamp")
        stamp.unlink(missing_ok=True)
        for name in names:
            payload = engine_cache / name
            if not payload.is_file() or payload.stat().st_size == 0:
                raise RuntimeError("Missing supported FM cache payload: " + name)
        stamp.write_text(engine_version + "\n")
    support = ROOT / "build/resources/support"
    for archive in support.iterdir():
        if archive.name.endswith(".json"):
            continue
        spec = json.loads(archive.with_name(archive.name + ".json").read_text())
        if digest(archive) != spec["SHA256"]:
            raise RuntimeError("Support artifact checksum mismatch: " + archive.name)
        name = archive.name.removesuffix(".zip").removesuffix(".tgz")
        destination = cache / "artifacts" / name
        destination.mkdir(parents=True, exist_ok=True)
        if archive.suffix == ".zip":
            with zipfile.ZipFile(archive) as package:
                package.extractall(destination)
                for item in package.infolist():
                    mode = item.external_attr >> 16
                    if mode & 0o111:
                        (destination / item.filename).chmod(mode & 0o777)
        else:
            with tarfile.open(archive) as package:
                package.extractall(destination, filter="data")
            for extra in ("gradle/wrapper/gradle-wrapper.properties", "NOTICE"):
                (destination / extra).unlink(missing_ok=True)
        (cache / (name + ".stamp")).write_text(spec["Version"] + "\n")
    gradle = stage_sdk(SDK)
    from android_maven import stage_sdk as stage_android_maven
    android_maven = stage_android_maven(SDK, copy)
    report = {"status": "assembled-candidate; acceptance-pending", "flutter_revision": revision,
              "dm_package_sha256": provider["package_sha256"], "targets": ["android-arm64-release", "ios-arm64-release", "ios-simulator-arm64-release"],
              "engine_sha256": {t: m["sha256"] for t, m in manifests.items()},
              "packaging_source_semantics_modified": False, "complete": False,
              "patch_manifest_sha256": digest(ROOT / "required/patches/manifest.json"),
              "flutter_tools_kernel_sha256": digest(cache / "flutter_tools.snapshot"),
              "gradle_version": gradle["lock"]["version"],
              "android_maven_sha256": android_maven["lock"]["sha256"],
              "gradle_distribution_sha256": gradle["lock"]["sha256"]}
    write_json(marker, report)
    print("SDK candidate assembled:", SDK, flush=True)
    return provider


def build_host(provider):
    engine = FLUTTER / "engine/src"
    out = engine / "out/fm_host_release_arm64"
    retained = ROOT / "build/artifacts/fm_host_tools_arm64"
    native_manifest = retained / "manifest.json"
    # Framework/Tools-only backports do not invalidate retained native objects.
    # Keep all native-affecting patches in the identity, in their original order.
    native_patches = json.loads((ROOT / "required/patches/manifest.json").read_text())
    native_patches["patches"] = [entry for entry in native_patches["patches"]
                                  if entry.get("native_rebuild_required", True)]
    native_patch_digest = hashlib.sha256(
        (json.dumps(native_patches, indent=2) + "\n").encode()).hexdigest()
    native_sources = json.loads((ROOT / "required/sources.lock.json").read_text())
    native_sources["sources"] = [entry for entry in native_sources["sources"]
                                 if entry.get("native_rebuild_required", True)]
    native_source_digest = hashlib.sha256((json.dumps(native_sources, indent=2) + "\n").encode()).hexdigest()
    fingerprint = hashlib.sha256(json.dumps({
        "dm_package": provider["package_sha256"],
        "sources.lock.json": native_source_digest,
        "tools.lock.json": digest(ROOT / "required/tools.lock.json"),
        "patches/manifest.json": native_patch_digest,
        "dm_sources": provider["source_lock_sha256"],
    }, sort_keys=True).encode()).hexdigest()
    if native_manifest.exists():
        native = json.loads(native_manifest.read_text())
        if native["fingerprint"] != fingerprint:
            raise RuntimeError("Host tool inputs changed; inspect/remove retained host artifacts")
        for name, checksum in native["files"].items():
            if digest(retained / name) != checksum:
                raise RuntimeError("Retained host artifact checksum mismatch: " + name)
    else:
        if not (out / "build.ninja").is_file():
            subprocess.run(["python3", "-B", str(ROOT / "tools/generate.py"), "--target", "host"], check=True)
        # Original Engine actions expect their package map at the Engine root.
        copy(engine / "flutter/third_party/dart/.dart_tool/package_config.json",
             engine / "flutter/.dart_tool/package_config.json")
        log = ROOT / "build/logs/sdk-host.log"
        with log.open("w") as stream:
            subprocess.run(["ninja", "-C", str(out), "-j", "8", *HOST_LABELS],
                           stdout=stream, stderr=subprocess.STDOUT, check=True)
        subprocess.run([str(out / "impellerc"), "--help"], stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, check=True)
        probe = ROOT / "build/tests/host-tools"
        probe.mkdir(parents=True, exist_ok=True)
        font = SDK / "bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf"
        subset = probe / "subset.otf"
        with (probe / "font-subset.log").open("w") as stream:
            subprocess.run([str(out / "font-subset"), str(subset), str(font)], input="0xe88a\n",
                           text=True, stdout=stream, stderr=subprocess.STDOUT, check=True)
        if not 0 < subset.stat().st_size < font.stat().st_size:
            raise RuntimeError("Font subset probe did not produce a smaller font")
        shader = FLUTTER / "packages/flutter/lib/src/material/shaders/ink_sparkle.frag"
        for platform, flags in {"android": ["--sksl", "--runtime-stage-gles", "--runtime-stage-gles3", "--runtime-stage-vulkan"],
                                "ios": ["--runtime-stage-metal"]}.items():
            output = probe / (platform + ".iplr")
            with (probe / (platform + "-shader.log")).open("w") as stream:
                subprocess.run([str(out / "impellerc"), *flags, "--iplr", "--sl=" + str(output),
                                "--spirv=" + str(output) + ".spirv", "--input=" + str(shader),
                                "--input-type=frag", "--include=" + str(shader.parent),
                                "--include=" + str(out / "shader_lib")],
                               stdout=stream, stderr=subprocess.STDOUT, check=True)
            if output.stat().st_size == 0:
                raise RuntimeError("Shader probe produced an empty runtime stage")
        for name in ("impellerc", "font-subset", "shader_lib"):
            copy(out / name, retained / name)
        copy(out / "gen/dart-pkg/sky_engine", retained / "sky_engine")
        write_json(native_manifest, {"fingerprint": fingerprint, "files": {
            str(path.relative_to(retained)): digest(path)
            for path in retained.rglob("*") if path.is_file()}, "labels": HOST_LABELS,
            "dm_package_sha256": provider["package_sha256"], "native_only": True,
            "probes": ["MaterialIcons-one-codepoint-subset", "ink_sparkle-android-runtime-stage", "ink_sparkle-ios-runtime-stage"]})
        # The failed Dart compile has a separate log/source tree. Native tools
        # have completed and passed executable probes, so discard their objects.
        if out.is_symlink() or out.parent != engine / "out":
            raise RuntimeError("Unexpected host output directory")
        shutil.rmtree(out)
        print("Retained host tools; removed completed host object cache.", flush=True)
    host = SDK / "bin/cache/artifacts/engine/darwin-x64"
    for name in ("impellerc", "font-subset", "shader_lib"):
        copy(retained / name, host / name)
    copy(retained / "sky_engine", SDK / "bin/cache/pkg/sky_engine")
    # Universal SDK package/common/host directories are now present. This does
    # not assert support for any missing target or build mode.
    (SDK / "bin/cache/flutter_sdk.stamp").write_text(
        (SDK / "bin/cache/engine.stamp").read_text())
    # Icon use analysis is now performed by the dm frontend, not a second
    # Kernel reader snapshot. Remove any stale copy from an older candidate.
    (host / "const_finder.dart.snapshot").unlink(missing_ok=True)
    (SDK / "bin/cache/font-subset.stamp").unlink(missing_ok=True)
    # Run after native host tools/fonts exist; `tools` must work before `sdk`
    # on a clean tree and therefore only runs the unit regressions.
    subprocess.run([sys.executable, "-B", str(ROOT / "tools/verify_tools_compatibility.py"),
                    "--record-use"], check=True)
    write_json(ROOT / "build/metadata/sdk-host.json", {
        "native_tools": {name: digest(host / name) for name in ("impellerc", "font-subset")},
        "sky_engine": True, "icon_analysis": "dm-frontend-record_use",
        "patch_manifest_sha256": digest(ROOT / "required/patches/manifest.json"),
        "icon_analysis_test_report": "build/tests/flutter-tools/record-use-integration-result.json",
        "dm_package_sha256": provider["package_sha256"],
    })
    (SDK / "bin/cache/font-subset.stamp").write_text(
        (SDK / "bin/cache/engine.stamp").read_text())
    print("Host Release build tools and sky_engine staged.", flush=True)


def main():
    provider = assemble()
    build_host(provider)


if __name__ == "__main__":
    main()
