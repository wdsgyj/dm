#!/usr/bin/env python3
"""Apply reviewed upstream patches to generated copies, without editing inputs."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def relative_path(value):
    path = Path(value)
    if path.is_absolute() or '..' in path.parts or not path.parts:
        raise RuntimeError('Invalid patch path: ' + value)
    return path


def manifest():
    value = json.loads((HERE / 'manifest.json').read_text())
    if value['schema'] != 1:
        raise RuntimeError('Unsupported upstream patch manifest')
    for component in value['components'].values():
        for patch in component['patches']:
            path = HERE / relative_path(patch['file'])
            if digest(path) != patch['sha256']:
                raise RuntimeError('Patch checksum mismatch: ' + patch['file'])
            for filename in patch['files']:
                relative_path(filename)
    return value


def validate_sources(sources):
    """Tie patch baselines to the offline source lock before any native build."""
    revisions = {source['id']: source['revision'] for source in sources}
    aliases = {'binaryen': 'third_party/binaryen/src', 'dart-runtime': 'dart-sdk',
               'dart-aot-driver': 'dart-sdk'}
    for name, component in manifest()['components'].items():
        if revisions.get(aliases.get(name, name)) != component['revision']:
            raise RuntimeError('Patch baseline differs from source lock: ' + name)


def prepare(component, source, *, revision, output=None):
    """Check exact inputs, patch a temporary copy, then publish touched files.

    output=None performs validation only. The output is a sparse overlay: all
    unchanged files and includes continue to come from the original source tree.
    """
    source = Path(source).resolve()
    selected = manifest()['components'][component]
    if revision != selected['revision']:
        raise RuntimeError('Patch baseline revision mismatch: ' + component)
    if output is not None:
        output = Path(output).resolve()
        if output == source or source in output.parents or output in source.parents:
            raise RuntimeError('Patch output must be outside the upstream source tree')
    files = sorted({name for patch in selected['patches'] for name in patch['files']})
    with tempfile.TemporaryDirectory(prefix='dm-upstream-patch-') as temporary:
        stage = Path(temporary)
        for name in files:
            destination = stage / name
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source / name, destination)
        for patch in selected['patches']:
            for name, hashes in patch['files'].items():
                if digest(stage / name) != hashes['before_sha256']:
                    raise RuntimeError('Upstream source checksum mismatch: ' + name)
            command = ['git', 'apply', '--whitespace=error']
            patch_path = str(HERE / patch['file'])
            subprocess.run([*command, '--check', patch_path], cwd=stage, check=True)
            subprocess.run([*command, patch_path], cwd=stage, check=True)
            for name, hashes in patch['files'].items():
                if digest(stage / name) != hashes['after_sha256']:
                    raise RuntimeError('Patched source checksum mismatch: ' + name)
        # All hunks and all resulting contents must pass before publishing.
        if output is not None:
            for name in files:
                destination = output / name
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(stage / name, destination)
    return {'component': component, 'revision': revision,
            'manifest_sha256': digest(HERE / 'manifest.json'),
            'patches': selected['patches'], 'files': files}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--component', required=True)
    parser.add_argument('--source', type=Path, required=True)
    parser.add_argument('--revision', required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--check', action='store_true')
    mode.add_argument('--out', type=Path)
    args = parser.parse_args()
    print(json.dumps(prepare(args.component, args.source, revision=args.revision,
                             output=args.out), indent=2))


if __name__ == '__main__':
    main()
