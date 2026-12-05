#!/usr/bin/env python3
"""Offline coordinator. Each build/tool phase runs in a network-denying sandbox."""

import argparse
import os
import subprocess
import sys

from import_flutter import ROOT


def run(name, *arguments):
    command = [sys.executable, "-B", str(ROOT / "tools" / name), *arguments]
    if name != "build_sdk.py":
        command = ["/usr/bin/sandbox-exec", "-f", str(ROOT / "tools/offline.sb"), *command]
    subprocess.run(command, cwd=ROOT, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     epilog="./build.sh clean deletes build/ only; published dist/ SDKs are preserved.")
    parser.add_argument("command", choices=("build", "verify", "prepare", "configure", "engine", "tools", "frontend", "sdk", "acceptance"), default="build", nargs="?",
                        help="build (default): build and publish dist/<timestamp>/fm-sdk; sdk: assemble the existing artifacts only")
    parser.add_argument("--target", choices=("host", "android", "ios", "ios-simulator", "all"), default="all")
    parser.add_argument("--reuse-native", action="store_true",
                        help="build only: verify/reuse retained Engine and host artifacts instead of rebuilding native code")
    args = parser.parse_args()
    if args.command == "build" and args.target != "all":
        parser.error("build publishes the complete Release arm64 SDK; use --target all")
    if args.reuse_native and args.command != "build":
        parser.error("--reuse-native is only supported by build")
    if args.target == "ios-simulator" and args.command not in {"configure", "engine", "sdk", "acceptance"}:
        parser.error("ios-simulator supports configure, engine, sdk or acceptance")
    if args.command in {"engine", "frontend"} and args.target == "host":
        parser.error("engine/frontend support android, ios or all; host is only a configuration target")
    os.environ.update({"DM_OFFLINE": "1", "CI": "true", "FLUTTER_SUPPRESS_ANALYTICS": "true",
                       "DART_SUPPRESS_ANALYTICS": "true"})
    for key in tuple(os.environ):
        if key.lower() in {"http_proxy", "https_proxy", "all_proxy"}:
            del os.environ[key]
    run("verify_inputs.py", "--archives")
    if args.command == "verify":
        return
    run("restore_inputs.py")
    if args.command == "build":
        run("build_sdk.py", *(["--reuse-native"] if args.reuse_native else []))
    if args.command in {"configure", "engine"}:
        run("generate.py", "--target", args.target)
    if args.command == "engine":
        run("build_engine.py", "--target", args.target)
    if args.command == "tools":
        run("prepare_tools.py")
    if args.command == "frontend":
        run("verify_frontend.py", "--target", args.target)
    if args.command == "sdk":
        run("package_sdk.py")
    if args.command == "acceptance":
        if args.target == "android":
            run("verify_android.py", "--cold")
        elif args.target == "ios-simulator":
            run("verify_ios.py", "--cold")
        else:
            run("verify_sdk.py")


if __name__ == "__main__":
    main()
