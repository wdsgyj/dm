"""Install and seed the locked Gradle Wrapper distribution without network access."""

import hashlib
import json
from pathlib import Path
import stat
import subprocess
import tempfile
import zipfile

from import_flutter import ROOT, digest


def wrapper_directory(entry):
    # Gradle Wrapper PathAssembler: base36(unsigned MD5(distribution URL)).
    number = int.from_bytes(hashlib.md5(entry['distribution_url'].encode()).digest(), 'big')
    key = ''
    while number:
        number, remainder = divmod(number, 36)
        key = '0123456789abcdefghijklmnopqrstuvwxyz'[remainder] + key
    return Path('wrapper/dists') / f"gradle-{entry['version']}-{entry['type']}" / (key or '0')


def verify_archive(entry):
    archive = ROOT / 'required' / entry['archive']
    if archive.stat().st_size != entry['bytes'] or digest(archive) != entry['sha256']:
        raise RuntimeError('Locked Gradle archive identity mismatch')
    return archive


def _safe_path(name):
    path = Path(name)
    if path.is_absolute() or '..' in path.parts or '\\' in name:
        raise RuntimeError('Unsafe Gradle distribution path: ' + name)
    return path


def _verify_install(home, metadata):
    directory = home / wrapper_directory(metadata['lock'])
    root = directory / ('gradle-' + metadata['lock']['version'])
    expected = metadata['files']
    actual = {p.relative_to(home).as_posix() for p in root.rglob('*') if p.is_file()}
    if actual != set(expected):
        raise RuntimeError('Gradle distribution file inventory mismatch')
    for name, spec in expected.items():
        path = home / _safe_path(name)
        if path.is_symlink() or digest(path) != spec['sha256']:
            raise RuntimeError('Gradle distribution file identity mismatch: ' + name)
        if path.stat().st_mode & 0o777 != spec['mode']:
            raise RuntimeError('Gradle distribution file mode mismatch: ' + name)


def stage_sdk(sdk):
    entry = json.loads((ROOT / 'required/gradle.lock.json').read_text())
    archive = verify_archive(entry)
    cache = sdk / 'bin/cache'
    home = cache / 'fm-gradle-home'
    metadata_path = cache / 'fm-gradle.json'
    if metadata_path.exists():
        metadata = json.loads(metadata_path.read_text())
        if metadata['lock'] != entry:
            raise RuntimeError('SDK Gradle identity changed; inspect its cache before replacing')
        _verify_install(home, metadata)
        (home / wrapper_directory(entry) / (Path(entry['archive']).name + '.ok')).touch()
        return metadata
    relative = wrapper_directory(entry)
    destination = home / relative
    destination.mkdir(parents=True, exist_ok=True)
    root_name = 'gradle-' + entry['version']
    if (destination / root_name).exists():
        raise RuntimeError('Unverified Gradle installation already exists')
    files = {}
    with tempfile.TemporaryDirectory(prefix='fm-gradle-', dir=destination) as temporary:
        temporary = Path(temporary)
        with zipfile.ZipFile(archive) as package:
            for item in package.infolist():
                path = _safe_path(item.filename)
                if not path.parts or path.parts[0] != root_name:
                    raise RuntimeError('Unexpected Gradle archive root')
                if stat.S_ISLNK(item.external_attr >> 16):
                    raise RuntimeError('Unexpected Gradle archive symlink')
                target = temporary / path
                if item.is_dir():
                    target.mkdir(parents=True, exist_ok=True)
                    continue
                if target.exists():
                    raise RuntimeError('Duplicate Gradle archive file')
                target.parent.mkdir(parents=True, exist_ok=True)
                checksum = hashlib.sha256()
                with package.open(item) as source, target.open('wb') as output:
                    for chunk in iter(lambda: source.read(1024 * 1024), b''):
                        checksum.update(chunk)
                        output.write(chunk)
                mode = ((item.external_attr >> 16) & 0o777) or 0o644
                target.chmod(mode)
                name = (relative / path).as_posix()
                files[name] = {'sha256': checksum.hexdigest(), 'mode': mode}
        (temporary / root_name).replace(destination / root_name)
    # Wrapper accepts this exact cached root and marker for the original URL.
    (destination / (Path(entry['archive']).name + '.ok')).touch()
    metadata = {'schema': 1, 'lock': entry, 'files': files,
                'network': 'not-used; verified-local-archive-only'}
    metadata_path.write_text(json.dumps(metadata, indent=2) + '\n')
    return metadata


def seed_wrapper_cache(sdk, home):
    """Seed an explicitly isolated cache from the SDK's verified distribution."""
    metadata = json.loads((sdk / 'bin/cache/fm-gradle.json').read_text())
    source_home = sdk / 'bin/cache/fm-gradle-home'
    _verify_install(source_home, metadata)
    relative = wrapper_directory(metadata['lock'])
    source = source_home / relative / ('gradle-' + metadata['lock']['version'])
    destination = home / relative / source.name
    if destination.exists():
        _verify_install(home, metadata)
    else:
        destination.parent.mkdir(parents=True, exist_ok=True)
        # APFS clones avoid duplicating the distribution's physical storage.
        subprocess.run(['/bin/cp', '-cR', str(source), str(destination)], check=True)
    (destination.parent / (Path(metadata['lock']['archive']).name + '.ok')).touch()
    return metadata
