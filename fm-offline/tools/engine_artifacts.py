"""Check and retain mobile Engine outputs, then discard their object caches."""

import hashlib
import json
import plistlib
import shutil
import subprocess
import zipfile

from import_flutter import ROOT, digest


LABELS = {
    "android": "//flutter/shell/platform/android:flutter_shell_native",
    "ios": "//flutter/shell/platform/darwin/ios:create_flutter_framework_dylib",
}
LABELS["ios-simulator"] = LABELS["ios"]


def stream_digest(stream):
    checksum = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        checksum.update(block)
    return checksum.hexdigest()


def verify_exports(target, binary, tools):
    """Inspect the dynamic boundary, independently of internal VM definitions."""
    if target.startswith("ios"):
        output = subprocess.check_output(["xcrun", "nm", "-gUj", str(binary)], text=True)
        names = set(output.splitlines())
        prefix = "_Dart_"
        required = {"_OBJC_CLASS_$_FlutterEngine", "_OBJC_CLASS_$_FlutterViewController"}
    else:
        output = subprocess.check_output(
            [str(tools / "llvm-nm"), "--dynamic", "--defined-only", "--just-symbol-name", str(binary)],
            text=True)
        names = set(output.splitlines())
        prefix = "Dart_"
        required = {"JNI_OnLoad"}
    exposed = sorted(name for name in names if name.startswith(prefix))
    if exposed:
        raise RuntimeError("Engine exposes private Dart API symbols: " + str(exposed))
    if not required <= names:
        raise RuntimeError("Missing public Engine exports: " + str(sorted(required - names)))
    return {"dart_api_exports": exposed, "required_public_exports": sorted(required)}


