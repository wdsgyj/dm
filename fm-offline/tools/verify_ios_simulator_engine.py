"""Build a Release AOT embedder probe offline, optionally run it on an existing simulator."""

import argparse
import datetime
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import time

from import_flutter import ROOT, digest
from dm_inputs import find_sdk

OUT = ROOT / "build/tests/ios-simulator-release"
BUNDLE_ID = "dev.fm.engine.release.simulator.probe"


def run(command):
    with (OUT / "commands.log").open("a") as stream:
        stream.write(json.dumps([str(p) for p in command], ensure_ascii=False) + "\n")
        stream.flush()
        subprocess.run(command, check=True, stdout=stream, stderr=subprocess.STDOUT, timeout=180)


def write_plist(path, value):
    with path.open("wb") as stream:
        plistlib.dump(value, stream)


def build():
    (OUT / "commands.log").write_text("")
    provider = find_sdk(ios_simulator=True)
    sdk = Path(provider["sdk"])
    artifact = ROOT / "build/artifacts/fm_ios_simulator_release_arm64"
    manifest = json.loads((artifact / "manifest.json").read_text())
    if (manifest["target"] != "ios-simulator-arm64-release"
            or manifest["dm_package_sha256"] != provider["package_sha256"]):
        raise RuntimeError("Simulator Engine/dm provider mismatch")
    for name in ("Flutter.framework/Flutter", "flutter_patched_sdk/platform_strong.dill",
                 "flutter_patched_sdk/vm_outline_strong.dill", "gen_snapshot_arm64"):
        if digest(artifact / name) != manifest["files"][name]["sha256"]:
            raise RuntimeError("Simulator Engine input changed: " + name)
    fixture = ROOT / "test/fixtures/ios_simulator_release"
    config = OUT / "package_config.json"
    config.write_text('{"configVersion":2,"packages":[]}\n')
    kernel = OUT / "app.dill"
    run([sdk / "bin/dartaotruntime", sdk / "bin/snapshots/frontend_server_aot.dart.snapshot",
         "--sdk-root=" + str(artifact / "flutter_patched_sdk"), "--platform=platform_strong.dill",
         "--target=flutter", "--target-os=ios", "--aot", "--tfa", "-Ddart.vm.product=true",
         "--packages=" + str(config), "--output-dill=" + str(kernel), fixture / "main.dart"])
    app = OUT / "Probe.app"
    if app.exists():
        shutil.rmtree(app)
    frameworks = app / "Frameworks"
    frameworks.mkdir(parents=True)
    shutil.copytree(artifact / "Flutter.framework", frameworks / "Flutter.framework", symlinks=True)
    aot = frameworks / "App.framework"
    (aot / "flutter_assets").mkdir(parents=True)
    write_plist(aot / "Info.plist", {"CFBundleExecutable": "App", "CFBundleIdentifier": "io.flutter.flutter.app",
        "CFBundleName": "App", "CFBundlePackageType": "FMWK", "CFBundleVersion": "1.0",
        "CFBundleShortVersionString": "1.0", "MinimumOSVersion": "14.0", "CFBundleSupportedPlatforms": ["iPhoneSimulator"]})
    run([artifact / "gen_snapshot_arm64", "--deterministic", "--snapshot_kind=app-aot-macho-dylib",
         "--macho=" + str(aot / "App"), "--macho-object=" + str(OUT / "app.o"),
         "--macho-min-os-version=14.0", "--macho-platform-simulated",
         "--macho-install-name=@rpath/App.framework/App", kernel])
    write_plist(app / "Info.plist", {"CFBundleExecutable": "Probe", "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleName": "FM Release Engine Probe", "CFBundlePackageType": "APPL", "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0", "MinimumOSVersion": "14.0", "UIDeviceFamily": [1, 2],
        "CFBundleSupportedPlatforms": ["iPhoneSimulator"], "LSRequiresIPhoneOS": True,
        "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False, "UISceneConfigurations": {}},
        "UILaunchScreen": {}, "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait"]})
    apple_sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
    run(["xcrun", "--sdk", "iphonesimulator", "clang", "-target", "arm64-apple-ios14.0-simulator",
         "-isysroot", apple_sdk, "-fobjc-arc", "-fmodules", "-framework", "UIKit", "-framework", "Foundation",
         "-F" + str(frameworks), "-framework", "Flutter", "-Wl,-rpath,@executable_path/Frameworks",
         "-fmodules-cache-path=" + str(OUT / "modules"), "-I" + str(sdk / "include"),
         "-Wl,-exported_symbol,_FMCheckDartDL", fixture / "main.m", fixture / "check_dl.c",
         sdk / "include/dart_api_dl.c", "-o", app / "Probe"])
    headers = {}
    for binary in (app / "Probe", aot / "App", frameworks / "Flutter.framework/Flutter"):
        header = subprocess.check_output(["xcrun", "vtool", "-show-build", str(binary)], text=True)
        if "platform IOSSIMULATOR\n" not in header:
            raise RuntimeError("Probe contains a non-simulator binary: " + str(binary))
        headers[str(binary.relative_to(app))] = header
    for binary in (aot, frameworks / "Flutter.framework", app):
        run(["codesign", "--force", "--sign", "-", "--timestamp=none", binary])
    report = {"engine_build": "passed", "probe_build": "passed", "simulator_execution": "not-run",
              "api_dl": "not-run", "original_dart_dlsym": "not-run",
              "engine_sha256": manifest["sha256"], "dm_package_sha256": provider["package_sha256"],
              "defined_vm_api_counts": manifest["defined_vm_api_counts"], "binary_platforms": headers,
              "app": str(app.relative_to(ROOT)), "complete_flutter_sdk": False}
    (OUT / "result.json").write_text(json.dumps(report, indent=2) + "\n")
    # Keep the signed probe and evidence; discard disposable compiler caches.
    shutil.rmtree(OUT / "modules", ignore_errors=True)
    (OUT / "app.o").unlink(missing_ok=True)


