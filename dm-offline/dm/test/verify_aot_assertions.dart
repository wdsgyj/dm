// R03: test actual Product AOT assertions, including child isolates. The dm
// product API remains restrictive; enabling asserts is an original-tool option.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dm/build.dart';
import 'package:dm/src/util.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final sdk = p.dirname(p.dirname(dm));
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new directory in build/');
  }
  Directory(out).createSync(recursive: true);
  final environment = {
    'HOME': p.join(out, 'home'),
    'DART_DATA_HOME': p.join(out, 'data'),
    'PUB_CACHE': p.join(out, 'pub-cache'),
    'TMPDIR': p.join(out, 'tmp/'),
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_VM_OPTIONS': '',
  };
  Directory(environment['HOME']!).createSync();
  Directory(environment['TMPDIR']!).createSync();
  final sandbox = File(p.join(out, 'offline.sb'))
    ..writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');
  final checks = <Map<String, dynamic>>[];

  void record(String name, Object evidence) {
    checks.add({'name': name, 'passed': true, 'evidence': evidence});
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': hashFile(dm),
      'baseline': 'Locked upstream gen_kernel/gen_snapshot CLI and Product runtime; not an independent SDK binary',
      'checks': checks,
    });
  }

  Future<String> run(
    List<String> argv, {
    int expected = 0,
    String? contains,
    String? cwd,
    Map<String, String> extraEnvironment = const {},
  }) async {
    final process = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox.path, ...argv],
      workingDirectory: cwd ?? out,
      environment: {...environment, ...extraEnvironment},
    );
    final output = process.stdout.transform(utf8.decoder).join();
    final errors = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(minutes: 3),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final text = '${await output}${await errors}';
    final log = '${checks.length}.log';
    File(p.join(out, log)).writeAsStringSync(text);
    if (code != expected || (contains != null && !text.contains(contains))) {
      fail(
        'AOT assertions check failed ($code, expected $expected): $argv\n$text',
      );
    }
    record(argv.join(' '), {
      'exit_code': code,
      'log': log,
      'contains': contains,
    });
    return text;
  }

  final project = Directory(p.join(out, 'package with spaces'))..createSync();
  File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(
    jsonEncode({
      'name': 'r03_assertions',
      'version': '1.0.0',
      'environment': {'sdk': '^3.14.0'},
      'executables': {'r03-assertions': 'main'},
    }),
  );
  final source = File(p.join(project.path, 'bin/main.dart'))
    ..parent.createSync();
  source.writeAsStringSync(r'''
import 'dart:isolate';
int touches = 0;
bool touch() { touches++; return true; }
int child() { assert(touch()); return touches; }
void childFailure() { assert(false, 'R03_CHILD_ASSERT'); }
Future<void> main(List<String> args) async {
  assert(touch());
  print('ASSERTS=$touches CHILD=${await Isolate.run(child)} PRODUCT=${const bool.fromEnvironment('dart.vm.product')}');
  if (args.contains('fail-root')) assert(false, 'R03_ROOT_ASSERT');
  if (args.contains('fail-child')) await Isolate.run(childFailure);
  if (args.contains('fail-async')) {
    await Future<void>(() { assert(false, 'R03_ASYNC_ASSERT'); });
  }
  if (args.contains('catch')) {
    try { assert(false, 'R03_CAUGHT_ASSERT'); }
    on AssertionError { print('CAUGHT=AssertionError'); return; }
    print('CAUGHT=none');
  }
  print('R03_DONE');
}
''');
  await run([dm, 'dart', 'pub', 'get', '--offline'], cwd: project.path);
  final packages = p.join(project.path, '.dart_tool/package_config.json');
  final platform = p.join(sdk, 'lib/_internal/vm_platform_product.dill');

  List<String> runner(String kind, String binary) =>
      kind == 'exe' ? [binary] : [dm, 'dartaotruntime', binary];

  Future<void> checkProgram(List<String> command, bool enabled) async {
    await run(
      command,
      contains:
          'ASSERTS=${enabled ? 1 : 0} CHILD=${enabled ? 1 : 0} PRODUCT=true',
    );
    await run([
      ...command,
      'catch',
    ], contains: enabled ? 'CAUGHT=AssertionError' : 'CAUGHT=none');
    for (final mode in ['root', 'child', 'async']) {
      await run(
        [...command, 'fail-$mode'],
        expected: enabled ? 255 : 0,
        contains: enabled ? 'R03_${mode.toUpperCase()}_ASSERT' : 'R03_DONE',
      );
    }
  }

  // Source-based upstream baseline: both helpers forward --enable-asserts.
  // Running the snapshot itself needs no runtime enable flag.
  final kernel = p.join(out, 'assertions.dill');
  final reference = p.join(out, 'upstream.aot');
  await run([
    dm,
    'gen_kernel',
    '--platform=$platform',
    '--aot',
    '--enable-asserts',
    '-Ddart.vm.product=true',
    '--packages=$packages',
    '--output=$kernel',
    source.path,
  ]);
  await run([
    dm,
    'gen_snapshot',
    '--snapshot-kind=app-aot-elf',
    '--elf=$reference',
    '--enable-asserts',
    kernel,
  ]);
  await checkProgram([dm, 'dartaotruntime', reference], true);

  for (final kind in ['aot-snapshot', 'exe']) {
    // Toggle on and back off at the same output to detect stale policy/output.
    final output = p.join(out, '$kind output');
    for (final enabled in [false, true, false]) {
      await run([
        dm,
        'dart',
        'compile',
        kind,
        '--packages=$packages',
        if (enabled) '--enable-asserts',
        '-o',
        output,
        source.path,
      ]);
      await checkProgram(runner(kind, output), enabled);
    }
  }

  // Build CLI shares the same compatibility compiler. Test the real bundle,
  // not just its parser, and ensure installed tools retain the default off.
  final bundle = p.join(out, 'cli bundle');
  final bundled = p.join(bundle, 'bundle/bin/main');
  for (final enabled in [true, false]) {
    await run([
      dm,
      'dart',
      'build',
      'cli',
      if (enabled) '--enable-asserts',
      '-o',
      bundle,
    ], cwd: project.path);
    await checkProgram([bundled], enabled);
  }
  await run([dm, 'dart', 'install', project.path]);
  await checkProgram([
    p.join(environment['DART_DATA_HOME']!, 'install/bin/r03-assertions'),
  ], false);
  await run([dm, 'dart', 'uninstall', 'r03_assertions']);

  // Cross-compile both Android modes with the existing Release runtime. This
  // verifies target integration; device execution is a separate check.
  for (final enabled in [false, true]) {
    final output = p.join(out, 'android-$enabled');
    await run([
      dm,
      'dart',
      'compile',
      'exe',
      '--target-os=android',
      '--target-arch=arm64',
      if (enabled) '--enable-asserts',
      '--packages=$packages',
      '-o',
      output,
      source.path,
    ]);
    final header = File(output).openSync();
    final bytes = header.readSync(20);
    header.closeSync();
    if (bytes.length != 20 ||
        bytes[0] != 0x7f ||
        bytes[1] != 0x45 ||
        bytes[4] != 2 ||
        bytes[18] != 183 ||
        bytes[19] != 0) {
      fail('Expected Android arm64 ELF');
    }
    record('Android arm64 ELF asserts=$enabled', output);
  }
  await run([
    dm,
    'dart',
    'build',
    'cli',
    '--target-os=android',
    '--target-arch=arm64',
    '--enable-asserts',
    '-o',
    p.join(out, 'android cli'),
  ], cwd: project.path);

  // A precompiled non-AOT Kernel retains assert nodes. Assert support must also
  // work when the original source has been removed before the AOT step.
  final fromKernel = p.join(out, 'input with asserts.dill');
  await run([
    dm,
    'gen_kernel',
    '--platform=$platform',
    '--no-aot',
    '--enable-asserts',
    '-Ddart.vm.product=true',
    '--packages=$packages',
    '--output=$fromKernel',
    source.path,
  ]);
  source.renameSync('${source.path}.removed');
  for (final kind in ['aot-snapshot', 'exe']) {
    final output = p.join(out, '$kind from kernel');
    await run([
      dm,
      'dart',
      'compile',
      kind,
      '--enable-asserts',
      '--packages=$packages',
      '-o',
      output,
      fromKernel,
    ]);
    await checkProgram(runner(kind, output), true);
  }

  // dm product flags remain forbidden in both public API layers.
  for (final request in [
    BuildRequest(kernelFlags: ['--enable-asserts']),
    BuildRequest(snapshotFlags: ['--enable-asserts']),
  ]) {
    var rejected = false;
    try {
      request.validate();
    } catch (error) {
      rejected = '$error'.contains('managed');
    }
    if (!rejected) fail('Public dm policy was weakened');
    record(
      'public dm API rejects assertion flags',
      request.kernelFlags + request.snapshotFlags,
    );
  }
  final product = p.join(out, 'dm product');
  final productSource = File(p.join(project.path, 'bin/main.dart.removed'));
  // Public build() is intentionally used here, including validation and the
  // unchanged dm runtime's configuration rejection.
  final resources = Resources.open(executablePath: dm);
  final dmInput = File(p.join(out, 'dm-product.dart'))
    ..writeAsStringSync(productSource.readAsStringSync());
  try {
    final result = await build(
      BuildRequest(
        inputFile: dmInput.path,
        packages: packages,
        outputDirectory: p.join(out, 'dm-build'),
        outputName: 'product',
        obfuscate: false,
        retainAnalysis: false,
        reportProgress: false,
      ),
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(outputFile: product),
      resources: resources,
    );
    if (result.artifacts.length != 1) fail('Missing dm product artifact');
    await checkProgram([product], false);
    await run(
      [product],
      expected: 255,
      contains: 'configuration rejected',
      extraEnvironment: {'DART_VM_OPTIONS': '--enable-asserts'},
    );
    final manifest = readJson(result.artifacts.single.manifestPath);
    if (manifest['asserts'] != false) fail('dm product metadata changed');
    record('dm product manifest assertions disabled', manifest['asserts']);
  } finally {
    resources.close();
  }

  Directory(environment['TMPDIR']!).deleteSync(recursive: true);
  final report = readJson(p.join(out, 'verification.json'))
    ..['complete'] = true;
  saveJson(p.join(out, 'verification.json'), report);
  print('DM_AOT_ASSERTIONS_PASS ${checks.length} checks');
}
