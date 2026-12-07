// Prove the bootstrap seed can compile without the original SDK or helpers.
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('seed', mandatory: true)
            ..addOption('out', mandatory: true)
            ..addMultiOption(
              'forbid-read',
              help: 'Additional source/tool directories denied to the seed.',
            ))
          .parse(arguments);
  final out = p.normalize(Directory(args['out']).absolute.path);
  if (Directory(out).existsSync()) fail('Output exists: $out');
  Directory(out).createSync(recursive: true);
  final seed = File(args['seed']).absolute.copySync(p.join(out, 'dm')).path;
  await Process.run('/bin/chmod', ['755', seed]);
  final sandbox = p.join(out, 'minimal.sb');
  File(sandbox).writeAsStringSync('''(version 1)
(allow default)
(deny network*)
${(args['forbid-read'] as List<String>).map((path) => '(deny file-read* (subpath ${quote(Directory(path).absolute.path)}))').join('\n')}
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)\$"))
''');
  final checks = <Map<String, dynamic>>[];

  Future<void> run(
    List<String> command, {
    int expected = 0,
    String? contains,
  }) async {
    final result = await Process.run('/usr/bin/sandbox-exec', [
      '-f',
      sandbox,
      ...command,
    ], workingDirectory: out);
    final output = '${result.stdout}${result.stderr}';
    final passed =
        result.exitCode == expected &&
        (contains == null || output.contains(contains));
    final log = '${checks.length.toString().padLeft(3, '0')}.log';
    File(p.join(out, log)).writeAsStringSync(output);
    checks.add({
      'command': command,
      'exit_code': result.exitCode,
      'expected': expected,
      'passed': passed,
      'log': log,
    });
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'seed_sha256': hashFile(seed),
      'checks': checks,
    });
    if (!passed) fail('Minimal seed check failed: $command\n$output');
  }

  await run([seed, '--version'], contains: 'bootstrap');
  await run([seed, 'gen_snapshot', '--version'], contains: '3.14.2');
  await run([
    seed,
    'run',
    'gen_snapshot',
    '--target=macos-arm64',
    '--runtime-mode=release',
    '--version',
  ], contains: '3.14.2');
  await run(
    [seed, 'run', 'gen_snapshot', '--target=android-arm64', '--version'],
    expected: 64,
    contains: 'unsupported target/mode',
  );
  await run(
    [seed, 'dart', 'pub', '--version'],
    expected: 1,
    contains: 'Bootstrap dm supports',
  );
  final project = p.join(out, 'project');
  Directory(p.join(project, 'bin')).createSync(recursive: true);
  saveJson(p.join(project, 'pubspec.yaml'), {
    'name': 'bootstrap_smoke',
    'environment': {'sdk': '^3.14.0'},
    'executables': {'hello': 'hello'},
  });

  saveJson(p.join(project, 'package_config.json'), {
    'configVersion': 2,
    'packages': [
      {
        'name': 'bootstrap_smoke',
        'rootUri': './',
        'packageUri': 'lib/',
        'languageVersion': '3.14',
      },
    ],
  });
  File(p.join(project, 'bin/hello.dart')).writeAsStringSync(
    "import 'dart:async';\nFuture<void> main(List<String> args) async { await Future<void>.delayed(const Duration(milliseconds: 5)); print('DM_MINIMAL_STANDALONE_PASS \${args.join(',')}'); }\n",
  );
  final binaryOut = p.join(out, 'bin');
  for (final target in ['android-arm64', 'macos-arm64']) {
    await run(
      [
        seed,
        'run',
        'build',
        '-C',
        project,
        '-target',
        target,
        if (target == 'macos-arm64') ...['-mode', 'profile'],
        '-o',
        p.join(out, 'unsupported-$target'),
        '-buildmode',
        'exe',
      ],
      expected: 1,
      contains: 'Bootstrap dm requires',
    );
  }
  await run([
    seed,
    'run',
    'build',
    '-C',
    project,
    '-target',
    'macos-arm64',
    '-o',
    binaryOut,
    '-buildmode',
    'exe',
  ]);
  await run([
    p.join(binaryOut, 'hello'),
    'one',
    'two',
  ], contains: 'DM_MINIMAL_STANDALONE_PASS one,two');
  final manifest = readJson(p.join(binaryOut, 'hello.manifest.json'));
  if (manifest['native_debug_info'] != 'embedded-dwarf' ||
      (manifest['native_debug_files'] as Map).isEmpty)
    fail('Seed did not retain native crash symbols');
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'seed_sha256': hashFile(seed),
    'seed_bytes': File(seed).lengthSync(),
    'profile': 'bootstrap-macos-arm64',
    'sandbox': 'network denied; helper executable names denied',
    'forbidden_read_paths': args['forbid-read'],
    'build_manifest': manifest,
    'checks': checks,
  });
  print('DM_MINIMAL_VERIFY_PASS ${checks.length} checks');
}
