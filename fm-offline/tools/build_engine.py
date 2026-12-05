"""Build the selected mobile Release Engine artifacts from configured local inputs."""

import argparse
import json
import subprocess

from import_flutter import ROOT
from engine_artifacts import collect


TARGETS = {
    "android": [
        "flutter/shell/platform/android:android",
        "flutter/shell/platform/android:embedding_jars",
        "flutter/lib/snapshot:generate_snapshot_bins",
    ],
    "ios": [
        "flutter/shell/platform/darwin/ios:flutter_framework",
        "flutter/lib/snapshot:generate_snapshot_bins",
    ],
}
TARGETS["ios-simulator"] = TARGETS["ios"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", choices=("android", "ios", "ios-simulator", "all"), default="all")
    args = parser.parse_args()
    engine = ROOT / "build/workspace/flutter/engine/src"
    suffix = "-ios-simulator" if args.target == "ios-simulator" else ""
    configurations = json.loads((ROOT / ("build/metadata/gn-configurations" + suffix + ".json")).read_text())
    provider = json.loads((ROOT / ("build/metadata/dm-inputs" + suffix + ".json")).read_text())
    selected = TARGETS if args.target == "all" else {args.target: TARGETS[args.target]}
    for target, labels in selected.items():
        configuration = next(c for c in configurations["configurations"] if c["target"] == target)
        flags = configuration["gn_args"]
        if (configuration["exit_code"] != 0
                or flags["flutter_runtime_mode"] != "release"
                or flags["target_cpu"] != "arm64"
                or flags["dart_use_compressed_pointers"] is not False
                or flags["fm_dm_prebuilt_sdk"] != provider["sdk"]
                or flags["fm_dm_runtime_archive"] != provider["runtime_archives"][target + "-arm64"]
                or (target.startswith("ios") and (
                    flags["target_os"] != "ios"
                    or flags["ios_use_simulator"] != (target == "ios-simulator")
                    or flags["use_ios_simulator"] != (target == "ios-simulator")))):
            raise RuntimeError("Engine configuration/provider mismatch: " + target)
        out = ROOT / configuration["out"]
        if out.is_symlink() or out.parent != engine / "out":
            raise RuntimeError("Unexpected Engine output path")
        command = ["ninja", "-C", str(out), "-j", "8", *labels]
        log = ROOT / "build/logs" / ("engine-" + target + ".log")
        report = {
            "target": target + "-arm64-release", "command": command,
            "out": configuration["out"], "log": str(log.relative_to(ROOT)),
            "configuration_fingerprint": configurations["input_fingerprint"],
            "gn_configuration": configurations,
            "dm_package_sha256": provider["package_sha256"],
            "status": "running", "complete_flutter_sdk": False,
        }
        record = ROOT / "build/metadata" / ("engine-build-" + target + ".json")
        record.write_text(json.dumps(report, indent=2) + "\n")
        print("Building", report["target"], "log:", log.relative_to(ROOT), flush=True)
        with log.open("w") as stream:
            result = subprocess.run(command, cwd=engine, stdout=stream, stderr=subprocess.STDOUT)
        report.update(exit_code=result.returncode, status="linked" if result.returncode == 0 else "failed")
        record.write_text(json.dumps(report, indent=2) + "\n")
        if result.returncode:
            print(log.read_text(errors="replace")[-16000:])
            raise SystemExit(result.returncode)
        report["status"] = "validating"
        record.write_text(json.dumps(report, indent=2) + "\n")
        try:
            artifact = collect(target, out, provider)
        except Exception as error:
            report.update(status="failed-validation", error=str(error))
            record.write_text(json.dumps(report, indent=2) + "\n")
            raise
        report.update(status="passed", artifact=artifact["binary"], sha256=artifact["sha256"],
                      objects_removed=True)
        record.write_text(json.dumps(report, indent=2) + "\n")
        print("Built", report["target"], flush=True)
    print("Mobile Engine artifacts built; frontend, complete SDK packaging and device acceptance remain pending.")


if __name__ == "__main__":
    main()
