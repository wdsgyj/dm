#!/usr/bin/env python3
"""Download pinned official SDK + GN for the C SDK toolchain, verifying SHA-256."""
import hashlib
from pathlib import Path
import subprocess
import zipfile

ROOT = Path(__file__).resolve().parents[3]
WORK = ROOT / 'toolchains'
CACHE = ROOT / 'cache/toolchains'
FILES = [
    ('sdk.zip', 'https://storage.googleapis.com/dart-archive/channels/stable/release/3.14.2/sdk/dartsdk-macos-arm64-release.zip',
     '2d8893eacca70a7bdfdad82be71de5b8a36db6fbd2f05fd04011f4c7b7162679', WORK),
    ('gn-pinned.zip', 'https://chrome-infra-packages.appspot.com/dl/gn/gn/mac-arm64/+/git_revision:510ec7992c30f172205792f190e96111a896ba8f',
     'a6de52657f3d01a073b00aa91db512f85d3ae9d2b2c0ad46949cda4e8204f62a', WORK / 'gn'),
]


def main():
    WORK.mkdir(parents=True, exist_ok=True)
    CACHE.mkdir(parents=True, exist_ok=True)
    for name, url, digest, destination in FILES:
        archive = CACHE / name
        if not archive.exists():
            # Let curl use the caller's standard proxy environment.
            subprocess.run(['curl', '-fsSL', '--retry', '2',
                            '--max-time', '240', '-o', str(archive), url], check=True)
        if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
            raise RuntimeError(f'SHA-256 mismatch: {archive}')
        with zipfile.ZipFile(archive) as package:
            for entry in package.infolist():
                existing = destination / entry.filename
                if existing.is_file():
                    existing.chmod(0o644)
            package.extractall(destination)
            # zipfile does not restore executable permissions.
            for entry in package.infolist():
                mode = entry.external_attr >> 16
                if mode and not entry.is_dir():
                    (destination / entry.filename).chmod(mode & 0o777)
        archive.unlink()
        print('Verified and extracted', name)
    subprocess.run([WORK / 'dart-sdk/bin/dart', '--version'], check=True)
    subprocess.run([WORK / 'gn/gn', '--version'], check=True)


if __name__ == '__main__':
    main()
