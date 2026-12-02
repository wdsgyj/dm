#!/usr/bin/env python3
"""Reject ordinary Git blobs above the repository's 50,000,000-byte limit."""
import argparse
from pathlib import Path
import subprocess
import sys

LIMIT = 50_000_000


def git(repo, *arguments, data=None):
    return subprocess.run(['git', '-C', str(repo), *arguments], input=data,
                          stdout=subprocess.PIPE, check=True).stdout


def check(repo, history):
    if history:
        objects = git(repo, 'rev-list', '--objects', '--all')
    else:
        entries = git(repo, 'ls-files', '--stage', '-z').split(b'\0')
        objects = bytearray()
        for entry in entries:
            if not entry:
                continue
            metadata, path = entry.split(b'\t', 1)
            mode, oid, stage = metadata.split()
            if stage != b'0':
                raise RuntimeError('Resolve index conflicts before checking file sizes')
            if mode != b'160000':  # Submodules reference commits, not file blobs.
                objects.extend(oid + b' ' + path + b'\n')
        objects = bytes(objects)
    result = git(repo, 'cat-file',
                 '--batch-check=%(objectname) %(objecttype) %(objectsize) %(rest)',
                 data=objects)
    largest = 0
    oversized = []
    checked = set()
    for line in result.splitlines():
        fields = line.split(b' ', 3)
        if len(fields) < 3 or fields[1] not in {b'blob', b'tree', b'commit', b'tag'}:
            raise RuntimeError('Cannot inspect Git object: ' + repr(line))
        oid, kind, size = fields[:3]
        if kind != b'blob' or oid in checked:
            continue
        checked.add(oid)
        size = int(size)
        largest = max(largest, size)
        if size > LIMIT:
            path = fields[3].decode('utf-8', errors='backslashreplace') if len(fields) > 3 else ''
            oversized.append((size, oid.decode(), path))
    for size, oid, path in sorted(oversized, reverse=True):
        print(f'FAIL {size:,} bytes {oid} {path}')
    scope = 'all local refs' if history else 'index'
    print(f'{scope}: {len(checked)} Git blobs; largest {largest:,} bytes; '
          f'{len(oversized)} above {LIMIT:,} bytes')
    return 1 if oversized else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', type=Path, default=Path(__file__).resolve().parents[1],
                        help='Repository to inspect (defaults to this project)')
    parser.add_argument('--history', action='store_true',
                        help='Inspect every object reachable from all local refs instead of the index')
    args = parser.parse_args()
    try:
        return check(args.repo, args.history)
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print(str(error), file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
