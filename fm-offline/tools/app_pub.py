"""Stage an auditable offline application Pub cache from FM/dm authorities."""

import json
from pathlib import Path
import subprocess
from urllib.parse import unquote, urlparse

from import_flutter import ROOT, digest


def metadata():
    lock = ROOT / 'required/app-packages.lock.json'
    entry = next(e for e in json.loads((ROOT / 'required/sources.lock.json').read_text())['sources']
                 if e['id'] == 'flutter-app-pub')
    if digest(lock) != entry['packages_lock_sha256']:
        raise RuntimeError('Application package lock identity changed')
    data = json.loads(lock.read_text())
    if digest(ROOT.parent / 'dm-offline/required/metadata/vendor.json') != data['dm_vendor_sha256']:
        raise RuntimeError('Application dm package authority changed')
    if digest(ROOT.parent / 'dm-offline/required/sources.lock.json') != data['dm_sources_sha256']:
        raise RuntimeError('Application dm source authority changed')
    return data


def apply_overlay(destination, overlay):
    """Verify and patch isolated metadata, avoiding enclosing Git ignore rules."""
    import tempfile
    patch = ROOT / 'required' / overlay['patch']
    if digest(patch) != overlay['sha256']:
        raise RuntimeError('Application metadata overlay checksum mismatch')
    for name, identity in overlay['files'].items():
        if Path(name).is_absolute() or '..' in Path(name).parts:
            raise RuntimeError('Unsafe application metadata overlay path')
        if digest(destination / name) != identity['before_sha256']:
            raise RuntimeError('Unverified application metadata overlay input: ' + name)
    with tempfile.TemporaryDirectory(prefix='fm-pub-metadata-') as temporary:
        fixture = Path(temporary)
        subprocess.run(['git', 'init', '-q', str(fixture)], check=True)
        for name in overlay['files']:
            path = fixture / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes((destination / name).read_bytes())
        command = ['git', '-C', str(fixture), 'apply', '--whitespace=error']
        subprocess.run([*command, '--check', str(patch)], check=True)
        subprocess.run([*command, str(patch)], check=True)
        for name, identity in overlay['files'].items():
            if digest(fixture / name) != identity['after_sha256']:
                raise RuntimeError('Application metadata overlay output mismatch: ' + name)
        for name in overlay['files']:
            (destination / name).write_bytes((fixture / name).read_bytes())


def stage(sdk, copy):
    """Only mutate SDK copies; neither original FM materials nor dm sources."""
    data = metadata()
    flutter = ROOT / 'build/workspace/flutter'
    dart = flutter / 'engine/src/flutter/third_party/dart'
    inputs = ROOT / 'build/resources/flutter-app-packages'
    destination = sdk / 'bin/cache/fm-packages'
    for name, item in data['packages'].items():
        source = inputs / name
        for relative, expected in item['files'].items():
            if digest(source / relative) != expected:
                raise RuntimeError('Application package payload mismatch: ' + name + '/' + relative)
        copy(source, destination / name)
    # These repositories belong to dm even though they aren't in its tool vendor map.
    for name, item in data['dm_source_packages'].items():
        source = dart / item['path']
        if digest(source / 'pubspec.yaml') != item['pubspec_sha256']:
            raise RuntimeError('dm application source metadata mismatch: ' + name)
        copy(source, destination / name)
    # Include lints from the same dm repository, not a second hosted version.
    vendor = json.loads((ROOT.parent / 'dm-offline/required/metadata/vendor.json').read_text())['packages']
    lints = vendor['lints']
    copy(dart / lints['source'] / lints['prefix'], destination / 'lints')
    overlay = data['metadata_overlay']
    apply_overlay(destination, overlay)
    # Use the Dart YAML parser already verified for Tools; no Python YAML dependency.
    config = sdk / 'packages/flutter_tools/.dart_tool/package_config.json'
    # Select from the verified Tools map plus explicit application authorities;
    # unrelated/stale directories must never silently enter the Pub seed.
    packages = {}
    for item in json.loads(config.read_text())['packages']:
        path = (config.parent / unquote(urlparse(item['rootUri']).path)).resolve()
        if path.parent == destination.resolve():
            packages[item['name']] = path
    for name in {*data['packages'], *data['dm_source_packages'], 'lints'}:
        packages[name] = destination / name
    # Local SDK packages are resolved by Pub via the Flutter SDK, not hosted copies.
    decoded = subprocess.check_output([
        str(sdk / 'bin/cache/dart-sdk/bin/dart'), '--packages=' + str(config),
        str(ROOT / 'tools/read_package_yaml.dart')],
        input=json.dumps([(p / 'pubspec.yaml').read_text() for p in packages.values()]).encode())
    specs = dict(zip(packages, json.loads(decoded)))
    for name, spec in specs.items():
        if spec['name'] != name:
            raise RuntimeError('SDK Pub package identity mismatch: ' + name)
    # Recreate the dedicated seed so removed versions cannot survive from earlier assemblies.
    cache = sdk / 'bin/cache/fm-pub-cache'
    if cache.exists():
        import shutil
        shutil.rmtree(cache)
    for name, spec in specs.items():
        version = spec.get('version')
        if version is None:
            continue
        copy(packages[name], cache / 'hosted/pub.dev' / (name + '-' + str(version)))
    report = {'status': 'staged; Pub solve required', 'app_lock_sha256': digest(ROOT / 'required/app-packages.lock.json'),
              'packages': {n: {'version': s.get('version'), 'pubspec_sha256': digest(packages[n] / 'pubspec.yaml')}
                           for n, s in specs.items()},
              'overlays': overlay, 'network': False, 'dm_sources_modified': False}
    (sdk / 'bin/cache/fm-pub-materials.json').write_text(json.dumps(report, indent=2) + '\n')
    return report
