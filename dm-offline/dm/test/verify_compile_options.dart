// R02: original compile options must reach the upstream compilers, while the
// public dm build API retains product policy. No independent SDK is required.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dm/build.dart';
import 'package:dm/src/util.dart';
import 'package:kernel/kernel.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new directory in build/');
  }
  Directory(out).createSync(recursive: true);
  final sdk = p.dirname(p.dirname(dm));
  final checks = <Map<String, dynamic>>[];
  final environment = {
    'HOME': p.join(out, 'home'),
    'DART_DATA_HOME': p.join(out, 'data'),
    'PUB_CACHE': p.join(out, 'pub-cache'),
    'TMPDIR': p.join(out, 'tmp/'),
    'DART_SUPPRESS_ANALYTICS': 'true',
  };
  Directory(environment['HOME']!).createSync();
  Directory(environment['TMPDIR']!).createSync();
  final sandbox = File(p.join(out, 'offline.sb'))
    ..writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');

  void record(String name, Object evidence) {
    checks.add({'name': name, 'passed': true, 'evidence': evidence});
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': hashFile(dm),
      'baseline': 'Locked dart2native helpers argv, linked upstream compilers; not an independent SDK binary',
      'checks': checks,
    });
  }

  Future<String> run(List<String> argv, {bool success = true}) async {
    final process = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox.path, ...argv],
      workingDirectory: out,
      environment: environment,
    );
    final output = process.stdout.transform(utf8.decoder).join();
    final errors = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(minutes: 2),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final text = '${await output}${await errors}';
    File(p.join(out, '${checks.length}.log')).writeAsStringSync(text);
    if ((success ? code != 0 : code == 0 || code == -999) ||
        text.contains('managed by dmr build') ||
        text.contains('Invalid or managed definition')) {
      fail('Original compile check failed ($code): $argv\n$text');
    }
    record(argv.join(' '), {'exit_code': code, 'output': text});
    return text;
  }

  final source = File(p.join(out, 'caller with spaces.dart'))
    ..writeAsStringSync(r'''
const productProbe = bool.fromEnvironment('dart.vm.product');
const valueProbe = String.fromEnvironment('dart.vm.r02');
void main() { print('R02=$productProbe/$valueProbe'); }
''');
  final packages = File(p.join(out, 'packages.json'))
    ..writeAsStringSync('{"configVersion":2,"packages":[]}');
  final platform = p.join(out, 'caller platform.dill');
  Link(platform)
      .createSync(p.join(sdk, 'lib/_internal/vm_platform_product.dill'));

  Map<String, Object> constants(String path) {
    final component = loadComponentFromBytes(File(path).readAsBytesSync());
    final library = component.libraries.singleWhere(
      (l) => l.importUri == source.uri,
    );
    return {
      for (final field in library.fields)
        if (field.name.text == 'productProbe' ||
            field.name.text == 'valueProbe')
          field.name.text:
              switch ((field.initializer as ConstantExpression).constant) {
                BoolConstant(:final value) => value,
                StringConstant(:final value) => value,
                final other => throw StateError('Unexpected constant: $other'),
              },
    };
  }

  // Source baseline: argv order from locked dart2native.generateKernelHelper.
  // Run the linked raw upstream CFE without any original-compile adapter.
  final baseline = p.join(out, 'baseline.dill');
  await run([
    dm,
    'gen_kernel',
    '--platform=$platform',
    '-Ddart.vm.product=true',
    '-Ddart.vm.product=false',
    '-Ddart.vm.r02=direct',
    '--packages=${packages.path}',
    '--output=$baseline',
    '--invocation-modes=compile',
    '--verbosity=all',
    source.path,
  ]);
  final expected = constants(baseline);
  if (expected['productProbe'] != false || expected['valueProbe'] != 'direct') {
    fail('Bad upstream CFE baseline: $expected');
  }
  record('upstream Kernel constants', expected);

  Future<void> execute(String kind, String path, String expected) async {
    final output = await run([
      if (kind == 'exe')
        path
      else ...[
        dm,
        kind == 'aot-snapshot' ? 'dartaotruntime' : 'dart',
        if (kind == 'kernel' || kind == 'jit-snapshot') 'run',
        path,
      ],
    ]);
    if (!output.contains('R02=$expected'))
      fail('Options did not affect $kind: $output');
  }

  for (final kind in ['kernel', 'jit-snapshot', 'aot-snapshot', 'exe']) {
    final output = p.join(out, '$kind-direct');
    await run([
      dm,
      'dart',
      'compile',
      kind,
      '--packages=${packages.path}',
      '-Ddart.vm.product=true',
      '-Ddart.vm.product=false',
      '-Ddart.vm.r02=first',
      '-Ddart.vm.r02=direct',
      '-o',
      output,
      source.path,
    ]);
    if (kind == 'kernel' &&
        jsonEncode(constants(output)) != jsonEncode(expected)) {
      fail('Adapter Kernel differs from raw upstream CFE');
    }
    await execute(kind, output, 'false/direct');
  }

  // Cover generic frontend flags formerly blocked by the dmr validator, their
  // actual last-wins semantics, both CLI and extra definitions, and all three
  // original formats that expose extra-gen-kernel-options.
  for (final kind in ['kernel', 'aot-snapshot', 'exe']) {
    final output = p.join(out, '$kind-extra');
    final debug = p.join(out, '$kind-extra.dwarf');
    await run([
      dm,
      'dart',
      'compile',
      kind,
      '-Ddart.vm.product=true',
      '-Ddart.vm.r02=outer',
      '--packages=${packages.path}',
      '--extra-gen-kernel-options=--platform=$platform',
      '--extra-gen-kernel-options=--packages=${packages.path}',
      '--extra-gen-kernel-options=--target-os=macos',
      '--extra-gen-kernel-options=--no-embed-sources',
      '--extra-gen-kernel-options=-Ddart.vm.product=false',
      '--extra-gen-kernel-options=-Ddart.vm.r02=extra',
      if (kind != 'kernel') ...[
        '--save-debugging-info=${p.join(out, '$kind-unused.dwarf')}',
        '--extra-gen-snapshot-options=--save-debugging-info=$debug',
        '--extra-gen-snapshot-options=--strip',
        '--extra-gen-snapshot-options=--dwarf-stack-traces',
        '--extra-gen-snapshot-options=--optimization_counter_threshold=50',
      ],
      '-o',
      output,
      source.path,
    ]);
    await execute(kind, output, 'false/extra');
    if (kind != 'kernel') {
      if (!File(debug).existsSync() || File(debug).lengthSync() == 0) {
        fail('Backend extra option did not write debug data for $kind');
      }
      if (File(p.join(out, '$kind-unused.dwarf')).existsSync()) {
        fail('Backend debugging output override ignored');
      }
      record('backend debugging output $kind', File(debug).lengthSync());
    }
  }

  final obfuscated = p.join(out, 'obfuscated.exe');
  final obfuscationMap = p.join(out, 'obfuscation.json');
  await run([
    dm,
    'dart',
    'compile',
    'exe',
    '--packages=${packages.path}',
    '--extra-gen-snapshot-options=--obfuscate,--save-obfuscation-map=$obfuscationMap',
    '-o',
    obfuscated,
    source.path,
  ]);
  await execute('exe', obfuscated, 'true/');
  if (jsonDecode(File(obfuscationMap).readAsStringSync()) is! List) {
    fail('Original backend options lost executable artifact bookkeeping');
  }
  record('exe obfuscation output', obfuscationMap);

  // Kernel keeps the upstream mirrors switch; this does not claim the host
  // Product JIT supports executing mirrors (R11).
  final mirrors = File(p.join(out, 'mirrors.dart'))
    ..writeAsStringSync(
      "import 'dart:mirrors'; void main() { print(currentMirrorSystem()); }",
    );
  await run([
    dm,
    'dart',
    'compile',
    'kernel',
    '--packages=${packages.path}',
    '--extra-gen-kernel-options=--support-mirrors',
    '-o',
    p.join(out, 'mirrors.dill'),
    mirrors.path,
  ]);
  await run([
    dm,
    'dart',
    'compile',
    'kernel',
    '--packages=${packages.path}',
    '-o',
    p.join(out, 'mirrors-default.dill'),
    mirrors.path,
  ]);
  for (final kind in ['aot-snapshot', 'exe']) {
    final error = await run([
      dm,
      'dart',
      'compile',
      kind,
      '--packages=${packages.path}',
      '--extra-gen-kernel-options=--support-mirrors',
      '-o',
      p.join(out, '$kind-mirrors'),
      source.path,
    ], success: false);
    if (!error.contains('--support-mirrors option cannot be used with --aot')) {
      fail('Upstream AOT incompatibility was lost: $error');
    }
  }
  final noMirrors = await run([
    dm,
    'dart',
    'compile',
    'kernel',
    '--packages=${packages.path}',
    '--extra-gen-kernel-options=--no-support-mirrors',
    '-o',
    p.join(out, 'no-mirrors.dill'),
    mirrors.path,
  ], success: false);
  if (!noMirrors.contains('dart:mirrors'))
    fail('Missing upstream mirrors error');

  final redirectedKernel = p.join(out, 'redirected.dill');
  final unusedKernel = p.join(out, 'unused.dill');
  await run([
    dm,
    'dart',
    'compile',
    'kernel',
    '--packages=${packages.path}',
    '--extra-gen-kernel-options=--output=$redirectedKernel',
    '-o',
    unusedKernel,
    source.path,
  ]);
  if (File(unusedKernel).existsSync()) fail('Frontend output override ignored');
  await execute('kernel', redirectedKernel, 'true/');

  // The backend's explicit output overrides its default, just as in the
  // upstream helper. This catches reordered/silently overridden extra flags.
  final redirected = p.join(out, 'redirected.aot');
  final unused = p.join(out, 'unused.aot');
  await run([
    dm,
    'dart',
    'compile',
    'aot-snapshot',
    '--packages=${packages.path}',
    '--extra-gen-snapshot-options=--elf=$redirected',
    '-o',
    unused,
    source.path,
  ]);
  if (File(unused).existsSync()) fail('Backend output override ignored');
  await execute('aot-snapshot', redirected, 'true/');

  for (final kind in ['kernel', 'aot-snapshot', 'exe']) {
    final missing = p.join(out, 'caller-missing.dill');
    final error = await run([
      dm,
      'dart',
      'compile',
      kind,
      '--packages=${packages.path}',
      '--extra-gen-kernel-options=--platform=$missing',
      '-o',
      p.join(out, '$kind-missing'),
      source.path,
    ], success: false);
    if (!error.contains('caller-missing.dill'))
      fail('Caller platform was ignored');
  }
  for (final kind in ['aot-snapshot', 'exe']) {
    final error = await run([
      dm,
      'dart',
      'compile',
      kind,
      '--packages=${packages.path}',
      '--extra-gen-snapshot-options=--r02-invalid-backend-option',
      '-o',
      p.join(out, '$kind-invalid'),
      source.path,
    ], success: false);
    if (!error.contains('r02_invalid_backend_option'))
      fail('Backend error lost');
  }

  // Exercise the public build() entry too: a CLI-only fix must not weaken dm.
  final resources = Resources.open(executablePath: dm);
  try {
    for (final request in [
      BuildRequest(
        inputFile: source.path,
        packages: packages.path,
        defines: {'dart.vm.product': 'true'},
      ),
      BuildRequest(
        inputFile: source.path,
        packages: packages.path,
        kernelFlags: ['--platform=$platform'],
      ),
      BuildRequest(
        inputFile: source.path,
        packages: packages.path,
        snapshotFlags: ['--no-strip'],
      ),
    ]) {
      var rejected = false;
      try {
        await build(
          request,
          behavior: MainBehavior(),
          emitter: ExecutableEmitter(),
          resources: resources,
        );
      } catch (error) {
        rejected = '$error'.contains('managed');
      }
      if (!rejected) fail('Public dm build policy weakened');
      record(
        'public dm build rejects managed options',
        request.effectiveKernelFlags + request.snapshotFlags,
      );
    }
  } finally {
    resources.close();
  }
  // Diagnostic directories from deliberate failures belong to this test only.
  Directory(environment['TMPDIR']!).deleteSync(recursive: true);
  final report = readJson(p.join(out, 'verification.json'))
    ..['complete'] = true;
  saveJson(p.join(out, 'verification.json'), report);
  print('DM_COMPILE_OPTIONS_PASS ${checks.length} checks');
}
