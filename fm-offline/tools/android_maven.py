"""Verify and stage Android Maven materials and the single custom Engine."""
import json
import os
from pathlib import Path
import shutil
import tarfile
import tempfile

from import_flutter import ROOT, digest


def engine_repository(destination, copy):
    artifact = ROOT / 'build/artifacts/fm_android_release_arm64'
    manifest = json.loads((artifact / 'manifest.json').read_text())
    version = '1.0.0-6b182d2c7585eba26d4edce0f97630effd256c33'
    for name in ('flutter_embedding_release', 'arm64_v8a_release'):
        for suffix in ('jar', 'pom'):
            source = artifact / (name + '.' + suffix)
            if digest(source) != manifest['files'][source.name]['sha256']:
                raise RuntimeError('Engine Maven input changed: ' + source.name)
            copy(source, destination / 'io/flutter' / name / version / (name + '-' + version + '.' + suffix))


def verify_repository(repository, files):
    paths = list(repository.rglob('*'))
    if repository.is_symlink() or any(p.is_symlink() for p in paths):
        raise RuntimeError('Android Maven file identity mismatch: symlink')
    actual = {p.relative_to(repository).as_posix() for p in paths if p.is_file()}
    if actual != set(files):
        raise RuntimeError('Android Maven file inventory mismatch')
    for name, spec in files.items():
        path = repository / name
        if path.is_symlink() or path.stat().st_size != spec['bytes'] or digest(path) != spec['sha256']:
            raise RuntimeError('Android Maven file identity mismatch: ' + name)


def wire_home(home, repository, script):
    directory = home / 'init.d'
    directory.mkdir(parents=True, exist_ok=True)
    (directory / 'fm-repositories.gradle').write_text('gradle.startParameter.offline = true\n' + script)
    paths = {name: os.path.relpath(repository / 'maven', home) for name in ('google', 'central', 'plugins')}
    paths['engine'] = os.path.relpath(repository / 'engine', home)
    (directory / 'fm-repositories.json').write_text(json.dumps(paths, indent=2) + '\n')


def stage_sdk(sdk, copy):
    lock = json.loads((ROOT / 'required/android-maven.lock.json').read_text())
    archive = ROOT / 'required' / lock['archive']
    if archive.stat().st_size != lock['bytes'] or digest(archive) != lock['sha256']:
        raise RuntimeError('Android Maven archive identity mismatch')
    repository = sdk / 'bin/cache/fm-android-maven'
    if not (repository / 'maven').exists():
        repository.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='fm-maven-', dir=repository.parent) as temporary:
            temporary = Path(temporary)
            with tarfile.open(archive) as package:
                members = package.getmembers()
                names = [m.name for m in members]
                if len(names) != len(set(names)) or set(names) != set(lock['files']):
                    raise RuntimeError('Android Maven archive inventory mismatch')
                for member in members:
                    path = Path(member.name)
                    if not member.isfile() or path.is_absolute() or '..' in path.parts or '\\' in member.name:
                        raise RuntimeError('Unsafe Android Maven archive member')
                package.extractall(temporary, filter='data')
            verify_repository(temporary, lock['files'])
            (temporary / 'maven').replace(repository / 'maven')
    verify_repository(repository / 'maven', {n.removeprefix('maven/'): s for n, s in lock['files'].items()})
    engine_repository(repository / 'engine', copy)
    script = (ROOT / 'tools/android_repositories.gradle').read_text()
    copy(ROOT / 'tools/android_repositories.gradle', sdk / 'bin/cache/fm-android-repositories.gradle')
    wire_home(sdk / 'bin/cache/fm-gradle-home', repository, script)
    metadata = {'lock': lock, 'engine_files': {
        p.relative_to(repository / 'engine').as_posix(): {'bytes': p.stat().st_size, 'sha256': digest(p)}
        for p in (repository / 'engine').rglob('*') if p.is_file()},
        'repository_script_sha256': digest(ROOT / 'tools/android_repositories.gradle')}
    (sdk / 'bin/cache/fm-android-maven.json').write_text(json.dumps(metadata, indent=2) + '\n')
    return metadata


def seed_home(sdk, home):
    metadata = json.loads((sdk / 'bin/cache/fm-android-maven.json').read_text())
    repository = sdk / 'bin/cache/fm-android-maven'
    verify_repository(repository / 'maven', {n.removeprefix('maven/'): s for n, s in metadata['lock']['files'].items()})
    verify_repository(repository / 'engine', metadata['engine_files'])
    script = sdk / 'bin/cache/fm-android-repositories.gradle'
    if digest(script) != metadata['repository_script_sha256']:
        raise RuntimeError('Android repository script identity mismatch')
    wire_home(home, repository, script.read_text())
