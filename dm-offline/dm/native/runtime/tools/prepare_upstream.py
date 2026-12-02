#!/usr/bin/env python3
"""Fetch only pinned dependencies needed to build the C SDK runtime.

No global Git/proxy changes. Archives are pinned by the SDK's DEPS; downloaded
archives are deleted after extraction. Source checkouts remain unmodified.
"""
import concurrent.futures
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess
import tarfile

ROOT = Path(__file__).resolve().parents[3]
SDK = ROOT / 'projects/upstream/dart-sdk-stable'
WORK = ROOT / 'toolchains'


def main():
    scope = {}
    scope['Var'] = lambda key: scope['vars'][key]
    exec((SDK / 'DEPS').read_text(), scope)
    selected = []
    for name, spec in scope['deps'].items():
        if not isinstance(spec, str):
            continue
        if '/third_party/pkg/' in name or any(
            f'/third_party/{part}' in name
            for part in ['zlib', 'boringssl', 'cpu_features', 'perfetto',
                         'icu', 'libc', 'libcxx', 'libcxxabi', 'jinja2', 'markupsafe']
        ):
            selected.append((name.removeprefix('sdk/'), spec))
    WORK.mkdir(parents=True, exist_ok=True)
    lockfile = WORK / 'dependencies.json'
    previous = {item['path']: item for item in json.loads(lockfile.read_text())} if lockfile.exists() else {}

    def fetch(item):
        relative, spec = item
        url, revision = spec.rsplit('@', 1)
        target = SDK / relative
        marker = target / '.dm-source-revision'
        if marker.exists() and marker.read_text().strip() == revision:
            return previous.get(relative, {'path': relative, 'url': url, 'revision': revision})
        if os.environ.get('DM_OFFLINE') == '1':
            raise RuntimeError(f'Offline dependency missing or revision mismatch: {relative}@{revision}')
        if target.exists() and any(target.iterdir()):
            raise RuntimeError(f'Refusing to overwrite existing dependency: {target}')
        archive = WORK / (relative.replace('/', '_') + '.tar.gz')
        # Let curl use the caller's standard proxy environment.
        subprocess.run(['curl', '-fsSL', '--retry', '2',
                        '--max-time', '240', '-o', str(archive),
                        f'{url}/+archive/{revision}.tar.gz'], check=True)
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        target.mkdir(parents=True, exist_ok=True)
        with tarfile.open(archive) as package:
            package.extractall(target, filter='data')
        archive.unlink()
        marker.write_text(revision + '\n')
        print('Fetched', relative, flush=True)
        return {'path': relative, 'url': url, 'revision': revision,
                'archive_sha256': digest}

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        result = list(pool.map(fetch, selected))
    (WORK / 'dependencies.json').write_text(json.dumps(result, indent=2) + '\n')
    for relative, destination in [
        ('tools/sdks/dart-sdk', WORK / 'dart-sdk'),
        ('buildtools/gn', WORK / 'gn/gn'),
    ]:
        link = SDK / relative
        link.parent.mkdir(parents=True, exist_ok=True)
        if not link.exists():
            link.symlink_to(destination)
    # Only generated native sources receive the reviewed toolchain overlay.
    # Locked archives and the separately restored Dart vendor tree stay intact.
    import sys
    sys.path.insert(0, str(ROOT / 'projects/patches'))
    from upstream_patches import manifest, prepare, digest
    component = manifest()['components']['dart-runtime']
    patches = component['patches']
    if not all(digest(SDK / name) == hashes['after_sha256']
               for patch in patches for name, hashes in patch['files'].items()):
        overlay = WORK / 'patch-overlays/dart-runtime'
        result = prepare('dart-runtime', SDK, revision=component['revision'], output=overlay)
        for name in result['files']:
            import shutil
            shutil.copy2(overlay / name, SDK / name)
    (SDK / 'build/config/gclient_args.gni').write_text('build_devtools_from_source = false\n')
    # A build-only package map avoids fetching unrelated DevTools assets and
    # running pub for the entire SDK development workspace. No version solving.
    packages = []
    for folder in ['pkg', 'third_party/pkg', 'runtime', 'tools', 'utils']:
        for spec in sorted((SDK / folder).rglob('pubspec.yaml'), key=lambda p: (len(p.parts), str(p))):
            contents = spec.read_text()
            name = re.search(r'^name:\s*([^\s#]+)', contents, re.M)
            version = re.search(r'^  sdk:.*?(\d+)\.(\d+)', contents, re.M)
            if name and version:
                packages.append({'name': name[1].strip("\"'"),
                                 'rootUri': spec.parent.as_uri() + '/',
                                 'packageUri': 'lib/',
                                 'languageVersion': f'{version[1]}.{version[2]}'})
    # Prefer the first source package if fixture pubspecs reuse a package name.
    unique = {item['name']: item for item in reversed(packages)}
    (SDK / '.dart_tool').mkdir(exist_ok=True)
    (SDK / '.dart_tool/package_config.json').write_text(
        json.dumps({'configVersion': 2, 'packages': list(unique.values())}, indent=2))
    subprocess.run(['python3', 'tools/generate_sdk_version_file.py'], cwd=SDK, check=True)


if __name__ == '__main__':
    main()
