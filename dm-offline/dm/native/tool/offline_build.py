#!/usr/bin/env python3
"""Content-checked checkpoints for the offline SDK build, never a fetch path."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

from host_preflight import HostToolsError

ROOT = Path(__file__).resolve().parents[3]
DEFAULT_SUITES = ('source', 'patches', 'smoke', 'tools', 'aot', 'layout', 'minimal', 'ohos')
IGNORED = {'.DS_Store', '__pycache__', '.dart_tool', 'pubspec.lock'}


def read(path):
    try:
        value = json.loads(path.read_text())
        return value if isinstance(value, dict) else None
    except (OSError, ValueError):
        return None


def save(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix('.json.tmp')
    temporary.write_text(json.dumps(value, ensure_ascii=False, indent=2) + '\n')
    temporary.replace(path)


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def inventory(root, paths, *, source=False, exclude=()):
    """Exact file content, executable bits and link targets; never use mtimes."""
    result = {}

    def visit(path):
        name = path.relative_to(root).as_posix()
        # pack() writes these derived caches while compiling later stages. They
        # are regenerated before a bundle build, never accepted as trusted input.
        if name in ('build/resources/bootstrap/resources.dm', 'build/resources/rebuilt/resources.dm'):
            return
        if name in exclude or source and (path.name in IGNORED or path.name.startswith('._')):
            return
        if path.is_symlink():
            result[name] = {'link': os.readlink(path)}
        elif path.is_dir():
            result[name] = {'directory': True}
            for child in sorted(path.iterdir()):
                visit(child)
        elif path.is_file():
            result[name] = {'sha256': digest(path), 'executable': path.stat().st_mode & 0o111}
        else:
            result[name] = {'missing': True}

    for path in paths:
        visit(root / path)
    return result


def remove(path):
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.exists():
        shutil.rmtree(path)


class Checkpoints:
    def __init__(self, root, resume):
        self.root, self.resume = Path(root), resume
        self.directory = self.root / 'build/metadata/resume'

    def load(self, name):
        return read(self.directory / (name + '.json'))

    def run(self, name, inputs, outputs, action, *, clean=(), source=False, force=False, probe=None):
        token = fingerprint(inputs)
        previous = self.load(name)
        reason = '没有可用记录'
        if self.resume and previous and previous.get('schema') == 1 and previous.get('complete') is True:
            if previous.get('input_sha256') != token:
                reason = '输入已变化'
            elif previous.get('outputs') != (probe() if probe else inventory(self.root, outputs, source=source)):
                reason = '产物缺失或已变化'
            elif not force:
                print(f'DM_RESUME_REUSE {name}', flush=True)
                return previous
        if force:
            reason = '每次重新检查'
        print(f'DM_RESUME_BUILD {name}: {reason}', flush=True)
        record = {'schema': 1, 'complete': False, 'input_sha256': token, 'inputs': inputs}
        # Invalidate before touching outputs. Interrupted/failed work is never a hit.
        save(self.directory / (name + '.json'), record)
        for path in clean:
            remove(self.root / path)
        action()
        actual = inventory(self.root, outputs, source=source)
        if any(value.get('missing') for value in actual.values()):
            raise RuntimeError('Stage did not produce its declared output: ' + name)
        record.update(complete=True, outputs=actual)
        save(self.directory / (name + '.json'), record)
        return record


@contextmanager
def build_lock(root):
    path = root / 'build/metadata/resume/build.lock'
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open('a') as stream:
        try:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('另一个离线构建正在使用 build/，请等待它结束。') from None
        try:
            yield
        finally:
            fcntl.flock(stream, fcntl.LOCK_UN)


class OfflineBuild:
    def __init__(self, root, *, resume=False, reuse_native=False, runner=None):
        self.root = Path(root)
        self.state = Checkpoints(self.root, resume)
        self.reuse_native = reuse_native
        self.runner = runner or self.execute
        self.host = read(self.root / 'build/metadata/host-tools.actual.json') or {}
        self.host = {key: self.host.get(key) for key in ('policy', 'mode', 'tools')}
        self.environment = {key: os.environ.get(key) for key in (
            'DEVELOPER_DIR', 'MACOSX_DEPLOYMENT_TARGET', 'SDKROOT', 'DM_LLVM_BIN',
            'ANDROID_NDK_HOME', 'ANDROID_NDK_ROOT', 'ANDROID_HOME', 'ANDROID_SDK_ROOT',
            'OHOS_NATIVE_HOME', 'OHOS_NDK_HOME', 'DM_OHOS_SDK', 'CC', 'CXX',
            'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'PATH')}

    def execute(self, command):
        environment = dict(os.environ, DM_RESUME_NATIVE='1' if self.state.resume else '0',
                           DART_DATA_HOME=str(self.root / 'build/cache/dart-data'),
                           ANALYZER_STATE_LOCATION_OVERRIDE=str(self.root / 'build/cache/analyzer-state'))
        subprocess.run(list(map(str, command)), cwd=self.root, env=environment, check=True)

    def inputs(self, paths, **extra):
        return {'files': inventory(self.root, paths, source=True), **extra}

    def host_command(self, name, *args):
        self.runner([sys.executable, 'dm/native/tool/offline_host.py', name, *args])

    def dart(self, executable, script, *args):
        self.runner([executable, 'dart', 'run',
                     '--packages=build/workspace/.dart_tool/package_config.json', script, *args])

    def compile_sources(self):
        paths = ['dm/bin', 'dm/lib', 'dm/pubspec.yaml', 'dm/packages']
        files = inventory(self.root, paths, source=True)
        # Package docs and tests are staged in workspace but do not compile into dm.
        return {path: value for path, value in files.items()
                if not path.startswith('dm/packages/') or '/lib/' in path
                or path.endswith('/pubspec.yaml')}

    def prepare(self):
        common = ['required/sources.lock.json', 'required/patches', 'required/metadata/vendor.json']
        self.state.run('vendor', self.inputs(common + ['dm/native/tool/vendor_sources.py']),
                       ['build/vendor'], lambda: self.host_command('vendor'), source=True)
        self.state.run('bootstrap', self.inputs([
            'required/tools/bootstrap/resources.tar.xz', 'required/tools/bootstrap/resources.json',
            'dm/native/tool/bootstrap_resources.py', 'dm/native/tool/offline_host.py',
            'dm/native/runtime/core/include/internal/dm_session.h']), ['build/resources/bootstrap'],
            lambda: self.host_command('bootstrap'))
        self.state.run('workspace', self.inputs(['dm', 'dm/native/tool/offline_host.py',
                                                 'required/metadata/vendor.json']),
                       ['build/workspace', 'build/workspace/.dart_tool/package_config.json'],
                       lambda: self.host_command('workspace', '--prepared'), source=True)

    def compile_stage(self, name, executable, resources):
        output = f'build/stages/{name}'
        command = [executable, 'run', 'build', '-C', 'build/workspace', '-target', 'macos-arm64',
                   '-o', output, '-buildmode', 'exe', '-bundle-sdk', '-sdk', resources]
        inputs = self.inputs([executable, resources, 'build/vendor'], sources=self.compile_sources(), host=self.host,
                             environment=self.environment, command=command)
        def action():
            remove(self.root / resources / 'resources.dm')
            self.runner(command)
        return self.state.run(name, inputs, [output], action, clean=[output])

    def native(self):
        inputs = self.inputs(['dm/native/commands', 'dm/native/runtime',
                              'dm/native/tool/offline_host.py', 'dm/native/tool/rebuild_core.py',
                              'dm/native/tool/rebuild_aot_driver.py', 'dm/native/tool/rebuild_jit.py',
                              'required/patches', 'required/sources.lock.json', 'required/metadata/vendor.json',
                              'dm/tool/prepare.dart', 'dm/lib/src/sdk_platforms.dart',
                              'dm/lib/src/compiler.dart', 'dm/lib/src/util.dart',
                              'dm/lib/src/ohos_toolchain.dart', 'dm/packages/dm_build/lib'],
                             host=self.host, environment=self.environment, reuse_native=self.reuse_native)
        proof = 'core-rebuild' if self.reuse_native else 'source-build'
        def action():
            if self.reuse_native:
                self.runner([sys.executable, 'dm/native/tool/rebuild_core.py'])
            else:
                self.host_command('native')
        # Runtime and command archives in resources are the reusable products;
        # Ninja object trees are deliberately not part of the success receipt.
        return self.state.run('native', inputs,
                              ['build/resources/rebuilt', f'build/metadata/{proof}.json'], action)

    def product_inputs(self):
        return self.inputs(['build/stages/stage2/dm', 'build/resources/rebuilt',
                            'dm/tool/sdk_layout.dart', 'build/vendor'],
                           sources=self.compile_sources(), host=self.host, environment=self.environment)

    def publication_receipt(self):
        receipt = read(self.root / 'build/metadata/resume/published.json')
        durable = read(self.root / 'build/metadata/publication.json')
        if durable and (not receipt or durable.get('sdk') != receipt.get('sdk')):
            relative = durable.get('sdk')
            if not isinstance(relative, str):
                return None
            sdk = self.root / relative
            if not sdk.resolve().is_relative_to(self.root / 'dist') or sdk.is_symlink():
                return None
            metadata = read(sdk / 'package.json')
            actual = inventory(self.root, [relative])
            actual_files = {name[len(relative) + 1:] for name, value in actual.items()
                            if not value.get('directory')}
            if (metadata and isinstance(metadata.get('files'), dict)
                    and digest(sdk / 'package.json') == durable.get('package_sha256')
                    and actual_files == set(metadata['files']) | {'package.json'}
                    and all((sdk / name).is_file() and digest(sdk / name) == value
                            for name, value in metadata['files'].items())):
                receipt = {'sdk': durable['sdk'], 'input_sha256': durable.get('build_input_sha256'),
                           'product_input_sha256': durable.get('product_input_sha256'),
                           'outputs': actual}
        if receipt:
            relative = receipt.get('sdk')
            if (not isinstance(relative, str) or not (self.root / relative).resolve().is_relative_to(self.root / 'dist')
                    or (self.root / relative).is_symlink()):
                return None
        return receipt

    def restore_product(self, inputs, previous):
        """A publication removes build/sdk. Restore its exact files without recompiling."""
        receipt = self.publication_receipt()
        layout_file = self.root / 'build/metadata/resume/product-layout.json'
        layout = read(layout_file)
        if not self.state.resume or not receipt or receipt.get('product_input_sha256') != fingerprint(inputs) or not layout:
            return False
        evidence = {path: value for path, value in (previous or {}).get('outputs', {}).items()
                    if path == 'build/metadata/sdk' or path.startswith('build/metadata/sdk/')}
        if not evidence or evidence != inventory(self.root, ['build/metadata/sdk']):
            return False
        published = self.root / receipt['sdk']
        if receipt.get('outputs') != inventory(self.root, [receipt['sdk']]):
            return False
        expected = layout['files']
        if any(not (published / path).is_file() or digest(published / path) != value
               for path, value in expected.items()):
            return False
        print('DM_RESUME_RESTORE sdk: 从已发布 SDK 恢复待验收目录，无需编译', flush=True)
        destination = self.root / 'build/sdk'
        remove(destination)
        for path in expected:
            target = destination / path
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(published / path, target)
        shutil.copy2(layout_file, destination / 'layout.json')
        return True

    def product_inventory(self, inputs, previous):
        actual = inventory(self.root, ['build/sdk', 'build/metadata/sdk'])
        if (self.root / 'build/sdk').exists() or not previous or not previous.get('outputs'):
            return actual
        receipt = self.publication_receipt()
        if not receipt or receipt.get('product_input_sha256') != fingerprint(inputs):
            return actual
        published = inventory(self.root, [receipt['sdk']])
        if published != receipt.get('outputs'):
            return actual
        # The package uses package.json; preserve the original layout separately.
        layout_path = 'build/metadata/resume/product-layout.json'
        layout = inventory(self.root, [layout_path])[layout_path]
        for path in previous['outputs']:
            if path == 'build/sdk/layout.json':
                actual[path] = layout
            elif path == 'build/sdk' or path.startswith('build/sdk/'):
                actual[path] = published.get(receipt['sdk'] + path[len('build/sdk'):], {'missing': True})
        return actual

    def require_product(self, record):
        if not (self.root / 'build/sdk').exists() and not self.restore_product(self.product_inputs(), record):
            raise RuntimeError('已发布 SDK 或其组装记录发生变化，请重新运行 --resume 校验并重建。')

    def product(self):
        inputs = self.product_inputs()
        previous = self.state.load('sdk')
        def action():
            if not self.restore_product(inputs, previous):
                remove(self.root / 'build/metadata/sdk')
                self.dart('build/stages/stage2/dm', 'build/workspace/tool/sdk_layout.dart',
                          '--dm', 'build/stages/stage2/dm', '--out', 'build/sdk',
                          '--evidence-out', 'build/metadata/sdk')
            shutil.copy2(self.root / 'build/sdk/layout.json',
                         self.root / 'build/metadata/resume/product-layout.json')
        record = self.state.run('sdk', inputs, ['build/sdk', 'build/metadata/sdk'], action,
                                clean=['build/sdk'], probe=lambda: self.product_inventory(inputs, previous))
        return record

    def suite_sources(self, suite):
        common = ['dm/test/support.dart', 'dm/test/fixtures', 'dm/native/test']
        if suite == 'source':
            return ['dm', 'required/offline.json', 'required/sources.lock.json', 'required/patches', 'build.sh']
        if suite == 'patches':
            return ['dm/native', 'required/patches', 'required/metadata', 'required/offline.json'] + [
                str(path.relative_to(self.root)) for path in (self.root / 'dm/test').glob('*.py')]
        if suite == 'tools':
            return common + ['dm/test/verify_runtime_initialization.py', 'dm/test/verify_extension_api.py'] + [str(path.relative_to(self.root)) for path in (self.root / 'dm/test').glob('*.dart')
                             if path.name not in ('verify.dart', 'run.dart')]
        scripts = {'smoke': 'smoke.dart', 'aot': 'verify.dart', 'layout': 'verify_sdk_layout.dart',
                   'minimal': 'verify_minimal.dart', 'ohos': 'verify_ohos.dart'}
        pending = [self.root / 'dm/test' / scripts[suite]]
        seen = set()
        # Follow local helper imports. Dynamic child test calls are included by tools above.
        while pending:
            path = pending.pop()
            if path in seen:
                continue
            seen.add(path)
            if path.is_file():
                for uri in re.findall(r"(?:import|export|part)\s+['\"]([^'\"]+)['\"]", path.read_text()):
                    if ':' not in uri:
                        pending.append((path.parent / uri).resolve())
        return common + [str(path.relative_to(self.root)) for path in seen] + (
            ['required/tools/bootstrap/dm'] if suite == 'minimal' else [])

    def test_command(self, suite):
        scripts = {'smoke': 'smoke.dart', 'tools': 'verify_tools.dart', 'aot': 'verify.dart',
                   'layout': 'verify_sdk_layout.dart', 'minimal': 'verify_minimal.dart', 'ohos': 'verify_ohos.dart'}
        if suite == 'source':
            return [sys.executable, '-B', 'dm/test/source_integrity.py']
        if suite == 'patches':
            return [sys.executable, '-B', '-m', 'unittest', 'discover', '-s', 'dm/test', '-p', '*.py']
        command = ['build/sdk/bin/dm', 'dart', 'run',
                   '--packages=build/workspace/.dart_tool/package_config.json', 'dm/test/' + scripts[suite]]
        if suite == 'layout':
            command += ['--sdk', 'build/sdk']
        elif suite == 'minimal':
            command += ['--seed', 'required/tools/bootstrap/dm']
        else:
            command += ['--dm', 'build/sdk/bin/dm']
        command += ['--out', 'build/tests/default/' + suite]
        if suite == 'ohos' and os.environ.get('DM_OHOS_SDK', '').strip():
            command += ['--ohos-sdk', os.environ['DM_OHOS_SDK']]
        return command

    def tests(self, sdk_record):
        checks = []
        product_hash = fingerprint(sdk_record['outputs'])
        # Invalidate publication eligibility before starting any checks.
        path = self.root / 'build/tests/default/verification.json'
        def report(complete=False):
            save(path, {'complete': complete, 'dm_sha256': sdk_record['outputs']['build/sdk/bin/dm']['sha256'], 'checks': checks})
        report()
        for suite in DEFAULT_SUITES:
            command = self.test_command(suite)
            inputs = self.inputs(self.suite_sources(suite) + ['dm/native/tool/offline_build.py'], sdk=product_hash, host=self.host,
                                 environment=self.environment, command=command)
            outputs = [] if suite in ('source', 'patches') else ['build/tests/default/' + suite]
            def action():
                if suite not in ('source', 'patches'):
                    self.require_product(sdk_record)
                self.runner(command)
            self.state.run('tests/' + suite, inputs, outputs, action,
                           clean=outputs, force=suite == 'source')
            checks.append({'suite': suite, 'command': command, 'exit_code': 0, 'passed': True})
            report()
        report(True)
        print(f'DM_TESTS_PASS {len(checks)} suites', flush=True)

    def publication_inputs(self, sdk_record):
        return self.inputs(['required/offline.json', 'required/sources.lock.json',
                            'dm/tool/dist.dart', 'dm/tool/package.dart', 'build/tests/default/verification.json'],
                           product_input_sha256=sdk_record['input_sha256'],
                           tests={name: self.state.load('tests/' + name)['input_sha256'] for name in DEFAULT_SUITES})

    def published(self, inputs):
        previous = self.publication_receipt()
        return (self.state.resume and previous and previous.get('input_sha256') == fingerprint(inputs)
                and previous.get('outputs') == inventory(self.root, [previous['sdk']]))

    def publish(self, sdk_record):
        inputs = self.publication_inputs(sdk_record)
        if self.published(inputs):
            print('DM_RESUME_REUSE publish', flush=True)
            remove(self.root / 'build/sdk')
        else:
            self.require_product(sdk_record)
            self.dart('build/sdk/bin/dm', 'build/workspace/tool/dist.dart',
                      '--resources', 'build/resources/rebuilt', '--verification', 'build/tests/default',
                      '--build-input-sha256', fingerprint(inputs),
                      '--product-input-sha256', sdk_record['input_sha256'])
            published = read(self.root / 'build/metadata/publication.json')
            if not published or not (self.root / published['sdk'] / 'package.json').is_file():
                raise RuntimeError('Publication did not produce its receipt')
            save(self.root / 'build/metadata/resume/published.json', {
                'input_sha256': fingerprint(inputs), 'product_input_sha256': sdk_record['input_sha256'],
                'sdk': published['sdk'], 'outputs': inventory(self.root, [published['sdk']])})
        # Only a fully accepted and published SDK releases expensive native objects.
        remove(self.root / 'build/native/projects/upstream/dart-sdk-stable/out')
        remove(self.root / 'build/native/work')
        for path in (self.root / 'build/native/toolchains/inprocess').rglob('*.o'):
            path.unlink()
        for path in ('bootstrap', 'rebuilt'):
            remove(self.root / 'build/resources' / path / 'resources.dm')

    def run(self):
        self.prepare()
        self.compile_stage('stage1', 'required/tools/bootstrap/dm', 'build/resources/bootstrap')
        self.native()
        self.compile_stage('stage2', 'build/stages/stage1/dm', 'build/resources/rebuilt')
        sdk = self.product()
        self.tests(sdk)
        self.publish(sdk)
        print('DM_OFFLINE_BUILD_PASS', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--resume', action='store_true')
    parser.add_argument('--reuse-native', action='store_true')
    version_options = parser.add_mutually_exclusive_group()
    version_options.add_argument('--skip-version-check', action='store_true', help='跳过在线稳定版检查')
    version_options.add_argument('--check-version', action='store_true', help='只检查官方最新稳定版，不构建')
    args = parser.parse_args()
    from stable_version import check as check_version
    if args.check_version:
        check_version(ROOT)
        return
    with build_lock(ROOT):
        check_version(ROOT, skip=args.skip_version_check)
        from offline_host import check
        check(args.reuse_native)
        OfflineBuild(ROOT, resume=args.resume, reuse_native=args.reuse_native).run()


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        print('构建已中断；阶段记录和中间文件已保留，可运行 ./build.sh --resume 继续。', file=sys.stderr)
        sys.exit(130)
    except (HostToolsError, OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print('离线构建失败：' + str(error), file=sys.stderr)
        sys.exit(1)
