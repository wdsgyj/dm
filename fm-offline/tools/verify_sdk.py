#!/usr/bin/env python3
"""Run isolated offline SDK/application acceptance, retaining exact blockers."""

import json
import os
from pathlib import Path
import signal
import subprocess
from urllib.parse import unquote, urlparse

from import_flutter import ROOT
from gradle_distribution import seed_wrapper_cache, wrapper_directory
from package_sdk import SDK, FLUTTER, assemble, build_host, copy, write_json


def environment():
    env = dict(os.environ)
    for name in tuple(env):
        if name.lower() in {"http_proxy", "https_proxy", "all_proxy", "no_proxy"}:
            del env[name]
    # Every dependency/cache is scoped to FM. Never inherit the user's mirrors,
    # Pub cache, Gradle caches or personal Flutter configuration.
    for name in ("PUB_HOSTED_URL", "FLUTTER_STORAGE_BASE_URL", "FLUTTER_TOOL_ARGS",
                 "FLUTTER_PREBUILT_ENGINE_VERSION", "FLUTTER_REALM", "FLUTTER_ENGINE"):
        env.pop(name, None)
    test = ROOT / "build/tests/end-to-end"
    android = FLUTTER / "engine/src/flutter/third_party/android_tools/sdk"
    java = FLUTTER / "engine/src/flutter/third_party/java/openjdk/Contents/Home"
    if not java.is_dir():
        java = java.parent.parent
    env.update({"CI": "true", "FLUTTER_SUPPRESS_ANALYTICS": "true", "DART_SUPPRESS_ANALYTICS": "true",
                "XDG_CONFIG_HOME": str(test / "config"), "PUB_CACHE": str(test / "pub-cache"),
                "GRADLE_USER_HOME": str(test / "gradle-home"),
                "ANDROID_USER_HOME": str(test / "android-home"), "ANDROID_HOME": str(android),
                "ANDROID_SDK_ROOT": str(android), "JAVA_HOME": str(java),
                "PATH": str(java / "bin") + os.pathsep + str(android / "platform-tools") + os.pathsep + env["PATH"]})
    # Flutter otherwise prefers an auto-detected Android Studio JBR over JAVA_HOME.
    # Keep the acceptance configuration scoped to the declared bundled JDK.
    write_json(test / "config/settings", {"jdk-dir": str(java)})
    seed_wrapper_cache(SDK, Path(env["GRADLE_USER_HOME"]))
    maven_metadata = SDK / "bin/cache/fm-android-maven.json"
    if maven_metadata.is_file():
        from android_maven import seed_home
        seed_home(SDK, Path(env["GRADLE_USER_HOME"]))
    return env


