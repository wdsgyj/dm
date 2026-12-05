#!/usr/bin/env python3
"""Exercise the published frontend and target AOT backends with Flutter dart:ui."""

import argparse
import json
from pathlib import Path
import subprocess

from import_flutter import ROOT, digest
from dm_inputs import find_sdk


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", choices=("android", "ios", "all"), default="all")
    args = parser.parse_args()
    provider = find_sdk()
    sdk = Path(provider["sdk"])
    out = ROOT / "build/tests/flutter-frontend-release"
    out.mkdir(parents=True, exist_ok=True)
    source = out / "main.dart"
    source.write_text("import 'dart:ui' as ui;\nvoid main() { print('FM_RELEASE_STARTED ${ui.Color(0xff112233)}'); }\n")
    config = out / "package_config.json"
    config.write_text('{"configVersion":2,"packages":[]}\n')
    selected = ("android", "ios") if args.target == "all" else (args.target,)
    for target in selected:
        artifact = ROOT / "build/artifacts" / ("fm_" + target + "_release_arm64")
        manifest = json.loads((artifact / "manifest.json").read_text())
        if manifest["dm_package_sha256"] != provider["package_sha256"]:
            raise RuntimeError("Rebuild Engine artifacts with the current dm provider first: " + target)
        platform = artifact / "flutter_patched_sdk"
        for name in ("platform_strong.dill", "vm_outline_strong.dill"):
            relative = "flutter_patched_sdk/" + name
            if relative in manifest["files"] and digest(platform / name) != manifest["files"][relative]["sha256"]:
                raise RuntimeError("Flutter platform identity mismatch: " + relative)
        output = out / target
        output.mkdir(exist_ok=True)
        kernel = output / "app.dill"
        aot = output / ("app.so" if target == "android" else "App")
        for path in (kernel, aot, output / "app.o"):
            if path.exists():
                path.unlink()
        frontend = [str(sdk / "bin/dartaotruntime"), str(sdk / "bin/snapshots/frontend_server_aot.dart.snapshot"),
                    "--sdk-root=" + str(platform), "--platform=platform_strong.dill", "--target=flutter",
                    "--target-os=" + target, "--aot", "--tfa", "-Ddart.vm.product=true",
                    "--packages=" + str(config), "--output-dill=" + str(kernel), str(source)]
        backend = [str(artifact / "gen_snapshot_arm64")]
        if target == "android":
            backend += ["--snapshot_kind=app-aot-elf", "--elf=" + str(aot)]
        else:
            backend += ["--snapshot_kind=app-aot-macho-dylib", "--macho=" + str(aot),
                        "--macho-object=" + str(output / "app.o"), "--macho-min-os-version=13.0",
                        "--macho-install-name=@rpath/App.framework/App"]
        backend.append(str(kernel))
        report = {"target": target + "-arm64-release", "dm_sdk": str(sdk),
                  "dm_package_sha256": provider["package_sha256"],
                  "frontend_command": frontend, "backend_command": backend,
                  "device_execution": False, "full_sdk_complete": False}
        for stage, command in (("frontend", frontend), ("backend", backend)):
            with (output / (stage + ".log")).open("w") as stream:
                result = subprocess.run(command, stdout=stream, stderr=subprocess.STDOUT)
            report[stage + "_exit_code"] = result.returncode
            (output / "result.json").write_text(json.dumps(report, indent=2) + "\n")
            if result.returncode:
                print((output / (stage + ".log")).read_text(errors="replace"))
                raise SystemExit(result.returncode)
        if target == "android":
            tool = ROOT / "build/workspace/flutter/engine/src/flutter/buildtools/mac-arm64/clang/bin/llvm-readelf"
            header = subprocess.check_output([str(tool), "--file-header", str(aot)], text=True)
            if "AArch64" not in header or "ELF64" not in header:
                raise RuntimeError("Android AOT output is not arm64 ELF64")
        else:
            header = subprocess.check_output(["xcrun", "vtool", "-show-build", str(aot)], text=True)
            if "platform IOS\n" not in header:
                raise RuntimeError("iOS AOT output is not built for physical iOS")
        report.update(passed=True, kernel_sha256=digest(kernel), aot_sha256=digest(aot),
                      aot_bytes=aot.stat().st_size, file_header=header)
        (output / "result.json").write_text(json.dumps(report, indent=2) + "\n")
        print("Passed Flutter frontend and AOT backend:", report["target"], flush=True)


if __name__ == "__main__":
    main()
