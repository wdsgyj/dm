#!/usr/bin/env python3
"""Check (default) or format DM-owned C/C++/Objective-C sources, offline."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess

NATIVE = Path(__file__).resolve().parents[1]
EXTENSIONS = {'.c', '.cc', '.cpp', '.h', '.hpp', '.m', '.mm'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--write', action='store_true')
    parser.add_argument('--clang-format', default=os.environ.get('CLANG_FORMAT'))
    args = parser.parse_args()
    formatter = args.clang_format
    if not formatter and shutil.which('xcrun'):
        found = subprocess.run(['xcrun', '--find', 'clang-format'],
                               capture_output=True, text=True)
        if found.returncode == 0:
            formatter = found.stdout.strip()
    formatter = formatter or shutil.which('clang-format')
    if not formatter:
        parser.error('Install clang-format or pass --clang-format; no automatic download')
    files = sorted(p for p in NATIVE.rglob('*') if p.suffix in EXTENSIONS and p.is_file())
    flags = ['-i'] if args.write else ['--dry-run', '--Werror']
    subprocess.run([formatter, '--style=file', *flags, *map(str, files)], check=True)
    print(f'DM_NATIVE_FORMAT_PASS {len(files)} files')


if __name__ == '__main__':
    main()
