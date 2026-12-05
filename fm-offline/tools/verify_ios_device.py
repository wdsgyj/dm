"""Run the standard Release Flutter app and exercise its counter through XCTest UI automation."""

import argparse
import datetime
import json
from pathlib import Path
import shutil
import subprocess
import xml.etree.ElementTree as ET

from import_flutter import ROOT, digest
from package_sdk import SDK, copy, write_json
from verify_ios import OUTPUT, APP, environment, command, verify_bundle


def sandbox(arguments):
    return ["/usr/bin/sandbox-exec", "-f", str(ROOT / "tools/offline.sb"), *arguments]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, help="UDID of an already booted arm64 iOS simulator")
    args = parser.parse_args()
    build = json.loads((OUTPUT / "result.json").read_text())
    if (build["status"] != "passed" or not build.get("build_complete")
            or build["patch_manifest_sha256"] != digest(ROOT / "required/patches/manifest.json")):
        raise RuntimeError("Current SDK must pass ./build.sh acceptance --target ios-simulator first")
    verified = verify_bundle()
    env = environment()
    if not Path(env["PUB_CACHE"]).exists():
        copy(SDK / "bin/cache/fm-pub-cache", Path(env["PUB_CACHE"]))
    report = {"complete": False, "status": "running", "device": args.device, "probes": [],
              "network": "external-denied; loopback-and-Unix-IPC-allowed",
              "patch_manifest_sha256": build["patch_manifest_sha256"], **verified}
    result_path = OUTPUT / "device-result.json"
    write_json(result_path, report)
    project = APP / "ios/Runner.xcodeproj/project.pbxproj"
    test = APP / "ios/RunnerTests/RunnerTests.swift"
    scheme = APP / "ios/Runner.xcodeproj/xcshareddata/xcschemes/Runner.xcscheme"
    originals = {}
    started = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    main_hash = digest(APP / "lib/main.dart")
    try:
        command("flutter-run", sandbox([str(SDK / "bin/flutter"), "run", "--release", "--no-pub",
                "--no-resident", "-d", args.device]), APP, env, report["probes"])
        # Change only the generated test target into a UI-test bundle. Runner
        # and the template Dart application retain their standard build path.
        originals = {path: path.read_bytes() for path in (project, test, scheme)}
        data = project.read_text()
        if data.count('productType = "com.apple.product-type.bundle.unit-test";') != 1:
            raise RuntimeError("Unexpected generated RunnerTests target")
        data = data.replace('productType = "com.apple.product-type.bundle.unit-test";',
                            'productType = "com.apple.product-type.bundle.ui-testing";')
        data = data.replace('\t\t\t\tBUNDLE_LOADER = "$(TEST_HOST)";\n', '')
        data = data.replace('TEST_HOST = "$(BUILT_PRODUCTS_DIR)/Runner.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/Runner";',
                            'TEST_TARGET_NAME = Runner;')
        project.write_text(data)
        shutil.copy2(ROOT / "test/fixtures/ios_simulator_end_to_end/RunnerTests.swift", test)
        tree = ET.parse(scheme)
        action = tree.find("TestAction")
        action.set("buildConfiguration", "Release")
        action.attrib.pop("customLLDBInitFile", None)
        for reference in action.findall("Testables/TestableReference"):
            reference.set("parallelizable", "NO")
        tree.write(scheme, encoding="UTF-8", xml_declaration=True)
        xcresult = OUTPUT / "ui-tests.xcresult"
        if xcresult.exists():
            shutil.rmtree(xcresult)
        sdk_path = Path(subprocess.check_output(
            ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip())
        sdk_minimum = json.loads((sdk_path / "SDKSettings.json").read_text())[
            "SupportedTargets"]["iphonesimulator"]["MinimumDeploymentTarget"]
        command("ui-tests", sandbox(["xcrun", "xcodebuild", "test", "-workspace", "Runner.xcworkspace",
                "-scheme", "Runner", "-configuration", "Release", "-sdk", "iphonesimulator",
                "-destination", "id=" + args.device,
                "-derivedDataPath", str(OUTPUT / "ui-derived-data"), "-resultBundlePath", str(xcresult),
                "-IDEPackageSupportDisableManifestSandbox=YES", "-disableAutomaticPackageResolution",
                "-skipPackageUpdates", "-parallel-testing-enabled", "NO",
                "-only-testing:RunnerTests/RunnerTests/testCounterLifecycle",
                "BUILD_DIR=" + str(APP / "build/ios"), "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES",
                "IPHONEOS_DEPLOYMENT_TARGET=" + sdk_minimum, "CODE_SIGN_IDENTITY=-",
                "CODE_SIGN_STYLE=Manual", "DEVELOPMENT_TEAM="]),
                APP / "ios", env, report["probes"], timeout=900)
        contents = (OUTPUT / "ui-tests.log").read_text(errors="replace")
        for token in ("FM_IOS_E2E_COUNTER_0_TO_1", "FM_IOS_E2E_BACKGROUND_RESUME", "FM_IOS_E2E_PROCESS_RESTART"):
            if token not in contents:
                raise RuntimeError("Missing UI lifecycle evidence: " + token)
        attachments = OUTPUT / "ui-attachments"
        if attachments.exists():
            shutil.rmtree(attachments)
        command("export-ui-evidence", ["xcrun", "xcresulttool", "export", "attachments", "--path", str(xcresult),
                "--output-path", str(attachments)], ROOT, env, report["probes"], timeout=90)
        summary = subprocess.check_output(["xcrun", "xcresulttool", "get", "test-results", "summary",
                                          "--path", str(xcresult)], text=True)
        (OUTPUT / "ui-summary.json").write_text(summary)
        ui_summary = json.loads(summary)
        if ui_summary.get("result") != "Passed" or ui_summary.get("failedTests") != 0 or ui_summary.get("passedTests") != 1:
            raise RuntimeError("Unexpected XCTest result: " + summary)
        for item in json.loads((attachments / "manifest.json").read_text()):
            for attachment in item["attachments"]:
                name = attachment["suggestedHumanReadableName"].split("_0_", 1)[0]
                if name in {"counter-before", "counter-after", "counter-resumed", "counter-restarted"}:
                    shutil.copy2(attachments / attachment["exportedFileName"], OUTPUT / (name + ".png"))
        if digest(APP / "lib/main.dart") != main_hash:
            raise RuntimeError("Standard template Dart source changed during acceptance")
        verify_bundle()
        ui_bundle = verify_bundle(APP / "build/ios/Release-iphonesimulator/Runner.app")
        report.update(complete=True, status="passed", standard_template_main_sha256=main_hash,
                      flutter_run="passed-source-build-install-launch", counter="0-to-1",
                      background_resume="retains-1", process_restart="returns-to-0",
                      ui_summary=ui_summary, ui_tested_bundle=ui_bundle, full_sdk_complete=False)
    except Exception as error:
        report.update(status="failed", error=str(error))
        raise
    finally:
        for path, original in originals.items():
            path.write_bytes(original)
        log = subprocess.run(["xcrun", "simctl", "spawn", args.device, "log", "show", "--style", "compact",
            "--start", started, "--predicate", 'process == "Runner"'], capture_output=True, text=True, timeout=30)
        (OUTPUT / "application.log").write_text(log.stdout + log.stderr)
        subprocess.run(["xcrun", "simctl", "terminate", args.device, verified["bundle_id"]], capture_output=True)
        subprocess.run(["xcrun", "simctl", "uninstall", args.device, verified["bundle_id"]], capture_output=True)
        subprocess.run(["xcrun", "simctl", "uninstall", args.device,
                        "com.example.fmIosAcceptance.RunnerTests.xctrunner"], capture_output=True)
        write_json(result_path, report)
        write_json(ROOT / "build/metadata/ios-simulator-end-to-end.json", report)
    print("Standard Flutter iOS simulator Release end-to-end acceptance passed.")


if __name__ == "__main__":
    main()