def collect(target, out, provider):
    engine = ROOT / "build/workspace/flutter/engine/src"
    if out.is_symlink() or out.parent != engine / "out":
        raise RuntimeError("Unexpected Engine output path")
    tools = engine / "flutter/buildtools/mac-arm64/clang/bin"
    binary = out / ("libflutter.so" if target == "android" else "libFlutter.dylib")
    identity = digest(binary)
    exports = verify_exports(target, binary, tools)
    symbols = subprocess.check_output(
        [str(tools / "llvm-nm"), "--defined-only", "--format=posix", str(binary)], text=True
    ).splitlines()
    names = [line.split()[0] for line in symbols if line.split()]
    counts = {name: names.count(("_" if target.startswith("ios") else "") + name)
              for name in ("Dart_Initialize", "Dart_Cleanup", "Dart_CreateIsolateGroup")}
    if any(count != 1 for count in counts.values()):
        raise RuntimeError("Unexpected VM API definition counts: " + str(counts))
    gn = (ROOT.parent / "dm-offline/required/tools/gn").resolve()
    deps = subprocess.check_output(
        [str(gn), "desc", str(out), LABELS[target], "deps", "--all"], cwd=engine, text=True
    ).splitlines()
    forbidden = [line for line in deps if "(//build/toolchain/mac:clang_" not in line
                 and any(token in line for token in (
                     "/dart/runtime/vm:", "/dart/runtime/lib:", "/dart/runtime:libdart",
                     "/libcxx:libcxx", "/libcxxabi:libcxxabi"))]
    if forbidden:
        raise RuntimeError("Duplicate target VM/C++ implementation dependencies: " + str(forbidden))
    libs = subprocess.check_output(
        [str(gn), "desc", str(out), LABELS[target], "libs"], cwd=engine, text=True
    ).splitlines()
    if provider["runtime_archives"][target + "-arm64"] not in [line.strip() for line in libs]:
        raise RuntimeError("Published dm runtime is missing from Engine link inputs")
    version = subprocess.run([str(out / "gen_snapshot_arm64"), "--version"],
                             capture_output=True, text=True, check=True)
    if target == "android":
        header = subprocess.check_output(
            [str(tools / "llvm-readelf"), "--file-header", str(binary)], text=True)
        if "AArch64" not in header or "ELF64" not in header:
            raise RuntimeError("Engine is not an Android arm64 ELF64 library")
        for name in ("flutter.jar", "flutter_embedding_release.jar", "arm64_v8a_release.jar"):
            with zipfile.ZipFile(out / name) as package:
                if package.testzip() is not None:
                    raise RuntimeError("Corrupt Android JAR: " + name)
                if name != "arm64_v8a_release.jar":
                    package.getinfo("io/flutter/embedding/engine/FlutterEngine.class")
                if name != "flutter_embedding_release.jar":
                    with package.open("lib/arm64-v8a/libflutter.so") as stream:
                        if stream_digest(stream) != identity:
                            raise RuntimeError("JAR contains a different Engine: " + name)
    else:
        simulator = target == "ios-simulator"
        with (out / "Flutter.xcframework/Info.plist").open("rb") as stream:
            libraries = plistlib.load(stream)["AvailableLibraries"]
        if (len(libraries) != 1 or libraries[0]["SupportedPlatform"] != "ios"
                or libraries[0]["SupportedArchitectures"] != ["arm64"]
                or libraries[0].get("SupportedPlatformVariant") != ("simulator" if simulator else None)
                or libraries[0]["LibraryIdentifier"] != ("ios-arm64-simulator" if simulator else "ios-arm64")):
            raise RuntimeError("XCFramework platform/architecture mismatch: " + target)
        for name in ("Flutter.framework/Flutter", "Flutter.xcframework/" + libraries[0]["LibraryIdentifier"] + "/Flutter.framework/Flutter"):
            if digest(out / name) != identity:
                raise RuntimeError("Framework contains a different Engine: " + name)
        with (out / "Flutter.framework/Info.plist").open("rb") as stream:
            if plistlib.load(stream)["BuildMode"] != "release":
                raise RuntimeError("Framework is not Release")
        build = subprocess.check_output(
            ["xcrun", "vtool", "-show-build", str(binary)], text=True)
        expected = "IOSSIMULATOR" if simulator else "IOS"
        if "platform " + expected + "\n" not in build:
            raise RuntimeError("Engine Mach-O platform mismatch: " + target)
    artifacts = ROOT / "build/artifacts"
    artifacts.mkdir(parents=True, exist_ok=True)
    staged = artifacts / (out.name + ".new")
    destination = artifacts / out.name
    if staged.exists() or staged.is_symlink() or destination.is_symlink():
        raise RuntimeError("Unexpected artifact staging path; inspect before replacing")
    staged.mkdir()
    selected = [binary.name, "args.gn", "gen_snapshot_arm64", "universal",
                "flutter_patched_sdk", "gen/flutter/lib/snapshot"]
    selected += (["lib.stripped", "icudtl.dat", "zip_archives"]
                 if target == "android" else ["Flutter.framework", "Flutter.xcframework", "shaders", "LICENSE"])
    if target == "android":
        selected += [p.name for p in out.iterdir() if p.suffix in {".jar", ".pom", ".xml"}]
    for name in selected:
        source = out / name
        if source.exists():
            to = staged / name
            to.parent.mkdir(parents=True, exist_ok=True)
            if source.is_dir():
                shutil.copytree(source, to, symlinks=True)
            else:
                shutil.copy2(source, to)
    if digest(staged / binary.name) != identity:
        raise RuntimeError("Staged Engine binary checksum mismatch")
    report = {
        "target": target + "-arm64-release", "sha256": identity,
        "binary": str((destination / binary.name).relative_to(ROOT.parent)),
        "size": binary.stat().st_size, "link_exit_code": 0,
        "dm_sdk": provider["sdk"], "dm_package_sha256": provider["package_sha256"],
        "defined_vm_api_counts": counts, "source_vm_or_cxx_implementation_dependencies": forbidden,
        "dynamic_exports": exports,
        "libs": [line.strip() for line in libs],
        "gen_snapshot_version": (version.stdout + version.stderr).strip(),
        "limits": "Engine link, symbol and artifact checks only; frontend, full Flutter SDK and device lifecycle remain pending.",
        "files": {str(p.relative_to(staged)): {"bytes": p.stat().st_size, "sha256": digest(p)}
                  for p in staged.rglob("*") if p.is_file() and not p.is_symlink()},
    }
    (staged / "manifest.json").write_text(json.dumps(report, indent=2) + "\n")
    if destination.exists():
        shutil.rmtree(destination)
    staged.replace(destination)
    # This is a completed artifact build, not an incremental cache. Keep the
    # source/tool workspace for subsequent SDK work, and recover object space.
    shutil.rmtree(out)
    evidence = ROOT / "build/metadata/engine-final-abi.json"
    records = json.loads(evidence.read_text()) if evidence.exists() else []
    record = {key: value for key, value in report.items() if key != "files"}
    records = [r for r in records if r["target"] != report["target"]] + [record]
    evidence.write_text(json.dumps(records, indent=2) + "\n")
    print("Verified Engine artifacts:", destination.relative_to(ROOT),
          "; removed completed object cache", flush=True)
    return report
