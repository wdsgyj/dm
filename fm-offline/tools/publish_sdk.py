"""Publish a self-contained FM SDK after offline relocation and build checks."""

from datetime import datetime
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile

from import_flutter import ROOT, digest
from dm_inputs import find_sdk
from package_sdk import SDK, copy, write_json


def checked_relative(name):
    path = Path(name)
    if path.is_absolute() or ".." in path.parts or not path.parts:
        raise RuntimeError("Invalid SDK manifest path: " + name)
    return path


def verify_dm(sdk, expected_package):
    dm = sdk / "bin/cache/dart-sdk"
    if digest(dm / "package.json") != expected_package:
        raise RuntimeError("Embedded dm package identity mismatch")
    package = json.loads((dm / "package.json").read_text())
    for name, checksum in package["files"].items():
        path = dm / checked_relative(name)
        if path.is_symlink() or not path.is_file() or digest(path) != checksum:
            raise RuntimeError("Embedded dm file changed: " + name)
    for name in ("bin/dm", "bin/dart", "bin/dmr"):
        if not os.access(dm / name, os.X_OK):
            raise RuntimeError("Embedded dm command is not executable: " + name)
    return package


def inventory(sdk):
    files = {}
    for path in sorted(sdk.rglob("*")):
        name = path.relative_to(sdk).as_posix()
        if path.is_symlink():
            # Relative internal links are relocatable; absolute links are not.
            link = os.readlink(path)
            if (Path(link).is_absolute() or not path.resolve().is_relative_to(sdk.resolve())
                    or not path.exists()):
                raise RuntimeError("SDK contains a nonportable or broken symlink: " + name)
            files[name] = {"symlink": link}
        elif path.is_file() and name != "package.json":
            files[name] = {"sha256": digest(path), "bytes": path.stat().st_size,
                           "mode": path.stat().st_mode & 0o777}
    # A borrowed Git object store would evade the symlink check.
    if (sdk / ".git/objects/info/alternates").exists():
        raise RuntimeError("SDK Git metadata references an external object store")
    return files


