// Compare observable analyze/format behavior and alias exit codes.
import 'dart:convert';
import 'dart:io';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';
import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args = (ArgParser()..addOption('dm', mandatory: true)..addOption('out', mandatory: true)).parse(arguments);
  final dm = File(args['dm']).absolute.path;
  final dmr = p.join(p.dirname(dm), 'dmr');
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) fail('Use a new output directory under build/');
  Directory(out).createSync(recursive: true);
  final project = Directory(p.join(out, 'project'))..createSync();
  File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('name: alias_fixture\nenvironment:\n  sdk: ^3.14.0\n');
  final source = File(p.join(project.path, 'main.dart'));
  final checks = <Map<String, dynamic>>[];
  Future<(int, String, String)> run(List<String> command, {String? input}) async {
    final child = await Process.start(command.first, command.skip(1).toList(), workingDirectory: project.path);
    final stdout = child.stdout.transform(utf8.decoder).join();
    final stderr = child.stderr.transform(utf8.decoder).join();
    if (input != null) child.stdin.write(input);
    await child.stdin.close();
    final code = await child.exitCode;
    final result = (code, await stdout, await stderr);
    checks.add({'command': command, 'exit_code': code, 'passed': true});
    File(p.join(out, '${checks.length}.log')).writeAsStringSync('${result.$2}${result.$3}');
    return result;
  }
  Future<void> equivalent(String command, List<String> options, {int? expected, String? input}) async {
    final reference = await run([dm, 'dart', command, ...options], input: input);
    if (expected != null && reference.$1 != expected) fail('Unexpected official exit: $reference');
    final alias = command == 'analyze' ? 'a' : 'f';
    for (final route in [[dmr, command], [dmr, alias], [dm, 'run', alias]]) {
      final actual = await run([...route, ...options], input: input);
      if (actual != reference) fail('Command behavior differs: $route $options\n$reference\n$actual');
    }
  }
  source.writeAsStringSync('void main() {}\n');
  await equivalent('analyze', ['--format=machine', 'main.dart'], expected: 0);
  source.writeAsStringSync('void main() { missing(); }\n');
  await equivalent('analyze', ['--format=machine', 'main.dart'], expected: 3);
  source.writeAsStringSync('void main(){print("alias");}\n');
  await equivalent('format', ['--summary=none', '--output=show', '--set-exit-if-changed', 'main.dart'], expected: 1);
  await equivalent('format', ['--summary=none', '--output=show', '--stdin-name', 'input with spaces.dart'],
    expected: 0, input: 'void main(){print("stdin");}\n');
  if ((await run([dmr, 'f', 'main.dart'])).$1 != 0 ||
      source.readAsStringSync() == 'void main(){print("alias");}\n') fail('Format alias did not update the file');
  await equivalent('format', ['--summary=none', '--output=none', '--set-exit-if-changed', 'main.dart'], expected: 0);
  for (final command in ['analyze', 'format']) {
    await equivalent(command, ['--not-a-real-option'], expected: 64);
  }
  for (final entry in {'b': 'build', 't': 'test'}.entries) {
    final options = entry.key == 'b' ? ['-unknown-option'] : ['-mode', 'debug'];
    final reference = await run([dm, 'run', entry.value, ...options]);
    if (reference.$1 == 0 || await run([dmr, entry.key, ...options]) != reference) fail('Alias error differs: ${entry.key}');
  }
  for (final target in ['macos-arm64', 'android-arm64', 'ios-arm64', 'ios-simulator-arm64', 'ohos-arm64']) {
    for (final mode in ['profile', 'release']) {
      final options = ['--target=$target', '--runtime-mode=$mode', '--version'];
      final reference = await run([dm, 'run', 'gen_snapshot', ...options]);
      if (reference.$1 != 0 || await run([dmr, 'g', ...options]) != reference) fail('Snapshot alias differs: $target/$mode');
    }
  }
  final vendor = p.join(buildRoot, 'vendor');
  saveJson(p.join(project.path, 'pubspec.yaml'), {'name': 'alias_fixture',
    'environment': {'sdk': '^3.14.0'}, 'executables': {'alias_app': 'app'},
    'dev_dependencies': {'test': {'path': p.join(vendor, 'test')}},
    'dependency_overrides': {for (final directory in Directory(vendor).listSync().whereType<Directory>())
      p.basename(directory.path): {'path': directory.path}}});
  (File(p.join(project.path, 'bin/app.dart'))..parent.createSync(recursive: true))
    .writeAsStringSync("void main() => print('BUILD_ALIAS_OK');\n");
  (File(p.join(project.path, 'test/alias_test.dart'))..parent.createSync(recursive: true))
    .writeAsStringSync("import 'dart:io';\nimport 'package:test/test.dart';\n"
      "void main() { test('actual AOT alias', () { expect(Platform.resolvedExecutable, contains('/aot/test')); }); }\n");
  if ((await run([dm, 'dart', 'pub', 'get', '--offline'])).$1 != 0) fail('Cannot resolve alias fixture');
  final exeOut = p.join(out, 'exe');
  if ((await run([dmr, 'b', '-o', exeOut])).$1 != 0 ||
      !(await run([p.join(exeOut, 'alias_app')])).$2.contains('BUILD_ALIAS_OK')) fail('Build alias failed');
  final testOut = p.join(out, 'aot');
  final result = await run([dmr, 't', '-o', testOut, '--reporter=expanded']);
  if (result.$1 != 0 || !result.$2.contains('All tests passed!') ||
      readJson(p.join(testOut, 'current/run.json'))['test_execution'] != 'aot') fail('Test alias failed: $result');
  saveJson(p.join(out, 'verification.json'), {'complete': true, 'dm_sha256': hashFile(dm), 'checks': checks});
  print('DM_COMMAND_ALIASES_PASS ${checks.length} commands');
}
