#!/usr/bin/env python3
"""Regression checks for patch application using only locked offline inputs."""
import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import sys
import tarfile
import tempfile
import unittest

ROOT = next(parent for parent in Path(__file__).resolve().parents
            if (parent / 'build.sh').is_file() and (parent / 'required').is_dir())
PROJECT = ROOT / 'dm'
REQUIRED = ROOT / 'required'
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('dm_upstream_patches', REQUIRED / 'patches/upstream_patches.py')
patches = importlib.util.module_from_spec(spec)
spec.loader.exec_module(patches)

class PatchTests(unittest.TestCase):
    def setUp(self):
        temporary = ROOT / 'build/tmp'
        temporary.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(prefix='dm-patch-test-', dir=temporary)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / 'source'
        self.path = self.source / 'src/tools/wasm-opt.cpp'
        self.path.parent.mkdir(parents=True)
        lock = json.loads((REQUIRED / 'sources.lock.json').read_text())
        self.sources = lock['sources']
        entry = next(s for s in self.sources if s['id'] == 'third_party/binaryen/src')
        self.revision = entry['revision']
        archive = REQUIRED / entry['archive']
        self.assertEqual(patches.digest(archive), entry['sha256'])
        with tarfile.open(archive) as package:
            member = next(m for m in package if m.name.removeprefix('./') == 'src/tools/wasm-opt.cpp')
            self.original = package.extractfile(member).read()
        self.path.write_bytes(self.original)

    def test_apply_repeat_and_preserve_input(self):
        patches.validate_sources(self.sources)
        patches.prepare('binaryen', self.source, revision=self.revision)
        out = self.root / 'generated'
        for _ in range(2):
            patches.prepare('binaryen', self.source, revision=self.revision, output=out)
        expected = self.original.decode().replace('flush_and_quick_exit(0);', 'return 0;')
        expected = expected.replace('    return 0;\n    return 0;', '    return 0;')
        self.assertEqual((out / 'src/tools/wasm-opt.cpp').read_text(), expected)
        self.assertEqual(self.path.read_bytes(), self.original)

    def test_embedded_dartdev_patch_preserves_locked_source(self):
        source = self.root / 'dart-sdk'
        overlay = self.root / 'dart-overlay'
        component = patches.manifest()['components']['dart-sdk']
        names = {name for patch in component['patches'] for name in patch['files']}
        self.assertEqual(len(names), 16)
        # R14: DocCommand uses the exact locked executeGuarded entry again.
        self.assertNotIn('pkg/dartdev/lib/src/commands/doc.dart', names)
        archive = next(s for s in self.sources if s['id'] == 'dart-sdk')
        with tarfile.open(REQUIRED / archive['archive']) as package:
            for member in package:
                if member.name in names:
                    target = source / member.name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(package.extractfile(member).read())
        before = {name: patches.digest(source / name) for name in names}
        patches.prepare('dart-sdk', source, revision=component['revision'], output=overlay)
        for patch in component['patches']:
            for name, hashes in patch['files'].items():
                self.assertEqual(patches.digest(source / name), before[name])
                self.assertEqual(patches.digest(overlay / name), hashes['after_sha256'])

        kernel = (overlay / 'pkg/dart2native/lib/dart2native.dart').read_text()
        self.assertIn('Future<ProcessResult> Function(String, List<String>)? embeddedKernelProcessRunner;', kernel)
        self.assertIn('embeddedKernelProcessRunner?.call(sdk.dartAotRuntime, args) ??', kernel)
        self.assertIn('Process.run(sdk.dartAotRuntime, args);', kernel)

        compile = (overlay / 'pkg/dartdev/lib/src/commands/compile.dart').read_text()
        self.assertIn('static Future<int> Function(List<String>)? embeddedRunner;', compile)
        self.assertIn('embeddedRunner?.call(buildArgs) ??', compile)
        self.assertIn('runProcess([sdk.dartvm, ...buildArgs])', compile)

        ddc = (overlay / 'pkg/dev_compiler/lib/src/command/command.dart').read_text()
        self.assertIn('String? embeddedSdkPath;', ddc)
        self.assertIn('if (resolvedExecutable == null && embeddedSdkPath != null)', ddc)
        self.assertIn("var resolvedExecutable = Platform.environment['resolvedExecutable'];", ddc)
        self.assertIn('librarySpecPath ??= defaultLibrarySpecPath;', ddc)

        # DAP retains original behavior without a host and for customTool.
        adapter = (overlay / 'pkg/dap_adapters/lib/src/adapters/dart.dart').read_text()
        self.assertIn('static List<String> embeddedExecutableArguments = const [];', adapter)
        for name in ['dart_cli_adapter.dart', 'dart_test_adapter.dart']:
            text = (overlay / 'pkg/dap_adapters/lib/src/adapters' / name).read_text()
            self.assertIn('if (args.customTool == null) ...DartDebugAdapter.embeddedExecutableArguments,', text)

    def test_ohos_native_patch_preserves_locked_source(self):
        component = patches.manifest()['components']['dart-runtime']
        source = self.root / 'runtime-source'
        overlay = self.root / 'runtime-overlay'
        names = {name for patch in component['patches'] for name in patch['files']}
        entry = next(s for s in self.sources if s['id'] == 'dart-sdk')
        with tarfile.open(REQUIRED / entry['archive']) as package:
            for member in package:
                if member.name in names:
                    target = source / member.name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(package.extractfile(member).read())
        before = {name: patches.digest(source / name) for name in names}
        patches.prepare('dart-runtime', source, revision=component['revision'], output=overlay)
        for patch in component['patches']:
            for name, hashes in patch['files'].items():
                self.assertEqual(patches.digest(source / name), before[name])
                self.assertEqual(patches.digest(overlay / name), hashes['after_sha256'])
        cxx_config = 'build/secondary/third_party/libcxx/config/__config_site'
        self.assertIn('#define _LIBCPP_ABI_NAMESPACE __fl', (overlay / cxx_config).read_text())
        self.assertIn('#define _LIBCPP_ABI_NAMESPACE _d', (source / cxx_config).read_text())
        config = (overlay / 'build/config/compiler/BUILD.gn').read_text()
        self.assertIn('--target=aarch64-linux-ohos', config)
        self.assertIn('"-fPIC"', config)
        self.assertIn('_LIBCPP_HAS_MUSL_LIBC', config)

    def test_wrong_revision(self):
        with self.assertRaisesRegex(RuntimeError, 'revision mismatch'):
            patches.prepare('binaryen', self.source, revision='wrong')

    def test_linked_aot_driver_patch_is_optional_and_preserves_source(self):
        component = patches.manifest()['components']['dart-aot-driver']
        source = self.root / 'aot-source'
        overlay = self.root / 'aot-overlay'
        name = 'runtime/bin/main_impl.cc'
        archive = next(s for s in self.sources if s['id'] == 'dart-sdk')
        with tarfile.open(REQUIRED / archive['archive']) as package:
            target = source / name
            target.parent.mkdir(parents=True)
            target.write_bytes(package.extractfile(name).read())
        original = target.read_bytes()
        patches.validate_sources(self.sources)
        patches.prepare('dart-aot-driver', source,
                        revision=component['revision'], output=overlay)
        self.assertEqual(target.read_bytes(), original)
        output = (overlay / name).read_text()
        self.assertIn('bool (*dm_linked_aot_snapshot)', output)
        self.assertIn('    nullptr;', output)
        self.assertIn('dm_linked_aot_snapshot != nullptr', output)
        self.assertIn('vm_run_app_snapshot = true;', output)
        # The fallback still uses the upstream snapshot reader; flags and VM
        # startup are not replaced by the optional static-buffer callback.
        self.assertIn('Snapshot::TryReadAppSnapshot(script_name, force_load_from_memory)', output)
        self.assertEqual(output.count('Dart_SetVMFlags('), original.decode().count('Dart_SetVMFlags('))

    def test_source_drift_publishes_nothing(self):
        self.path.write_bytes(self.original + b'\n// changed\n')
        with self.assertRaisesRegex(RuntimeError, 'checksum mismatch'):
            patches.prepare('binaryen', self.source, revision=self.revision, output=self.root / 'generated')
        self.assertFalse((self.root / 'generated').exists())

    def test_already_patched(self):
        out = self.root / 'generated'
        patches.prepare('binaryen', self.source, revision=self.revision, output=out)
        with self.assertRaisesRegex(RuntimeError, 'checksum mismatch'):
            patches.prepare('binaryen', out, revision=self.revision)

    def test_no_in_place_output(self):
        with self.assertRaisesRegex(RuntimeError, 'outside the upstream'):
            patches.prepare('binaryen', self.source, revision=self.revision, output=self.source / 'generated')

    def test_tampered_patch(self):
        copied = self.root / 'relocated patches'
        shutil.copytree(REQUIRED / 'patches', copied, ignore=shutil.ignore_patterns('__pycache__'))
        changed = copied / 'binaryen/0001-return-from-successful-wasm-opt.patch'
        changed.write_bytes(changed.read_bytes() + b'\n')
        original_here = patches.HERE
        try:
            patches.HERE = copied
            with self.assertRaisesRegex(RuntimeError, 'Patch checksum mismatch'):
                patches.manifest()
        finally:
            patches.HERE = original_here

    def test_source_lock_baseline(self):
        next(s for s in self.sources if s['id'] == 'dart-sdk')['revision'] = 'wrong'
        with self.assertRaisesRegex(RuntimeError, 'baseline differs'):
            patches.validate_sources(self.sources)

    def test_native_layout_stages_all_maintenance_inputs(self):
        spec = importlib.util.spec_from_file_location('dm_offline_layout', PROJECT / 'native/tool/offline_host.py')
        host = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(host)
        host.WORK = self.root / 'native build'
        host.stage_native_sources()
        pairs = [('commands', 'projects/dm/native'), ('runtime', 'projects/runtime'), ('upstream', 'docs/upstream')]
        for source, destination in pairs:
            for path in (PROJECT / 'native' / source).rglob('*'):
                if path.is_file():
                    staged = host.WORK / destination / path.relative_to(PROJECT / 'native' / source)
                    self.assertEqual(path.read_bytes(), staged.read_bytes())
        self.assertEqual((REQUIRED / 'patches/manifest.json').read_bytes(),
                         (host.WORK / 'projects/patches/manifest.json').read_bytes())

    def test_resume_identity_includes_patches_and_bridge(self):
        spec = importlib.util.spec_from_file_location('dm_offline_host', PROJECT / 'native/tool/offline_host.py')
        host = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(host)
        project = self.root / 'relocated offline'
        for folder in ['required/patches', 'dm/native']:
            shutil.copytree(ROOT / folder, project / folder, ignore=shutil.ignore_patterns('__pycache__'))
        host.ROOT = project
        identity = host.native_inputs()
        for relative in ['required/patches/README.md', 'dm/native/commands/backend.cc']:
            file = project / relative
            original = file.read_bytes()
            file.write_bytes(original + b'\n')
            self.assertNotEqual(identity, host.native_inputs())
            file.write_bytes(original)
        added = project / 'required/patches/new.patch'
        added.write_text('new')
        self.assertNotEqual(identity, host.native_inputs())
        added.unlink()
        self.assertEqual(identity, host.native_inputs())

if __name__ == '__main__':
    unittest.main()