def run_probe(name, command, cwd, env, records, timeout=180, expected_error=None):
    output = ROOT / "build/tests/end-to-end"
    output.mkdir(parents=True, exist_ok=True)
    log = output / (name + ".log")
    print("Acceptance:", name, "log:", log.relative_to(ROOT), flush=True)
    record = {"name": name, "command": [str(p) for p in command], "cwd": str(cwd),
              "log": str(log.relative_to(ROOT)), "network": "external-denied; loopback-IPC-allowed-by-build.sh-sandbox"}
    with log.open("w") as stream:
        process = subprocess.Popen(command, cwd=cwd, env=env, stdout=stream,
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
    if expected_error is not None:
        contents = log.read_text(errors="replace")
        record["expected_rejection"] = expected_error
        record["status"] = ("passed" if record["exit_code"] not in (0, None)
                            and expected_error in contents
                            and "Resolving dependencies" not in contents
                            and "Downloading" not in contents else "failed")
    records.append(record)
    write_json(output / "result.json", {"complete": False, "probes": records})
    if record["status"] != "passed":
        print(log.read_text(errors="replace")[-3000:], flush=True)
    return record["status"] == "passed"


def seed_pub_cache(env):
    """Copy the SDK's sealed seed into an isolated empty acceptance cache."""
    import shutil
    cache = Path(env["PUB_CACHE"])
    if cache.exists():
        shutil.rmtree(cache)
    copy(SDK / "bin/cache/fm-pub-cache", cache)
    report = json.loads((SDK / "bin/cache/fm-pub-materials.json").read_text())
    write_json(ROOT / "build/tests/end-to-end/framework-materials.json", report)
    return report["packages"]


def verify_default_gradle(sdk, env, records, name):
    metadata = json.loads((sdk / "bin/cache/fm-gradle.json").read_text())
    entry = metadata["lock"]
    launcher = wrapper_directory(entry) / ("gradle-" + entry["version"]) / "bin/gradle"
    default_env = dict(env)
    default_env.pop("GRADLE_USER_HOME", None)
    script = ('FLUTTER_ROOT=$1\n. "$FLUTTER_ROOT/bin/internal/bootstrap.sh"\n'
              'exec "$GRADLE_USER_HOME/$2" --version --offline --no-daemon\n')
    passed = run_probe(name, ["/bin/sh", "-c", script, "fm-gradle-probe", sdk, launcher],
                       ROOT, default_env, records)
    if passed:
        text = (ROOT / records[-1]["log"]).read_text()
        records[-1]["uses_bundled_default_cache"] = True
        if "Gradle " + entry["version"] not in text:
            records[-1].update(status="failed", error="Wrong bundled Gradle version")


def verify_analysis_unicode(app, env, records):
    """Exercise real LSP initialization and diagnostics under a Unicode cwd."""
    import shutil
    fixture = app / "lib/fm_分析😀"
    if fixture.exists():
        raise RuntimeError("Analysis fixture already exists: " + str(fixture))
    fixture.mkdir()
    source = fixture / "probe.dart"
    command = [SDK / "bin/flutter", "analyze", "--no-pub"]
    try:
        source.write_text("// 中文😀\nint answer() => 42;\n")
        run_probe("analyze-unicode-clean", command, fixture, env, records)
        source.write_text("// 中文😀\nint answer() => missingFmValue;\n")
        run_probe("analyze-unicode-diagnostics", command, fixture, env, records,
                  expected_error="undefined_identifier")
        record = records[-1]
        log = (ROOT / record["log"]).read_text()
        record["status"] = ("passed" if record["status"] == "passed"
                            and record["exit_code"] == 1 and "missingFmValue" in log
                            and "probe.dart" in log else "failed")
        write_json(ROOT / "build/tests/end-to-end/result.json",
                   {"complete": False, "probes": records})
    finally:
        shutil.rmtree(fixture)


def verify_relocation(env, records):
    moved = SDK.with_name("flutter-relocation-probe")
    if moved.exists() or moved.is_symlink():
        raise RuntimeError("Unexpected relocation probe directory")
    SDK.rename(moved)
    try:
        if run_probe("relocated-version", [moved / "bin/flutter", "--version", "--machine"], ROOT, env, records):
            version = json.loads((ROOT / "build/tests/end-to-end/relocated-version.log").read_text())
            if version["flutterRoot"] != str(moved) or version["dartSdkVersion"] != "3.14.2":
                records[-1].update(status="failed", error="Relocated SDK did not report its own root/provider")
        for target, relative in {
            "android": "android-arm64-release/darwin-x64/gen_snapshot",
            "ios": "ios-release/gen_snapshot_arm64",
        }.items():
            run_probe("relocated-" + target + "-gen-snapshot", [moved / "bin/cache/artifacts/engine" / relative, "--version"],
                      ROOT, env, records)
        verify_default_gradle(moved, env, records, "relocated-default-gradle")
        # Exercise the SDK's default bundled cache after relocation, without
        # borrowing either the isolated acceptance cache or a personal Pub cache.
        import shutil
        project = ROOT / "build/tests/end-to-end/relocated-pub"
        if project.exists():
            shutil.rmtree(project)
        project.mkdir(parents=True)
        (project / "pubspec.yaml").write_text(
            "name: fm_relocated_pub\npublish_to: none\nenvironment:\n  sdk: ^3.14.0\n"
            "dependencies:\n  flutter:\n    sdk: flutter\n"
            "dev_dependencies:\n  flutter_test:\n    sdk: flutter\n  flutter_lints: 6.0.0\n")
        default_env = dict(env)
        default_env.pop("PUB_CACHE", None)
        if run_probe("relocated-default-pub", [moved / "bin/flutter", "pub", "get", "--offline"],
                     project, default_env, records):
            config = json.loads((project / ".dart_tool/package_config.json").read_text())
            if any(str(SDK) in str(package["rootUri"]) for package in config["packages"]):
                records[-1].update(status="failed", error="Relocated Pub referenced the old SDK root")
            records[-1]["uses_bundled_default_cache"] = True
            shutil.rmtree(project / ".dart_tool")
    finally:
        moved.rename(SDK)


def main():
    records = []
    provider = assemble()
    try:
        build_host(provider)
    except RuntimeError as error:
        records.append({"name": "host-build-tools", "status": "blocked-source-review", "error": str(error)})
        print(str(error), flush=True)
    env = environment()
    test = ROOT / "build/tests/end-to-end"
    seed_pub_cache(env)
    flutter = SDK / "bin/flutter"
    run_probe("version", [flutter, "--version", "--machine"], ROOT, env, records)
    run_probe("help", [flutter, "--help"], ROOT, env, records)
    verify_default_gradle(SDK, env, records, "bundled-default-gradle")
    verify_relocation(env, records)
    run_probe("artifact-cache-layout", [SDK / "bin/cache/dart-sdk/bin/dart",
              "--packages=" + str(SDK / "packages/flutter_tools/.dart_tool/package_config.json"),
              ROOT / "tools/inspect_sdk_cache.dart", SDK], ROOT, env, records)
    app = test / "fm_acceptance"
    import shutil
    if app.exists():
        shutil.rmtree(app)
    created = run_probe("create", [flutter, "create", "--offline", "--no-pub",
                                  "--platforms=android,ios", "--project-name=fm_acceptance", str(app)],
                        ROOT, env, records)
    # Real CLI policy checks must fail before cache updates or Pub solving.
    import base64
    encoded_debug = base64.b64encode(b"BuildMode=debug").decode()
    policy_cases = [
        ("apk-debug", ["build", "apk", "--debug"], "FM supports only Release"),
        ("apk-profile", ["build", "apk", "--profile"], "FM supports only Release"),
        ("aab-profile", ["build", "appbundle", "--profile"], "FM supports only Release"),
        ("apk-arm32", ["build", "apk", "--target-platform=android-arm"], "not an allowed value"),
        ("aab-x64", ["build", "appbundle", "--target-platform=android-x64"], "not an allowed value"),
        ("ios-debug", ["build", "ios", "--debug"], "FM supports only Release"),
        ("ios-simulator-debug", ["build", "ios", "--debug", "--simulator"], "FM supports only Release"),
        ("ios-simulator-profile", ["build", "ios", "--profile", "--simulator"], "FM supports only Release"),
        ("assemble-debug", ["assemble", "--output=policy-output", "-dBuildMode=debug",
                            "-dTargetPlatform=android", "kernel_snapshot"], "Unsupported BuildMode"),
        ("assemble-x64", ["assemble", "--output=policy-output", "-dBuildMode=release",
                          "-dTargetPlatform=android", "-dAndroidArchs=android-x64",
                          "kernel_snapshot"], "Unsupported AndroidArchs"),
        ("assemble-simulator-x64", ["assemble", "--output=policy-output", "-dBuildMode=release",
                                "-dTargetPlatform=ios", "-dIosArchs=x86_64",
                                "-dSdkRoot=/Xcode/iPhoneSimulator.sdk", "kernel_snapshot"],
                               "Other iOS architectures are unavailable"),
        ("assemble-encoded-debug", ["assemble", "--output=policy-output", "-dBuildMode=release",
                                    "-dTargetPlatform=android", "-D" + encoded_debug,
                                    "kernel_snapshot"], "Unsupported BuildMode"),
        ("assemble-profile-target", ["assemble", "--output=policy-output", "-dBuildMode=release",
                                    "-dTargetPlatform=android", "profile_android_application"],
                                   "Unsupported target"),
    ]
    if created:
        for name, arguments, error in policy_cases:
            run_probe("policy-" + name, [flutter, *arguments], app, env, records, expected_error=error)
        if (app / "policy-output").exists():
            raise RuntimeError("Rejected policy probes unexpectedly created build output")
    # Independently inspect the framework Pub closure if create is blocked by
    # host artifact caching. This probe is explicitly not an application pass.
    pub_project = test / "framework-pub-probe"
    pub_project.mkdir(parents=True, exist_ok=True)
    (pub_project / "pubspec.yaml").write_text(
        "name: fm_framework_pub_probe\npublish_to: none\nenvironment:\n  sdk: ^3.14.0\n"
        "dependencies:\n  flutter:\n    sdk: flutter\n")
    (pub_project / "pubspec_overrides.yaml").unlink(missing_ok=True)
    (pub_project / "pubspec.lock").unlink(missing_ok=True)
    shutil.rmtree(pub_project / ".dart_tool", ignore_errors=True)
    pub_env = dict(env, FLUTTER_ROOT=str(SDK))
    run_probe("framework-pub", [SDK / "bin/cache/dart-sdk/bin/dart", "pub", "get", "--offline"],
              pub_project, pub_env, records)
    # Re-solve SDK localization/driver packages as normal app dependencies.
    (pub_project / "pubspec.yaml").write_text(
        "name: fm_framework_pub_probe\npublish_to: none\nenvironment:\n  sdk: ^3.14.0\n"
        "dependencies:\n  flutter:\n    sdk: flutter\n  flutter_localizations:\n    sdk: flutter\n"
        "dev_dependencies:\n  flutter_test:\n    sdk: flutter\n  flutter_driver:\n    sdk: flutter\n")
    run_probe("framework-sdk-packages-pub", [SDK / "bin/cache/dart-sdk/bin/dart", "pub", "get", "--offline"],
              pub_project, pub_env, records)
    got_pub = False
    if created:
        got_pub = run_probe("app-pub", [flutter, "pub", "get", "--offline"], app, env, records)
        if got_pub:
            run_probe("app-pub-locked", [flutter, "pub", "get", "--offline", "--enforce-lockfile"], app, env, records)
            run_probe("gradle-wrapper-version", [app / "android/gradlew", "--version", "--offline", "--no-daemon"],
                      app / "android", env, records)
            run_probe("app-analyze", [flutter, "analyze", "--no-pub"], app, env, records)
            verify_analysis_unicode(app, env, records)
            # Execute the same Android Dart/AOT/assets target used by Gradle.
            # This is evidence for Dart integration, not a substitute for APK/AAB packaging.
            run_probe("android-release-assemble", [flutter, "assemble", "--no-version-check",
                "--output=build/fm-release-assets", "-dBuildMode=release", "-dTargetPlatform=android",
                "-dAndroidArchs=android-arm64", "-dTargetFile=lib/main.dart", "-dTreeShakeIcons=true",
                "android_aot_bundle_release_android-arm64"], app, env, records, 180)
            # Compile the actual generated widget test with the Product platform.
            # This validates flutter_test/dependency API compatibility without a Debug Engine.
            run_probe("widget-test-kernel", [flutter, "assemble", "--no-version-check",
                "--output=build/fm-test-kernel", "-dBuildMode=release", "-dTargetPlatform=android",
                "-dAndroidArchs=android-arm64", "-dTargetFile=test/widget_test.dart",
                "kernel_snapshot_program"], app, env, records, 180)
            ios_sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
            run_probe("ios-release-assemble", [flutter, "assemble", "--no-version-check",
                "--output=build/fm-ios-release-assets", "-dBuildMode=release", "-dTargetPlatform=ios",
                "-dIosArchs=arm64", "-dSdkRoot=" + ios_sdk, "-dTargetFile=lib/main.dart", "-dTreeShakeIcons=true",
                "release_ios_bundle_flutter_assets"], app, env, records, 180)
            run_probe("android-apk", [flutter, "build", "apk", "--release", "--target-platform=android-arm64", "--no-pub"], app, env, records, 600)
            run_probe("android-aab", [flutter, "build", "appbundle", "--release", "--target-platform=android-arm64", "--no-pub"], app, env, records, 600)
            run_probe("ios-app", [flutter, "build", "ios", "--release", "--no-codesign", "--no-pub"], app, env, records, 600)
    if not created or not got_pub:
        for name in ("android-apk", "android-aab", "ios-app"):
            records.append({"name": name, "status": "not-run", "reason": "Application creation/Pub prerequisites failed"})
    pending = ["signed-iOS-device-run", "Android-device-run", "single-VM-lifecycle", "clean-offline-rebuild"]
    write_json(test / "result.json", {"complete": False, "probes": records, "pending": pending,
                                     "sdk": str(SDK), "dm_package_sha256": provider["package_sha256"]})
    print("Acceptance evidence:", test / "result.json", flush=True)
    # Partial probes cannot claim the requested end-to-end acceptance.
    raise SystemExit(1)


if __name__ == "__main__":
    main()
