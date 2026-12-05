"""Offline orchestration regression: no SDK/native compilation is needed."""
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'dm/native/tool'))
import offline_build as build


class CheckpointTests(unittest.TestCase):
    def setUp(self):
        redirect = redirect_stdout(io.StringIO())
        redirect.__enter__()
        self.addCleanup(redirect.__exit__, None, None, None)
        temporary = ROOT / 'build/tmp'
        temporary.mkdir(parents=True, exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(prefix='resume-state-', dir=temporary)
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.state = build.Checkpoints(self.root, True)
        self.calls = 0

    def action(self):
        self.calls += 1
        (self.root / 'product').write_text('good')

    def run_stage(self, inputs=None):
        return self.state.run('unit', inputs or {'source': 1}, ['product'], self.action)

    def test_content_not_timestamp_and_executable_mode(self):
        self.run_stage()
        self.run_stage()
        self.assertEqual(self.calls, 1)
        path = self.root / 'product'
        stat = path.stat()
        path.write_text('evil')
        os.utime(path, ns=(stat.st_atime_ns, stat.st_mtime_ns))
        self.run_stage()
        self.assertEqual(self.calls, 2)
        path.chmod(0o755)
        self.run_stage()
        self.assertEqual(self.calls, 3)
        path.unlink()
        self.run_stage()
        self.assertEqual(self.calls, 4)
        self.run_stage({'source': 2})
        self.assertEqual(self.calls, 5)

    def test_failed_or_interrupted_stage_cannot_reuse_previous_success(self):
        self.run_stage()
        def fail():
            (self.root / 'product').write_text('partial')
            raise RuntimeError('interrupted')
        with self.assertRaisesRegex(RuntimeError, 'interrupted'):
            self.state.run('unit', {'source': 2}, ['product'], fail)
        self.assertFalse(self.state.load('unit')['complete'])
        self.run_stage({'source': 2})
        self.assertEqual((self.root / 'product').read_text(), 'good')

    def test_missing_outputs_bad_receipt_links_and_added_files(self):
        with self.assertRaisesRegex(RuntimeError, 'declared output'):
            self.state.run('missing', {}, ['absent'], lambda: None)
        self.run_stage()
        (self.state.directory / 'unit.json').write_text('{broken')
        self.run_stage()
        self.assertEqual(self.calls, 2)
        folder = self.root / 'folder'
        folder.mkdir()
        (folder / 'link').symlink_to('../product')
        before = build.inventory(self.root, ['folder'])
        (folder / 'link').unlink()
        (folder / 'link').symlink_to('../different')
        self.assertNotEqual(before, build.inventory(self.root, ['folder']))
        before = build.inventory(self.root, ['folder'])
        (folder / 'new').write_text('extra')
        self.assertNotEqual(before, build.inventory(self.root, ['folder']))

    def test_exclusive_build_lock(self):
        with build.build_lock(self.root):
            with self.assertRaisesRegex(RuntimeError, '另一个离线构建'):
                with build.build_lock(self.root):
                    self.fail('Second builder acquired shared output')


class NativeResourceReplacementTests(unittest.TestCase):
    def test_native_preparation_needs_only_stage1_aot_compiler(self):
        import offline_host
        with tempfile.TemporaryDirectory(dir=ROOT / 'build/tmp') as folder:
            root = Path(folder)
            stage1 = root / 'stage1'
            # This host intentionally has no dart run or dartvm capability.
            # Only its AOT compiler can create the maintenance executable.
            stage1.write_text('''#!/bin/sh
set -eu
[ "$1" = dart ] && [ "$2" = compile ] && [ "$3" = exe ] || exit 62
while [ "$1" != -o ]; do shift; done
shift
cat > "$1" <<'PROGRAM'
#!/bin/sh
set -eu
mkdir -p "$1"
printf 'prepared without JIT' > "$1/ready"
PROGRAM
chmod +x "$1"
''')
            stage1.chmod(0o755)
            workspace = root / 'workspace'
            workspace.mkdir()
            destination = root / 'resources'
            with patch.object(offline_host, 'WORK', root / 'native'), \
                 patch.object(offline_host, 'WORKSPACE', workspace), \
                 patch.object(offline_host, 'OUT', root / 'build'), redirect_stdout(io.StringIO()):
                offline_host.prepare_resources(stage1, destination, dict(os.environ))
            self.assertEqual((destination / 'ready').read_text(), 'prepared without JIT')

    def test_command_rebuilds_preserve_hardlinked_bootstrap_inputs(self):
        import rebuild_aot_driver
        import rebuild_jit
        with tempfile.TemporaryDirectory(dir=ROOT / 'build/tmp') as folder:
            root = Path(folder)
            (root / 'required/patches').mkdir(parents=True)
            (root / 'required/sources.lock.json').write_text('locked sources')
            (root / 'required/patches/manifest.json').write_text('locked patches')
            for module, symbol, name, archive in [
                (rebuild_aot_driver, 'dm_dartaotruntime_main', 'dartaotruntime', 'libdartaotruntime-driver.a'),
                (rebuild_jit, 'dm_dartvm_main', 'dartvm', 'libdartvm.a'),
            ]:
                with self.subTest(command=name):
                    base = root / name
                    seed, resources, work = [base / p for p in ['seed', 'resources', 'work']]
                    seed.mkdir(parents=True)
                    resources.mkdir()
                    original = {'native_commands': {symbol: {'archive': archive, 'sha256': 'old'}}}
                    build.save(seed / 'sdk.json', original)
                    (seed / archive).write_bytes(b'locked machine code')
                    for file in ['sdk.json', archive]:
                        os.link(seed / file, resources / file)
                    built = work / 'toolchains/inprocess' / name
                    built.mkdir(parents=True)
                    (built / archive).write_bytes(b'rebuilt command')
                    build.save(built / 'build.json', {'archive_sha256': build.digest(built / archive),
                               'dispatch': 'before-vm-start'})
                    with patch.object(module, 'ROOT', root), \
                         patch.object(module, 'restore_sources', return_value=(work, original, {})), \
                         patch.object(module.subprocess, 'run') as command, redirect_stdout(io.StringIO()):
                        module.rebuild(resources)
                    self.assertEqual((seed / archive).read_bytes(), b'locked machine code')
                    self.assertEqual(json.loads((seed / 'sdk.json').read_text())['native_commands'][symbol]['sha256'], 'old')
                    self.assertEqual((resources / archive).read_bytes(), b'rebuilt command')
                    entry = json.loads((resources / 'sdk.json').read_text())['native_commands'][symbol]
                    self.assertEqual(entry['sha256'], build.digest(resources / archive))
                    if name == 'dartvm':
                        self.assertEqual(Path(command.call_args.kwargs['env']['DM_BOOTSTRAP_DM']),
                                         root / 'build/stages/stage1/dm')
                        self.assertEqual(entry['jit_capabilities'], 1)
                        self.assertEqual(entry['dispatch'], 'before-vm-start')
                    self.assertFalse(work.exists())


class SimulatedBuildTests(unittest.TestCase):
    """Execute the production graph and receipts with small fake tool products."""
    def setUp(self):
        redirect = redirect_stdout(io.StringIO())
        redirect.__enter__()
        self.addCleanup(redirect.__exit__, None, None, None)
        temporary = ROOT / 'build/tmp'
        temporary.mkdir(parents=True, exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(prefix='resume-build-', dir=temporary)
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.calls = []
        self.fail_suite = None
        self.interrupt_publication = False
        self.publications = 0
        for path in ['dm/lib/core.dart', 'dm/bin/main.dart', 'dm/pubspec.yaml',
                     'dm/native/runtime/core/core.cc', 'dm/native/commands/backend.cc',
                     'dm/native/tool/offline_host.py', 'dm/native/tool/offline_build.py',
                     'dm/native/tool/vendor_sources.py', 'dm/native/tool/bootstrap_resources.py',
                     'dm/native/tool/rebuild_core.py', 'dm/native/tool/rebuild_aot_driver.py', 'dm/native/tool/rebuild_jit.py', 'dm/tool/prepare.dart',
                     'dm/tool/sdk_layout.dart', 'dm/tool/dist.dart', 'dm/tool/package.dart',
                     'dm/test/support.dart', 'dm/test/fixtures/app/main.dart',
                     'dm/native/test/host.c', 'required/sources.lock.json',
                     'required/patches/manifest.json', 'required/metadata/vendor.json',
                     'required/tools/bootstrap/dm', 'required/tools/bootstrap/resources.tar.xz',
                     'required/tools/bootstrap/resources.json', 'required/offline.json', 'build.sh']:
            self.write(path, 'original')
        for path in ['source_integrity.py', 'smoke.dart', 'verify_tools.dart', 'verify.dart',
                     'verify_sdk_layout.dart', 'verify_minimal.dart', 'verify_ohos.dart']:
            self.write('dm/test/' + path, 'test source')
        build.save(self.root / 'build/metadata/host-tools.actual.json', {'tools': {'clang': '1'}})

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
        return target

    def run_build(self, resume=True, reuse_native=False):
        build.OfflineBuild(self.root, resume=resume, reuse_native=reuse_native, runner=self.tool).run()

    def tool(self, command):
        command = list(map(str, command))
        if 'dm/native/tool/rebuild_core.py' in command:
            self.calls.append('core')
            self.write('build/resources/rebuilt/runtime.a', 'reused upstream, rebuilt core')
            self.write('build/resources/rebuilt/sdk.json', 'rebuilt')
            self.write('build/metadata/core-rebuild.json', '{}')
            return
        if 'dm/native/tool/offline_host.py' in command:
            stage = command[2]
            self.calls.append(stage)
            if stage == 'vendor':
                self.write('build/vendor/kernel/lib/ast.dart',
                           (self.root / 'required/metadata/vendor.json').read_text())
            elif stage == 'bootstrap':
                self.write('build/resources/bootstrap/sdk.json', 'bootstrap')
            elif stage == 'workspace':
                build.remove(self.root / 'build/workspace')
                shutil.copytree(self.root / 'dm', self.root / 'build/workspace')
                self.write('build/workspace/.dart_tool/package_config.json', '{}')
            elif stage == 'native':
                value = (self.root / 'dm/native/runtime/core/core.cc').read_text()
                self.write('build/resources/rebuilt/runtime.a', value)
                self.write('build/resources/rebuilt/sdk.json', 'rebuilt')
                self.write('build/metadata/source-build.json', '{}')
                self.write('build/native/projects/upstream/dart-sdk-stable/out/cache.o', 'cache')
            return
        if 'run' in command and 'build' in command:
            out = command[command.index('-o') + 1]
            self.calls.append(Path(out).name)
            content = (self.root / 'dm/lib/core.dart').read_text()
            self.write(out + '/dm', content)
            self.write(out + '/dm.manifest.json', '{}')
            self.write(command[command.index('-sdk') + 1] + '/resources.dm', 'derived cache')
            return
        if 'build/workspace/tool/sdk_layout.dart' in command:
            self.calls.append('sdk')
            content = (self.root / 'build/stages/stage2/dm').read_text()
            self.write('build/sdk/bin/dm', content)
            self.write('build/sdk/sdk.json', '{}')
            self.write('build/metadata/sdk/record.json', '{}')
            build.save(self.root / 'build/sdk/layout.json', {
                'files': {p: build.digest(self.root / 'build/sdk' / p) for p in ('bin/dm', 'sdk.json')}})
            return
        if 'build/workspace/tool/dist.dart' in command:
            self.calls.append('publish')
            self.publications += 1
            relative = f'dist/publication-{self.publications}/dart-sdk'
            destination = self.root / relative
            layout = build.read(self.root / 'build/sdk/layout.json')
            for name in layout['files']:
                target = destination / name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(self.root / 'build/sdk' / name, target)
            token = command[command.index('--build-input-sha256') + 1]
            product = command[command.index('--product-input-sha256') + 1]
            build.save(destination / 'package.json', {'files': layout['files']})
            build.save(self.root / 'build/metadata/publication.json', {
                'sdk': relative, 'build_input_sha256': token, 'product_input_sha256': product,
                'package_sha256': build.digest(destination / 'package.json')})
            build.remove(self.root / 'build/sdk')
            if self.interrupt_publication:
                raise RuntimeError('interrupted publication caller')
            return
        if 'dm/test/source_integrity.py' in command:
            suite = 'source'
        elif 'discover' in command:
            suite = 'patches'
        else:
            suite = Path(command[command.index('--out') + 1]).name
        self.calls.append('test:' + suite)
        if suite == self.fail_suite:
            raise RuntimeError('test failed: ' + suite)
        if suite not in ('source', 'patches'):
            self.write(f'build/tests/default/{suite}/verification.json', '{"complete":true}')

    def test_successful_resume_has_no_compilation_or_duplicate_publication(self):
        self.run_build()
        self.assertEqual(self.publications, 1)
        self.assertFalse((self.root / 'build/sdk').exists())
        self.assertFalse((self.root / 'build/native/projects/upstream/dart-sdk-stable/out').exists())
        self.calls.clear()
        self.run_build()
        self.assertEqual(self.calls, ['test:source'])
        self.assertEqual(self.publications, 1)
        self.assertFalse((self.root / 'build/sdk').exists())

    def test_aot_failure_resumes_only_failed_and_later_groups(self):
        self.fail_suite = 'aot'
        with self.assertRaisesRegex(RuntimeError, 'test failed: aot'):
            self.run_build()
        self.assertTrue((self.root / 'build/native/projects/upstream/dart-sdk-stable/out/cache.o').exists())
        self.assertFalse(build.read(self.root / 'build/tests/default/verification.json')['complete'])
        self.fail_suite = None
        self.calls.clear()
        self.run_build()
        self.assertEqual(self.calls, ['test:source', 'test:aot', 'test:layout', 'test:minimal', 'test:ohos', 'publish'])

    def test_only_aot_source_change_reuses_all_compilation_and_other_tests(self):
        self.run_build()
        self.write('dm/test/verify.dart', 'fixed aot test')
        self.calls.clear()
        self.run_build()
        self.assertEqual(self.calls, ['workspace', 'test:source', 'test:aot', 'publish'])

    def test_dart_source_invalidates_compilers_but_not_native_runtime(self):
        self.run_build()
        self.write('dm/lib/core.dart', 'new implementation')
        self.calls.clear()
        self.run_build()
        self.assertIn('stage1', self.calls)
        self.assertIn('stage2', self.calls)
        self.assertIn('sdk', self.calls)
        self.assertNotIn('native', self.calls)
        self.assertEqual(len([c for c in self.calls if c.startswith('test:')]), 8)

    def test_native_inputs_and_host_changes_invalidate_correct_stages(self):
        self.run_build()
        self.write('dm/native/runtime/core/core.cc', 'changed core')
        self.calls.clear()
        self.run_build()
        self.assertIn('native', self.calls)
        self.assertNotIn('stage1', self.calls)
        build.save(self.root / 'build/metadata/host-tools.actual.json', {'tools': {'clang': '2'}})
        self.calls.clear()
        self.run_build()
        self.assertTrue({'stage1', 'native', 'stage2', 'sdk'} <= set(self.calls))

    def test_reuse_native_mode_has_separate_receipt_and_can_resume(self):
        self.run_build()
        self.calls.clear()
        self.run_build(reuse_native=True)
        self.assertIn('core', self.calls)
        self.assertNotIn('native', self.calls)
        self.calls.clear()
        self.run_build(reuse_native=True)
        self.assertEqual(self.calls, ['test:source'])

    def test_aot_driver_builder_changes_invalidate_native_receipt(self):
        for reuse in [False, True]:
            with self.subTest(reuse_native=reuse):
                self.run_build(reuse_native=reuse)
                path = self.root / 'dm/native/tool/rebuild_aot_driver.py'
                path.write_text(path.read_text() + '\n# new driver implementation\n')
                self.calls.clear()
                self.run_build(reuse_native=reuse)
                self.assertIn('core' if reuse else 'native', self.calls)
                self.calls.clear()
                self.run_build(reuse_native=reuse)
                self.assertEqual(self.calls, ['test:source'])

    def test_jit_builder_changes_invalidate_native_receipt(self):
        for reuse in [False, True]:
            with self.subTest(reuse_native=reuse):
                self.run_build(reuse_native=reuse)
                path = self.root / 'dm/native/tool/rebuild_jit.py'
                path.write_text(path.read_text() + '\n# new JIT implementation\n')
                self.calls.clear()
                self.run_build(reuse_native=reuse)
                self.assertIn('core' if reuse else 'native', self.calls)
                self.calls.clear()
                self.run_build(reuse_native=reuse)
                self.assertEqual(self.calls, ['test:source'])

    def test_test_output_corruption_rebuilds_only_its_group(self):
        self.run_build()
        self.write('build/tests/default/aot/verification.json', 'corrupt')
        self.calls.clear()
        self.run_build()
        self.assertEqual(self.calls, ['test:source', 'test:aot'])

    def test_vendor_and_workspace_damage_repaired_without_recompiling_dm(self):
        self.run_build()
        self.write('build/vendor/kernel/lib/ast.dart', 'damaged dependency')
        self.write('build/workspace/lib/core.dart', 'damaged workspace')
        self.calls.clear()
        self.run_build()
        self.assertEqual(self.calls, ['vendor', 'workspace', 'test:source'])

    def test_changed_vendor_sources_invalidate_both_compiler_stages(self):
        self.run_build()
        self.write('required/metadata/vendor.json', 'updated dependency source')
        self.calls.clear()
        self.run_build()
        self.assertTrue({'vendor', 'workspace', 'stage1', 'native', 'stage2', 'sdk'} <= set(self.calls))

    def test_published_file_corruption_cannot_be_reused(self):
        self.run_build()
        self.write('dist/publication-1/dart-sdk/bin/dm', 'corrupt')
        self.calls.clear()
        self.run_build()
        self.assertIn('sdk', self.calls)
        self.assertIn('publish', self.calls)
        self.assertEqual(self.publications, 2)

    def test_publication_interruption_uses_durable_receipt(self):
        self.interrupt_publication = True
        with self.assertRaisesRegex(RuntimeError, 'interrupted publication'):
            self.run_build()
        self.assertFalse((self.root / 'build/sdk').exists())
        self.interrupt_publication = False
        self.calls.clear()
        self.run_build()
        self.assertEqual(self.calls, ['test:source'])
        self.assertEqual(self.publications, 1)

    def test_interrupted_publication_with_unindexed_file_is_not_trusted(self):
        self.interrupt_publication = True
        with self.assertRaisesRegex(RuntimeError, 'interrupted publication'):
            self.run_build()
        self.write('dist/publication-1/dart-sdk/extra', 'unindexed')
        self.interrupt_publication = False
        self.calls.clear()
        self.run_build()
        self.assertIn('sdk', self.calls)
        self.assertIn('publish', self.calls)
        self.assertEqual(self.publications, 2)

    def test_missing_sdk_evidence_rebuilds_product_without_native_recompile(self):
        self.run_build()
        build.remove(self.root / 'build/metadata/sdk')
        self.calls.clear()
        self.run_build()
        self.assertIn('sdk', self.calls)
        self.assertNotIn('native', self.calls)
        self.assertNotIn('stage1', self.calls)

    def test_default_groups_match_the_dart_test_runner(self):
        text = (ROOT / 'dm/test/run.dart').read_text()
        for suite in build.DEFAULT_SUITES:
            self.assertIn("'" + suite + "'", text.split('final args =')[0])


@unittest.skipUnless(os.environ.get('DM_RESUME_TEST_SDK'), 'Set DM_RESUME_TEST_SDK for real AOT stage checks')
class RealStageTests(unittest.TestCase):
    def test_real_aot_output_reused_then_rebuilt_for_content_change(self):
        temporary = ROOT / 'build/tmp'
        temporary.mkdir(parents=True, exist_ok=True)
        sdk = Path(os.environ['DM_RESUME_TEST_SDK']).resolve()
        log = ROOT / 'build/tests/offline-resume/real-build.log'
        log.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='resume-real-', dir=temporary) as folder, log.open('w') as stream:
            root = Path(folder)
            project = root / 'project'
            (project / 'bin').mkdir(parents=True)
            (project / 'pubspec.yaml').write_text(
                'name: resume_real\nenvironment:\n  sdk: ^3.14.0\nexecutables:\n  hello: hello\n')
            source = project / 'bin/hello.dart'
            source.write_text("void main() { print('resume-v1'); }\n")
            subprocess.run([str(sdk / 'bin/dm'), 'dart', 'pub', 'get', '--offline'], cwd=project,
                           stdout=stream, stderr=subprocess.STDOUT, check=True)
            state = build.Checkpoints(root, True)
            compiled = 0
            def action():
                nonlocal compiled
                compiled += 1
                subprocess.run([str(sdk / 'bin/dm'), 'run', 'build', '-C', str(project),
                                '-o', str(root / 'product')], cwd=root,
                               stdout=stream, stderr=subprocess.STDOUT, check=True)
            def compile_once():
                state.run('real-aot', build.inventory(root, ['project'], source=True),
                          ['product'], action, clean=['product'])
            compile_once()
            executable = root / 'product/hello'
            first = build.digest(executable)
            self.assertEqual(subprocess.check_output([str(executable)], text=True).strip(), 'resume-v1')
            compile_once()
            self.assertEqual(compiled, 1)
            self.assertEqual(build.digest(executable), first)
            stat = source.stat()
            source.write_text(source.read_text().replace('v1', 'v2'))
            os.utime(source, ns=(stat.st_atime_ns, stat.st_mtime_ns))
            compile_once()
            self.assertEqual(compiled, 2)
            self.assertEqual(subprocess.check_output([str(executable)], text=True).strip(), 'resume-v2')


if __name__ == '__main__':
    unittest.main()
