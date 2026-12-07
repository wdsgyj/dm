// Alias consistency and dm product workflows; NOT an upstream CLI baseline.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).absolute.path;
  final dmr = p.join(p.dirname(dm), 'dmr');
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new output directory under build/');
  Directory(out).createSync(recursive: true);
  final project = Directory(p.join(out, 'project'))..createSync();
  File(p.join(project.path, 'pubspec.yaml'))
      .writeAsStringSync('name: alias_fixture\nenvironment:\n  sdk: ^3.14.0\n');
  final source = File(p.join(project.path, 'main.dart'));
  final checks = <Map<String, dynamic>>[];
  final commands = <Map<String, dynamic>>[];
  final dmHash = hashFile(dm);

  void save(bool complete) => saveJson(p.join(out, 'verification.json'), {
    'complete': complete,
    'dm_sha256': dmHash,
    'baseline_kind': 'alias-consistency-and-dm-product',
    'baseline':
        'dm routes compared to each other; no upstream compatibility claim',
    'commands': commands,
    'checks': checks,
  });

  void check(String name, bool passed) {
    checks.add({'name': name, 'passed': passed});
    save(false);
    if (!passed) fail('Alias/product check failed: $name');
  }

  Future<(int, String, String)> run(
    List<String> command, {
    String? input,
  }) async {
    final child = await Process.start(
      command.first,
      command.skip(1).toList(),
      workingDirectory: project.path,
    );
    final stdout = child.stdout.transform(utf8.decoder).join();
    final stderr = child.stderr.transform(utf8.decoder).join();
    if (input != null) child.stdin.write(input);
    await child.stdin.close();
    final code = await child.exitCode;
    final result = (code, await stdout, await stderr);
    final log = '${commands.length}.log';
    commands.add({'command': command, 'exit_code': code, 'log': log});
    File(p.join(out, log)).writeAsStringSync('${result.$2}${result.$3}');
    save(false);
    return result;
  }

  Future<void> equivalent(
    String command,
    List<String> options, {
    int? expected,
    String? input,
  }) async {
    final reference = await run([
      dm,
      'dart',
      command,
      ...options,
    ], input: input);
    check(
      'canonical route $command $options',
      expected == null || reference.$1 == expected,
    );
    final alias = command == 'analyze' ? 'a' : 'f';
    for (final route in [
      [dmr, command],
      [dmr, alias],
      [dm, 'run', alias],
    ]) {
      final actual = await run([...route, ...options], input: input);
      check(
        'alias matches canonical route: $route $options',
        actual == reference,
      );
    }
  }

  source.writeAsStringSync('void main() {}\n');
  await equivalent('analyze', ['--format=machine', 'main.dart'], expected: 0);
  source.writeAsStringSync('void main() { missing(); }\n');
  await equivalent('analyze', ['--format=machine', 'main.dart'], expected: 3);
  source.writeAsStringSync('void main(){print("alias");}\n');
  await equivalent('format', [
    '--summary=none',
    '--output=show',
    '--set-exit-if-changed',
    'main.dart',
  ], expected: 1);
  await equivalent(
    'format',
    [
      '--summary=none',
      '--output=show',
      '--stdin-name',
      'input with spaces.dart',
    ],
    expected: 0,
    input: 'void main(){print("stdin");}\n',
  );
  check(
    'format alias updates the file',
    (await run([dmr, 'f', 'main.dart'])).$1 == 0 &&
        source.readAsStringSync() != 'void main(){print("alias");}\n',
  );
  await equivalent('format', [
    '--summary=none',
    '--output=none',
    '--set-exit-if-changed',
    'main.dart',
  ], expected: 0);
  for (final command in ['analyze', 'format']) {
    await equivalent(command, ['--not-a-real-option'], expected: 64);
  }
  for (final entry in {'b': 'build', 't': 'test'}.entries) {
    final options = entry.key == 'b' ? ['-unknown-option'] : ['-mode', 'debug'];
    final reference = await run([dm, 'run', entry.value, ...options]);
    check(
      'dm product error alias ${entry.key}',
      reference.$1 != 0 && await run([dmr, entry.key, ...options]) == reference,
    );
  }
  for (final target in [
    'macos-arm64',
    'android-arm64',
    'ios-arm64',
    'ios-simulator-arm64',
    'ohos-arm64',
  ]) {
    for (final mode in ['profile', 'release']) {
      final options = ['--target=$target', '--runtime-mode=$mode', '--version'];
      final reference = await run([dm, 'run', 'gen_snapshot', ...options]);
      check(
        'dm snapshot selector alias $target/$mode',
        reference.$1 == 0 && await run([dmr, 'g', ...options]) == reference,
      );
    }
  }
  final vendor = p.join(buildRoot, 'vendor');
  saveJson(p.join(project.path, 'pubspec.yaml'), {
    'name': 'alias_fixture',
    'environment': {'sdk': '^3.14.0'},
    'executables': {'alias_app': 'app'},
    'dev_dependencies': {
      'test': {'path': p.join(vendor, 'test')},
    },
    'dependency_overrides': {
      for (final directory in Directory(
        vendor,
      ).listSync().whereType<Directory>())
        p.basename(directory.path): {'path': directory.path},
    },
  });
  (File(p.join(project.path, 'bin/app.dart'))
        ..parent.createSync(recursive: true))
      .writeAsStringSync("void main() => print('BUILD_ALIAS_OK');\n");
  (File(
    p.join(project.path, 'test/alias_test.dart'),
  )..parent.createSync(recursive: true)).writeAsStringSync(
    "import 'dart:io';\nimport 'package:test/test.dart';\n"
    "void main() { test('actual AOT alias', () { expect(Platform.resolvedExecutable, contains('/aot/test')); }); }\n",
  );
  check(
    'resolve alias fixture offline',
    (await run([dm, 'dart', 'pub', 'get', '--offline'])).$1 == 0,
  );
  final exeOut = p.join(out, 'exe');
  check(
    'dm build alias executes artifact',
    (await run([dmr, 'b', '-o', exeOut])).$1 == 0 &&
        (await run([p.join(exeOut, 'alias_app')])).$2
            .contains('BUILD_ALIAS_OK'),
  );
  final testOut = p.join(out, 'aot');
  final result = await run([dmr, 't', '-o', testOut, '--reporter=expanded']);
  check(
    'dm test alias uses AOT',
    result.$1 == 0 &&
        result.$2.contains('All tests passed!') &&
        readJson(p.join(testOut, 'current/run.json'))['test_execution'] ==
            'aot',
  );
  save(true);
  print(
    'DM_COMMAND_ALIASES_PASS ${checks.length} checks; ${commands.length} commands',
  );
}
