"""Build the standard Flutter iOS simulator Release application offline."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import struct
import subprocess
import hashlib

from import_flutter import ROOT, digest
from package_sdk import SDK, copy, write_json

OUTPUT = ROOT / "build/tests/ios-simulator-end-to-end"
APP = OUTPUT / "fm_ios_acceptance"


def environment():
    env = dict(os.environ)
    for key in tuple(env):
        if key.lower() in {"http_proxy", "https_proxy", "all_proxy", "no_proxy"}:
            del env[key]
    for key in ("PUB_HOSTED_URL", "FLUTTER_STORAGE_BASE_URL", "FLUTTER_TOOL_ARGS", "FLUTTER_ENGINE",
                "FLUTTER_REALM", "FLUTTER_PREBUILT_ENGINE_VERSION"):
        env.pop(key, None)
    env.update(CI="true", DM_OFFLINE="1", FLUTTER_SUPPRESS_ANALYTICS="true", DART_SUPPRESS_ANALYTICS="true",
               PUB_CACHE=str(OUTPUT / "pub-cache"), XDG_CONFIG_HOME=str(OUTPUT / "config"),
               CLANG_MODULE_CACHE_PATH=str(OUTPUT / "clang-modules"),
               SWIFTPM_MODULECACHE_OVERRIDE=str(OUTPUT / "swiftpm-modules"))
    return env


def command(name, arguments, cwd, env, probes, timeout=900):
    log = OUTPUT / (name + ".log")
    record = {"name": name, "command": [str(p) for p in arguments], "cwd": str(cwd),
              "log": str(log.relative_to(ROOT)), "status": "running"}
    probes.append(record)
    print("iOS simulator acceptance:", name, flush=True)
    with log.open("w") as stream:
        process = subprocess.Popen(arguments, cwd=cwd, env=env, stdout=stream,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        try:
            code = process.wait(timeout=timeout)
            record.update(exit_code=code, status="passed" if code == 0 else "failed")
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
            record.update(exit_code=None, status="timeout")
    if record["status"] != "passed":
        print(log.read_text(errors="replace")[-12000:], flush=True)
        raise RuntimeError("iOS simulator acceptance failed: " + name)


def code_identity(path):
    """Hash all Mach-O sections; code signing may change the link-edit signature."""
    data = path.read_bytes()
    if struct.unpack_from("<I", data)[0] != 0xFEEDFACF:
        raise RuntimeError("Expected a thin arm64 Mach-O: " + str(path))
    if struct.unpack_from("<I", data, 4)[0] != 0x100000C:
        raise RuntimeError("Expected arm64 Mach-O CPU: " + str(path))
    count = struct.unpack_from("<I", data, 16)[0]
    cursor = 32
    sections = {}
    for _ in range(count):
        cmd, size = struct.unpack_from("<II", data, cursor)
        if cmd == 0x19:  # LC_SEGMENT_64
            section_count = struct.unpack_from("<I", data, cursor + 64)[0]
            for i in range(section_count):
                pos = cursor + 72 + 80 * i
                section = data[pos:pos+16].rstrip(b"\0").decode()
                segment = data[pos+16:pos+32].rstrip(b"\0").decode()
                length, offset = struct.unpack_from("<QI", data, pos + 40)
                flags = struct.unpack_from("<I", data, pos + 64)[0] & 0xFF
                if flags in (1, 0xC, 0x12):  # zero-fill sections have no file bytes
                    continue
                if offset + length > len(data):
                    raise RuntimeError("Truncated Mach-O section")
                sections[segment + "," + section] = hashlib.sha256(data[offset:offset+length]).hexdigest()
        cursor += size
    if "__TEXT,__text" not in sections:
        raise RuntimeError("Mach-O contains no executable text")
    return sections


def verify_bundle(bundle=None):
    if bundle is None:
        bundle = APP / "build/ios/iphonesimulator/Runner.app"
    frameworks = bundle / "Frameworks"
    original = ROOT / "build/artifacts/fm_ios_simulator_release_arm64"
    manifest = json.loads((original / "manifest.json").read_text())
    engine = frameworks / "Flutter.framework/Flutter"
    if code_identity(engine) != code_identity(original / "libFlutter.dylib"):
        raise RuntimeError("Packaged Engine code differs from the verified dm Engine")
    headers = {}
    for name in ("Runner", "Frameworks/App.framework/App", "Frameworks/Flutter.framework/Flutter"):
        path = bundle / name
        archs = subprocess.check_output(["xcrun", "lipo", "-archs", str(path)], text=True).strip()
        header = subprocess.check_output(["xcrun", "vtool", "-show-build", str(path)], text=True)
        if archs != "arm64" or "platform IOSSIMULATOR\n" not in header:
            raise RuntimeError("Wrong application binary platform/architecture: " + name)
        headers[name] = {"sha256": digest(path), "archs": archs, "header": header}
    with (bundle / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if (frameworks / "App.framework/flutter_assets/kernel_blob.bin").exists():
        raise RuntimeError("Release bundle unexpectedly contains a JIT kernel blob")
    subprocess.run(["codesign", "--verify", "--deep", str(bundle)], check=True, capture_output=True)
    return {"bundle": str(bundle.relative_to(ROOT)), "bundle_id": info["CFBundleIdentifier"],
            "binary_platforms": headers, "engine_section_identity": "matches-verified-simulator-Engine",
            "defined_vm_api_counts": manifest["defined_vm_api_counts"], "engine_sha256": manifest["sha256"],
            "dm_package_sha256": manifest["dm_package_sha256"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cold", action="store_true")
    args = parser.parse_args()
    marker = json.loads((SDK / "fm-sdk.json").read_text())
    if marker["patch_manifest_sha256"] != digest(ROOT / "required/patches/manifest.json"):
        raise RuntimeError("SDK Tools patches are stale; rebuild Tools and assemble SDK")
    OUTPUT.mkdir(parents=True, exist_ok=True)
    env = environment()
    if args.cold:
        for path in (APP, Path(env["PUB_CACHE"]), OUTPUT / "clang-modules", OUTPUT / "swiftpm-modules"):
            if path.is_symlink():
                raise RuntimeError("Unexpected test cache symlink")
            if path.exists():
                shutil.rmtree(path)
    if not Path(env["PUB_CACHE"]).exists():
        copy(SDK / "bin/cache/fm-pub-cache", Path(env["PUB_CACHE"]))
    report = {"complete": False, "status": "running", "probes": [], "cold_cache": args.cold,
              "patch_manifest_sha256": marker["patch_manifest_sha256"], "network": "external-denied",
              "simulator_execution": "pending", "full_sdk_complete": False}
    try:
        command("create", [SDK / "bin/flutter", "create", "--offline", "--no-pub", "--platforms=ios",
                "--project-name=fm_ios_acceptance", APP], ROOT, env, report["probes"])
        command("pub", [SDK / "bin/flutter", "pub", "get", "--offline"], APP, env, report["probes"])
        command("build", [SDK / "bin/flutter", "build", "ios", "--release", "--simulator", "--no-pub"],
                APP, env, report["probes"])
        report.update(verify_bundle(), status="passed", build_complete=True)
    except Exception as error:
        report.update(status="failed", error=str(error))
        raise
    finally:
        write_json(OUTPUT / "result.json", report)
        write_json(ROOT / "build/metadata/ios-simulator-build-acceptance.json", report)
    print("Standard Flutter iOS simulator Release build passed; device execution remains separate.")


if __name__ == "__main__":
    main()