def probe(name, arguments, cwd, env, profile, output, records, timeout=180):
    log = output / (name + ".log")
    command = ["/usr/bin/sandbox-exec", "-f", str(profile), *map(str, arguments)]
    print("Distribution verification:", name, flush=True)
    with log.open("w") as stream:
        process = subprocess.Popen(command, cwd=cwd, env=env, stdout=stream,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        try:
            code = process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
            code = None
    records.append({"name": name, "status": "passed" if code == 0 else "failed",
                    "exit_code": code, "log": str(log.relative_to(ROOT))})
    if code != 0:
        raise RuntimeError("Distribution probe failed: " + name + "\n" + log.read_text(errors="replace")[-6000:])


def verify_standalone(sdk, output):
    output.mkdir(parents=True, exist_ok=True)
    blocked = [ROOT / "build/workspace", ROOT / "build/resources", ROOT / "build/sdk", ROOT / "required",
               ROOT.parent / "dm-offline"]
    profile = output / "standalone.sb"
    profile.write_text((ROOT / "tools/offline.sb").read_text() + "\n" + "\n".join(
        "(deny file-read* (subpath " + json.dumps(str(p), ensure_ascii=False) + "))" for p in blocked) + "\n")
    env = dict(os.environ)
    for name in tuple(env):
        if name.lower() in {"http_proxy", "https_proxy", "all_proxy", "no_proxy"}:
            env.pop(name)
    for name in ("PUB_CACHE", "GRADLE_USER_HOME", "PUB_HOSTED_URL", "FLUTTER_STORAGE_BASE_URL",
                 "FLUTTER_ROOT", "FLUTTER_ENGINE", "FLUTTER_REALM", "FLUTTER_TOOL_ARGS",
                 "FLUTTER_PREBUILT_ENGINE_VERSION", "DART_SDK", "DART_VM_OPTIONS"):
        env.pop(name, None)
    env.update(CI="true", DM_OFFLINE="1", FLUTTER_SUPPRESS_ANALYTICS="true", DART_SUPPRESS_ANALYTICS="true",
               XDG_CONFIG_HOME=str(output / "config"))
    records = []
    isolation = (
        "import errno,pathlib,socket,sys\n"
        "for name in sys.argv[1:]:\n"
        " try: list(pathlib.Path(name).iterdir())\n"
        " except PermissionError: pass\n"
        " else: raise AssertionError('Builder path is readable: '+name)\n"
        "with socket.socket() as connection:\n"
        " assert connection.connect_ex(('1.1.1.1',443)) == errno.EPERM\n")
    probe("isolation", [sys.executable, "-B", "-c", isolation, *blocked],
          ROOT, env, profile, output, records)
    # Temporary project and Xcode caches are deleted even after failed probes.
    with tempfile.TemporaryDirectory(prefix="standalone-app-", dir=output) as temporary:
        work = Path(temporary)
        app = work / "fm_distribution_probe"
        probe("version", [sdk / "bin/flutter", "--version", "--machine"], ROOT, env, profile, output, records)
        version = json.loads((output / "version.log").read_text())
        if version["flutterRoot"] != str(sdk) or version["dartSdkVersion"] != "3.14.2":
            raise RuntimeError("Distributed Flutter did not use its embedded SDK")
        for tool, args in (("dart", ["--version"]), ("dm", ["dart", "--version"]), ("dmr", ["--help"])):
            probe(tool, [sdk / "bin" / tool, *args], ROOT, env, profile, output, records)
        for target, name in (("android", "android-arm64-release/darwin-x64/gen_snapshot"),
                             ("ios", "ios-release/gen_snapshot_arm64")):
            probe(target + "-gen-snapshot", [sdk / "bin/cache/artifacts/engine" / name, "--version"],
                  ROOT, env, profile, output, records)
        probe("cache", [sdk / "bin/dart", "--packages=" + str(sdk / "packages/flutter_tools/.dart_tool/package_config.json"),
                         ROOT / "tools/inspect_sdk_cache.dart", sdk], ROOT, env, profile, output, records)
        probe("create", [sdk / "bin/flutter", "create", "--offline", "--no-pub", "--platforms=ios",
                          "--project-name=fm_distribution_probe", app], ROOT, env, profile, output, records)
        probe("pub", [sdk / "bin/flutter", "pub", "get", "--offline"], app, env, profile, output, records)
        probe("analyze", [sdk / "bin/flutter", "analyze", "--no-pub"], app, env, profile, output, records)
        probe("ios-simulator-build", [sdk / "bin/flutter", "build", "ios", "--release", "--simulator", "--no-pub"],
              app, env, profile, output, records, timeout=900)
        from verify_ios import code_identity
        actual = app / "build/ios/iphonesimulator/Runner.app/Frameworks/Flutter.framework/Flutter"
        expected = sdk / "bin/cache/artifacts/engine/ios-release/Flutter.xcframework/ios-arm64-simulator/Flutter.framework/Flutter"
        if code_identity(actual) != code_identity(expected):
            raise RuntimeError("Distributed application selected a different Engine")
        # Ensure default Pub never reached into the builder or a personal cache.
        config = (app / ".dart_tool/package_config.json").read_text()
        if any(str(p) in config for p in blocked):
            raise RuntimeError("Distributed application references a build-only dependency")
    return {"status": "passed", "probes": records, "network": "external-denied",
            "builder_read_access": "denied", "blocked_directories": [str(p.relative_to(ROOT.parent)) for p in blocked],
            "uses_default_bundled_pub_cache": True, "ios_device_execution": "not-tested"}


def main():
    provider = find_sdk(ios_simulator=True)
    marker = json.loads((SDK / "fm-sdk.json").read_text())
    if (marker["dm_package_sha256"] != provider["package_sha256"]
            or marker["patch_manifest_sha256"] != digest(ROOT / "required/patches/manifest.json")
            or digest(SDK / "bin/cache/flutter_tools.snapshot") != marker["flutter_tools_kernel_sha256"]):
        raise RuntimeError("SDK candidate is stale; run ./build.sh build")
    verify_dm(SDK, provider["package_sha256"])
    stamp = datetime.now().strftime("%Y-%m-%d_%H-%M-%S-%f")
    distribution = ROOT / "dist" / stamp
    staged = ROOT / "dist" / ("." + stamp + ".incomplete")
    output = ROOT / "build/tests/distribution" / stamp
    staged.mkdir(parents=True, exist_ok=False)
    sdk = staged / "fm-sdk"
    try:
        copy(SDK, sdk)
        inventory(sdk)
        verification = verify_standalone(sdk, output)
        verify_dm(sdk, provider["package_sha256"])
        marker.update(status="distribution-verified", complete=True,
                      verification_scope="standalone-offline-CLI-Pub-analysis-and-iOS-simulator-Release-build",
                      full_phase_1_acceptance_complete=False, dm_sdk="bin/cache/dart-sdk",
                      dm_entrypoints=["bin/dm", "bin/dmr"], host="macos-arm64")
        write_json(sdk / "fm-sdk.json", marker)
        (sdk / "FM-SDK.md").write_text(
            "# FM SDK\n\nFlutter 3.44.9 + dm / Dart 3.14.2，宿主 macOS arm64。\n\n"
            "将此 fm-sdk 目录移动到安装位置，将其 bin 加入 PATH。\n\n"
            "- flutter：Release Android arm64、iOS 真机/模拟器 arm64。\n"
            "- dart：集成 dm 提供的原版 Dart 工具入口。\n"
            "- dm / dmr：同一份内置 dm SDK 的官方工具/专属命令入口。\n\n"
            "dm SDK 原样保存在 bin/cache/dart-sdk，不需要相邻 dm-offline 或 FM 构建目录。\n"
            "Flutter 的 Debug/Profile、其他架构、热重载不支持；dm 自身发布能力不受此限制。\n"
            "Pub/Gradle/Maven 离线物料已内置。外部项目仍须自行备齐其额外依赖，使用 flutter pub get --offline。\n"
            "Android SDK/NDK/JDK、Xcode 仍需在宿主安装；未将维护工程中的工具链打包。\n"
            "iOS 模拟器 Release 构建已在禁止读取维护目录的离线沙箱验证；真机签名/运行尚未验收。\n"
            "package.json 记录交付时的文件哈希和模式；正常使用产生或更新的缓存不属于不可变输入。\n")
        files = inventory(sdk)
        write_json(sdk / "package.json", {
            "schema": 1, "product": "fm-sdk", "host": "macos-arm64", "created_at": datetime.now().isoformat(),
            "flutter_revision": marker["flutter_revision"], "dm_package_sha256": provider["package_sha256"],
            "engine_sha256": marker["engine_sha256"], "targets": marker["targets"],
            "verification": verification, "files": files})
        # Publish only after all checks pass. Existing distributions are kept.
        staged.rename(distribution)
        report = {"status": "passed", "sdk": str(distribution / "fm-sdk"),
                  "package_sha256": digest(distribution / "fm-sdk/package.json"),
                  "files": len(files), "verification": verification}
        write_json(output / "result.json", report)
        write_json(ROOT / "build/metadata/sdk-distribution.json", report)
        print("FM SDK ready:", distribution / "fm-sdk", flush=True)
        print("Add its bin directory to PATH; flutter, dart, dm and dmr share the embedded dm SDK.", flush=True)
    except BaseException:
        # The candidate and detailed probe logs remain for diagnosis.
        if staged.exists():
            shutil.rmtree(staged)
        raise


if __name__ == "__main__":
    main()
