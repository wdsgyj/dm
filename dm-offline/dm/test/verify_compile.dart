// Exercise compiler artifacts, not only command help or output-file existence.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).absolute.path;
  final out = Directory(args['out']).absolute..createSync(recursive: true);
  final sandbox = p.join(out.path, 'no-helper-exec.sb');
  File(sandbox).writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');
  final dmHash = hashFile(dm);
  final checks = <Map<String, dynamic>>[];

  Future<String> run(
    List<String> args, {
    int expected = 0,
    String? contains,
  }) async {
    final child = await Process.start('/usr/bin/sandbox-exec', [
      '-f',
      sandbox,
      dm,
      ...args,
    ], workingDirectory: out.path);
    final output = child.stdout.transform(utf8.decoder).join();
    final error = child.stderr.transform(utf8.decoder).join();
    await child.stdin.close();
    final code = await child.exitCode.timeout(
      const Duration(minutes: 2),
      onTimeout: () {
        child.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final text = '${await output}${await error}';
    final passed =
        code == expected && (contains == null || text.contains(contains));
    final log = '${checks.length}.log';
    File(p.join(out.path, log)).writeAsStringSync(text);
    checks.add({
      'arguments': args,
      'exit_code': code,
      'expected': expected,
      'passed': passed,
      'log': log,
    });
    saveJson(p.join(out.path, 'verification.json'), {
      'complete': false,
      'dm_sha256': dmHash,
      'baseline_kind': 'artifact-execution',
      'baseline': 'Artifact execution and current SDK capability; upstream source comparisons are separate suites',
      'checks': checks,
    });
    if (!passed) fail('Compile check failed: $args (exit $code)\n$text');
    return text;
  }

  for (final args in [
    <String>[],
    ['--help'],
  ]) {
    await run(
      ['dart', 'compile', ...args],
      expected: args.isEmpty ? 64 : 0,
      contains: 'jit-snapshot',
    );
  }
  await run(['dart', 'help', 'compile'], contains: 'aot-snapshot');
  await run(['dart', 'help', 'compile', 'kernel'], contains: 'embed-sources');
  await run(['dart', 'compile', 'unknown'], expected: 64);
  for (final kind in [
    'kernel',
    'jit-snapshot',
    'aot-snapshot',
    'exe',
    'js',
    'js-dev',
    'wasm',
  ]) {
    await run([
      'dart',
      'compile',
      kind,
      if (kind == 'js-dev') ...['-o', 'help.js'],
      '--help',
    ]);
    await run([
      'dart',
      'compile',
      kind,
      '--unknown-compiler-option',
    ], expected: kind == 'js' ? 1 : 64);
  }
  final source = File(p.join(out.path, 'entry with spaces 中文.dart'));
  source.writeAsStringSync(
    "import 'dart:io';\nvoid main(List<String> args) { assert(args.isEmpty || args.first != 'assert'); print('VALUE=\${const String.fromEnvironment('VALUE')} ARGS=\$args'); if (args.isNotEmpty && args.first == 'exit') exitCode = 17; }\n",
  );
  final kernel = '${source.path}.dill',
      jit = '${source.path}.jit',
      aot = '${source.path}.aot';
  final dep = p.join(out.path, 'dependencies.d');
  await run([
    'dart',
    'compile',
    'kernel',
    '-DVALUE=kernel',
    '--depfile=$dep',
    '-o',
    kernel,
    source.path,
  ]);
  await run([
    'dart',
    'run',
    kernel,
    '',
    'space value',
    '中文',
  ], contains: 'VALUE=kernel ARGS=[, space value, 中文]');
  final withoutSources = p.join(out.path, 'without-sources.dill');
  await run([
    'dart',
    'compile',
    'kernel',
    '--no-embed-sources',
    '-o',
    withoutSources,
    source.path,
  ]);
  if (File(withoutSources).lengthSync() >= File(kernel).lengthSync())
    fail('Kernel embed-sources switch had no effect');
  await run([
    'dart',
    'compile',
    'kernel',
    '-o',
    p.join(out.path, 'from-kernel.dill'),
    kernel,
  ]);
  await run([
    'dart',
    'run',
    p.join(out.path, 'from-kernel.dill'),
  ], contains: 'VALUE=kernel');
  if (!File(dep).readAsStringSync().contains('entry'))
    fail('Kernel dependency file missing source');
  await run([
    'dart',
    'compile',
    'kernel',
    '--no-link-platform',
    '--no-embed-sources',
    '-o',
    p.join(out.path, 'unlinked.dill'),
    source.path,
  ]);
  if (File(p.join(out.path, 'unlinked.dill')).lengthSync() >=
      File(kernel).lengthSync())
    fail('Unlinked Kernel unexpectedly includes platform');
  await run([
    'dart',
    'compile',
    'aot-snapshot',
    '-DVALUE=aot',
    '-S',
    p.join(out.path, 'aot.debug'),
    '--depfile=$dep',
    '-o',
    aot,
    source.path,
  ]);
  await run(
    ['dartaotruntime', aot, 'exit'],
    expected: 17,
    contains: 'VALUE=aot',
  );
  if (!File(p.join(out.path, 'aot.debug')).existsSync())
    fail('AOT debug info missing');
  await run([
    'dart',
    'compile',
    'aot-snapshot',
    '-o',
    p.join(out.path, 'from-kernel.aot'),
    kernel,
  ]);
  await run([
    'dartaotruntime',
    p.join(out.path, 'from-kernel.aot'),
  ], contains: 'VALUE=kernel');
  await run([
    'dart',
    'compile',
    'jit-snapshot',
    '--enable-asserts',
    '-DVALUE=jit',
    '--depfile=$dep',
    '-o',
    jit,
    source.path,
    '--training',
    '',
    '中文',
  ], contains: 'VALUE=jit ARGS=[--training, , 中文]');
  await run(['dart', 'run', jit], contains: 'VALUE=jit');
  // Nonproduct upstream AppJIT restores the trained isolate's assertions;
  // it does not require re-specifying this flag merely to load the snapshot.
  await run(
    ['dart', 'run', jit, 'assert'],
    expected: 255,
    contains: 'Failed assertion',
  );
  await run(
    ['dart', 'run', '--enable-asserts', jit, 'assert'],
    expected: 255,
    contains: 'Failed assertion',
  );
  await run(
    ['dart', 'run', '--enable-asserts', jit, 'exit'],
    expected: 17,
    contains: 'VALUE=jit',
  );
  await run([
    'dart',
    'compile',
    'jit-snapshot',
    '-o',
    p.join(out.path, 'nonzero.jit'),
    source.path,
    'exit',
  ], expected: 17);
  final asyncSource = File(p.join(out.path, 'async.dart'))
    ..writeAsStringSync(
      "Future<void> main(List<String> args) async { await Future<void>.delayed(const Duration(milliseconds: 5)); print('ASYNC=\$args'); }\n",
    );
  final asyncJit = p.join(out.path, 'async.jit');
  await run([
    'dart',
    'compile',
    'jit-snapshot',
    '-o',
    asyncJit,
    asyncSource.path,
    'training',
  ], contains: 'ASYNC=[training]');
  await run([
    'dart',
    'run',
    asyncJit,
    'execution',
  ], contains: 'ASYNC=[execution]');
  for (final kind in ['kernel', 'jit-snapshot', 'aot-snapshot']) {
    await run(['dart', 'compile', kind], expected: 64);
    await run(['dart', 'compile', kind, 'missing.dart'], expected: 255);
    await run([
      'dart',
      'compile',
      kind,
      '-o',
      p.join(out.path, 'missing/output'),
      source.path,
    ], expected: 255);
    await run([
      'dart',
      'compile',
      kind,
      '--no-sound-null-safety',
      source.path,
    ], expected: 254);
  }
  await run([
    'dart',
    'compile',
    'aot-snapshot',
    '--enable-asserts',
    '-o',
    p.join(out.path, 'assertions.aot'),
    source.path,
  ]);
  await run(
    ['dartaotruntime', p.join(out.path, 'assertions.aot'), 'assert'],
    expected: 255,
    contains: 'Failed assertion',
  );
  // Current linked backend inventory, not an upstream target prohibition.
  // verify_native_targets compares upstream parsing and reports this gap.
  await run([
    'dart',
    'compile',
    'aot-snapshot',
    '--target-arch=x64',
    source.path,
  ], expected: 128);
  final map = p.join(out.path, 'obfuscation.json');
  final obfuscated = p.join(out.path, 'obfuscated.aot');
  await run([
    'dart',
    'compile',
    'aot-snapshot',
    '--extra-gen-snapshot-options=--obfuscate,--save-obfuscation-map=$map',
    '-o',
    obfuscated,
    source.path,
  ]);
  await run(['dartaotruntime', obfuscated], contains: 'VALUE=');
  if ((jsonDecode(File(map).readAsStringSync()) as List).isEmpty)
    fail('Missing obfuscation map');
  final dependency = File(p.join(out.path, 'dep/lib/dep.dart'))
    ..parent.createSync(recursive: true);
  dependency.writeAsStringSync('const answer = 42;\n');
  final packages = File(p.join(out.path, 'packages.json'))
    ..writeAsStringSync(
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {
            'name': 'dep',
            'rootUri': 'dep/',
            'packageUri': 'lib/',
            'languageVersion': '3.14',
          },
        ],
      }),
    );
  final packageSource = File(p.join(out.path, 'package.dart'))
    ..writeAsStringSync(
      "import 'package:dep/dep.dart'; void main() { print('DEPENDENCY=\$answer'); }\n",
    );
  for (final entry in {
    'kernel': 'dill',
    'jit-snapshot': 'jit',
    'aot-snapshot': 'aot',
  }.entries) {
    final output = p.join(out.path, 'package.${entry.value}');
    await run([
      'dart',
      'compile',
      entry.key,
      '-p',
      packages.path,
      '-o',
      output,
      packageSource.path,
    ]);
    await run(
      entry.value == 'aot'
          ? ['dartaotruntime', output]
          : ['dart', 'run', output],
      contains: 'DEPENDENCY=42',
    );
  }
  final invalid = File(p.join(out.path, 'invalid.dart'))
    ..writeAsStringSync('void main() { missing(); }');
  for (final kind in ['kernel', 'jit-snapshot', 'aot-snapshot']) {
    await run(['dart', 'compile', kind, invalid.path], expected: 254);
  }
  final plain = File(p.join(out.path, 'plain.dart'))
    ..writeAsStringSync("void main() { print('DEFAULT'); }\n");
  for (final entry in {
    'kernel': 'dill',
    'jit-snapshot': 'jit',
    'aot-snapshot': 'aot',
  }.entries) {
    await run([
      'dart',
      '--suppress-analytics',
      'compile',
      entry.key,
      plain.path,
    ]);
    if (!File(p.join(out.path, 'plain.${entry.value}')).existsSync())
      fail('Incorrect default ${entry.key} output');
  }
  await run([
    'dart',
    'compile',
    'wasm',
    '--shared-memory=invalid',
    plain.path,
  ], expected: 64);
  await run(['dart', 'compile', 'wasm', 'missing.dart'], expected: 255);
  await run([
    'dart',
    'compile',
    'js-dev',
    '-o',
    p.join(out.path, 'plain.js'),
    plain.path,
  ]);
  if (!File(p.join(out.path, 'plain.js'))
      .readAsStringSync()
      .contains('DEFAULT'))
    fail('DDC did not compile source');
  saveJson(p.join(out.path, 'verification.json'), {
    'complete': true,
    'dm_sha256': dmHash,
    'baseline_kind': 'artifact-execution',
    'baseline': 'Artifact execution and current SDK capability; upstream source comparisons are separate suites',
    'checks': checks,
  });
  print('DM_COMPILE_PASS ${checks.length} checks');
}
