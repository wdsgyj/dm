"""Map the locked compiler dependency closure without resolving the SDK workspace."""

import json
import re

from import_flutter import ROOT, digest


def prepare(dart):
    metadata = ROOT.parent / "dm-offline/required/metadata/vendor.json"
    vendor = json.loads(metadata.read_text())["packages"]
    seeds = ("vm", "front_end", "frontend_server")
    pending = list(seeds)
    names = set()
    while pending:
        name = pending.pop()
        if name in names:
            continue
        if name not in vendor:
            raise RuntimeError("Compiler dependency absent from dm lock: " + name)
        names.add(name)
        pending.extend(vendor[name]["pubspec"].get("dependencies", {}))
    packages = []
    for name in sorted(names):
        item = vendor[name]
        source = item["source"]
        if source != "dart-sdk" and not source.startswith("third_party/"):
            raise RuntimeError("Compiler source needs a locked local mount: " + source)
        root = (dart if source == "dart-sdk" else dart / source) / item["prefix"]
        if not (root / "lib").is_dir() or not (root / "pubspec.yaml").is_file():
            raise RuntimeError("Missing compiler package: " + str(root))
        constraint = item["pubspec"]["environment"]["sdk"]
        version = re.search(r"(\d+)\.(\d+)", constraint)
        if version is None:
            raise RuntimeError("Unsupported compiler language constraint: " + constraint)
        packages.append({"name": name, "rootUri": root.resolve().as_uri() + "/",
                         "packageUri": "lib/",
                         "languageVersion": version[1] + "." + version[2]})
    path = dart / ".dart_tool/package_config.json"
    path.parent.mkdir(exist_ok=True)
    content = json.dumps({"configVersion": 2, "packages": packages}, indent=2) + "\n"
    if not path.is_file() or path.read_text() != content:
        path.write_text(content)
    report = {"policy": "locked compiler dependency closure; no Pub solve or network",
              "seeds": seeds, "vendor_sha256": digest(metadata),
              "package_config_sha256": digest(path), "packages": packages}
    directory = ROOT / "build/metadata"
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "compiler-packages.json").write_text(json.dumps(report, indent=2) + "\n")
    return path