def launch(device):
    report_file = OUT / "result.json"
    report = json.loads(report_file.read_text())
    report.update(device=device, simulator_execution="running")
    report_file.write_text(json.dumps(report, indent=2) + "\n")
    app = ROOT / report["app"]
    log = OUT / "application.log"
    log.write_text("")
    process = None
    started = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    try:
        run(["xcrun", "simctl", "install", device, app])
        with log.open("w") as stream:
            process = subprocess.Popen(["xcrun", "simctl", "launch", "--terminate-running-process", "--console",
                device, BUNDLE_ID], stdout=stream, stderr=subprocess.STDOUT)
            deadline = time.monotonic() + 60
            while time.monotonic() < deadline:
                contents = log.read_text(errors="replace")
                if "FM_SIM_RELEASE_NATIVE_CHANNEL" in contents:
                    # Flutter's Release Dart print callback writes to unified
                    # logging; simctl --console only captures native stdio.
                    unified = subprocess.run(["xcrun", "simctl", "spawn", device, "log", "show",
                        "--style", "compact", "--start", started, "--predicate",
                        'process == "Probe" AND eventMessage CONTAINS "FM_SIM_RELEASE"'],
                        capture_output=True, text=True, check=True, timeout=15)
                    (OUT / "unified.log").write_text(unified.stdout)
                    contents += unified.stdout
                if all(token in contents for token in ("FM_SIM_RELEASE_NATIVE_RUN=1", "version=3.14.2",
                       "assertions=false", "FM_SIM_RELEASE_FRAME", "FM_SIM_RELEASE_NATIVE_CHANNEL", "FM_SIM_RELEASE_CHANNEL_OK",
                       "FM_SIM_RELEASE_DL_POSTED", "FM_SIM_RELEASE_DL_OK")):
                    break
                if process.poll() is not None:
                    raise RuntimeError("Simulator probe exited before passing; see application.log")
                time.sleep(0.5)
            else:
                raise RuntimeError("Simulator Release probe timed out; see application.log")
            run(["xcrun", "simctl", "io", device, "screenshot", OUT / "frame.png"])
            report.update(simulator_execution="passed", api_dl="passed-initialize-isolate-port-message",
                          original_dart_dlsym="not-found")
    except Exception as error:
        report.update(simulator_execution="failed", error=str(error))
        raise
    finally:
        if process is not None:
            subprocess.run(["xcrun", "simctl", "terminate", device, BUNDLE_ID], capture_output=True)
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.terminate()
                process.wait(timeout=10)
        subprocess.run(["xcrun", "simctl", "uninstall", device, BUNDLE_ID], capture_output=True)
        report_file.write_text(json.dumps(report, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--build-only", action="store_true")
    group.add_argument("--device", help="UDID of an already booted arm64 iOS simulator")
    args = parser.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    if args.build_only:
        build()
    else:
        # Compiler work stays externally offline. CoreSimulator IPC runs on the host.
        subprocess.run(["/usr/bin/sandbox-exec", "-f", str(ROOT / "tools/offline.sb"),
                        sys.executable, "-B", str(Path(__file__).resolve()), "--build-only"], check=True)
        launch(args.device)
    print("Simulator Release Engine probe build passed" if args.build_only else
          "Simulator Release Engine execution passed", flush=True)


if __name__ == "__main__":
    main()
