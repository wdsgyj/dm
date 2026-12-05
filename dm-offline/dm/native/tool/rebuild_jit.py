#!/usr/bin/env python3
"""Rebuild the host JIT and embedded source frontend from locked offline inputs."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys

from rebuild_aot_driver import ROOT, digest, restore_sources


def rebuild(resources, dm=None):
    resources = Path(resources).resolve()
    work, metadata, environment = restore_sources(resources, 'jit-host')
    environment.update(
        DM_BOOTSTRAP_DM=str(Path(dm).resolve() if dm else ROOT / 'build/stages/stage1/dm'),
        DM_DART_PROJECT=str(ROOT / 'build/workspace'))
    subprocess.run([sys.executable, '-B', str(work / 'projects/dm/native/build_jit_command.py')],
                   cwd=work, env=environment, check=True)
    built = work / 'toolchains/inprocess/dartvm'
    info = json.loads((built / 'build.json').read_text())
    entry = metadata['native_commands']['dm_dartvm_main']
    destination = resources / entry['archive']
    # --reuse-native resources may be hardlinked to immutable bootstrap inputs.
    destination.unlink()
    shutil.copy2(built / 'libdartvm.a', destination)
    entry.update(sha256=info['archive_sha256'], dispatch=info['dispatch'], jit_capabilities=1)
    (resources / 'sdk.json').unlink()
    (resources / 'sdk.json').write_text(json.dumps(metadata, indent=2) + '\n')
    proof = ROOT / 'build/metadata/jit-rebuild.json'
    proof.parent.mkdir(parents=True, exist_ok=True)
    proof.write_text(json.dumps(dict(info,
        source_lock_sha256=digest(ROOT / 'required/sources.lock.json'),
        patch_manifest_sha256=digest(ROOT / 'required/patches/manifest.json')),
        indent=2) + '\n')
    shutil.rmtree(work)
    print('DM_JIT_REBUILT', info['archive_sha256'], flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--resources', type=Path, required=True)
    parser.add_argument('--dm', type=Path)
    args = parser.parse_args()
    rebuild(args.resources, args.dm)
