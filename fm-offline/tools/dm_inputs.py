"""Resolve verified dm build outputs and expose their integrated snapshot tools."""

import json
from pathlib import Path
import shlex

from import_flutter import ROOT, digest

DM_ROOT = ROOT.parent / "dm-offline"
TARGETS = ("macos-arm64", "android-arm64", "ios-arm64")


def read(path):
    return json.loads(path.read_text())


def checked_file(sdk, package, name):
    relative = Path(name)
    if relative.is_absolute() or ".." in relative.parts:
        raise RuntimeError("Invalid dm SDK input: " + name)
    path = sdk / relative
    expected = package["files"].get(name)
    if not isinstance(expected, str) or not path.is_file() or digest(path) != expected:
        raise RuntimeError("dm SDK input checksum mismatch: " + name)
    return expected


def inspect(sdk, *, ios_simulator=False):
    package = read(sdk / "package.json")
    revision = read(DM_ROOT / "required/metadata/upstream.json")["dart"]["commit"]
    if (package.get("dart_revision") != revision
            or package.get("verification", {}).get("complete") is not True):
        raise RuntimeError("dm SDK is not a verified build of the locked Dart revision")
    consumed = {name: checked_file(sdk, package, name) for name in (
        "bin/dm", "bin/dart", "sdk.json", "include/dart_api.h",
        "bin/dartaotruntime", "bin/snapshots/frontend_server_aot.dart.snapshot",
    )}
    if consumed["bin/dm"] != package["dm_sha256"]:
        raise RuntimeError("dm executable identity differs from package metadata")
    metadata = read(sdk / "sdk.json")
    if metadata.get("dart_revision") != revision or metadata.get("layout") != "sdk-directory":
        raise RuntimeError("Unexpected dm SDK layout or revision")
    cxx_abi = metadata.get("bundled_cxx_abi", {})
    patches = read(DM_ROOT / "required/patches/manifest.json")["components"]["dart-runtime"]["patches"]
    config = "build/secondary/third_party/libcxx/config/__config_site"
    expected_config = next(patch["files"][config]["after_sha256"]
                           for patch in reversed(patches) if config in patch["files"])
    if (cxx_abi.get("namespace") != "__fl" or cxx_abi.get("version") != 1
            or cxx_abi.get("config_sha256") != expected_config):
        raise RuntimeError("dm SDK C++ ABI must be libc++ ABI v1 / std::__fl; publish a matching dm SDK first")
    archives = {}
    runtime_targets = ("android-arm64", "ios-arm64")
    if ios_simulator:
        runtime_targets += ("ios-simulator-arm64",)
    for target in runtime_targets:
        runtime = metadata["runtimes"][target]["release"]
        name = runtime["archive"]
        consumed[name] = checked_file(sdk, package, name)
        if consumed[name] != runtime["sha256"]:
            raise RuntimeError("dm runtime identity differs from SDK metadata: " + target)
        archives[target] = str(sdk / name)
    for target in TARGETS:
        platform = target.removesuffix("-arm64")
        command = metadata["native_commands"]["dm_gen_snapshot_" + platform + "_release"]
        if (command["target"] != target or command["runtime_mode"] != "release"
                or command["cli_symbol"] != "dm_gen_snapshot_cli_" + platform + "_release"):
            raise RuntimeError("Incorrect integrated dm snapshot backend: " + target)
    return {"sdk": str(sdk), "dart_revision": revision,
            "package_sha256": digest(sdk / "package.json"),
            "source_lock_sha256": digest(DM_ROOT / "required/sources.lock.json"),
            "consumed_files": consumed, "runtime_archives": archives, "bundled_cxx_abi": cxx_abi}


def find_sdk(*, ios_simulator=False):
    failures = []
    distributions = DM_ROOT / "dist"
    if distributions.is_dir():
        for directory in sorted(distributions.iterdir(), reverse=True):
            sdk = directory / "dart-sdk"
            if not (sdk / "package.json").is_file():
                continue
            try:
                return inspect(sdk.resolve(), ios_simulator=ios_simulator)
            except (RuntimeError, OSError, ValueError, KeyError) as error:
                failures.append(directory.name + ": " + str(error))
    detail = "; ".join(failures) if failures else "no published SDK package found"
    raise RuntimeError("No usable prebuilt dm SDK under dm-offline/dist: " + detail
                       + ". FM does not build dm automatically.")


def prepare(*, ios_simulator=False):
    found = find_sdk(ios_simulator=ios_simulator)
    found["provider_policy"] = "verified-prebuilt-dm-offline-dist-only; never rebuild dm"
    wrappers = ROOT / "build/resources/dm-tools"
    executables = {}
    targets = TARGETS + (("ios-simulator-arm64",) if ios_simulator else ())
    for target in targets:
        path = wrappers / target / "gen_snapshot"
        path.parent.mkdir(parents=True, exist_ok=True)
        command = [str(Path(found["sdk"]) / "bin/dm"), "run", "gen_snapshot",
                   "--target=" + target, "--runtime-mode=release"]
        content = "#!/bin/sh\nexec " + shlex.join(command) + ' "$@"\n'
        if not path.is_file() or path.read_text() != content:
            path.write_text(content)
        path.chmod(0o755)
        executables[target] = str(path)
    found["gen_snapshot"] = executables
    found["dispatch"] = "dm run gen_snapshot; native CLI selected before dm host VM startup"
    metadata = ROOT / "build/metadata"
    metadata.mkdir(parents=True, exist_ok=True)
    record = "dm-inputs-ios-simulator.json" if ios_simulator else "dm-inputs.json"
    (metadata / record).write_text(json.dumps(found, indent=2) + "\n")
    return found
