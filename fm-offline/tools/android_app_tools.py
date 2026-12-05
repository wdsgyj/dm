"""Restore the fixed app-only Android SDK tools from verified local ZIPs."""
import json
from pathlib import Path
import shutil
import stat
import zipfile
from import_flutter import ROOT, digest


def restore():
    sdk = ROOT / 'build/workspace/flutter/engine/src/flutter/third_party/android_tools/sdk'
    lock = json.loads((ROOT / 'required/android-app-tools.lock.json').read_text())
    for entry in lock['tools']:
        archive = ROOT / 'required' / entry['archive']
        if archive.stat().st_size != entry['bytes'] or digest(archive) != entry['sha256']:
            raise RuntimeError('Android app tools archive changed: ' + entry['id'])
        target = sdk / entry['install']
        with zipfile.ZipFile(archive) as package:
            for item in package.infolist():
                relative = Path(item.filename)
                if relative.is_absolute() or '..' in relative.parts or stat.S_ISLNK(item.external_attr >> 16):
                    raise RuntimeError('Unsafe Android tools ZIP member')
                if entry['prefix']:
                    relative = relative.relative_to(entry['prefix'])
                if item.is_dir(): continue
                path = target / relative
                data = package.read(item)
                if path.is_file():
                    if path.is_symlink() or path.read_bytes() != data:
                        raise RuntimeError('Existing Android app tool differs from official ZIP: ' + str(path))
                else:
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(data)
                mode = item.external_attr >> 16 & 0o777
                if mode: path.chmod(mode)
        metadata = ROOT / 'required' / entry['package_metadata']
        if digest(metadata) != entry['package_metadata_sha256']:
            raise RuntimeError('Android package metadata changed')
        installed = target / 'package.xml'
        if installed.exists() and installed.read_bytes() != metadata.read_bytes():
            raise RuntimeError('Installed Android package metadata changed')
        shutil.copyfile(metadata, installed)
        print('Verified/restored Android app tool:', entry['id'], flush=True)
