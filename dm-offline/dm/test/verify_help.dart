// Help must work outside a Dart project without starting a build or tests.
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';
import 'package:dm/src/project_commands.dart';

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).absolute.path;
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new output directory under build/');
  Directory(out).createSync(recursive: true);
  final empty = Directory(p.join(out, 'empty'))..createSync();
  final checks = <Map<String, dynamic>>[];

  Future<String> run(
    List<String> command, {
    int expected = 0,
    String? contains,
  }) async {
    final result = await Process.run(
      command.first,
      command.skip(1).toList(),
      workingDirectory: empty.path,
      environment: {
        'ANDROID_NDK_HOME': '/missing',
        'OHOS_NATIVE_HOME': '/missing',
        'DEVELOPER_DIR': '/missing',
      },
    );
    final stdout = result.stdout as String, stderr = result.stderr as String;
    final passed =
        result.exitCode == expected &&
        (contains == null || '$stdout$stderr'.contains(contains)) &&
        (expected != 0 ||
            command.contains('gen_snapshot') ||
            command.contains('g') ||
            stderr.isEmpty);
    File(p.join(out, '${checks.length}.log'))
        .writeAsStringSync('$stdout$stderr');
    checks.add({
      'command': command,
      'exit_code': result.exitCode,
      'passed': passed,
    });
    if (!passed) fail('Help failed: $command\n$stdout$stderr');
    return '$stdout$stderr';
  }

  final overview = await run([
    dm,
    'run',
    'help',
  ], contains: 'dmr help <command>');
  if (await run([dm, 'run', '--help']) != overview)
    fail('Overview help differs');
  final dmr = p.join(p.dirname(dm), 'dmr');
  for (final command in ['build', 'test', 'gen_snapshot', 'symbolize']) {
    final flag = command == 'gen_snapshot' ? '--help' : '-help';
    final direct = await run([dm, 'run', command, flag]);
    final help = await run([
      dm,
      'run',
      'help',
      command,
    ], contains: 'dmr $command');
    final wrapped = await run([dmr, 'help', command]);
    if (help != direct || wrapped != direct)
      fail('Help routes differ for $command');
    if (command == 'build' &&
        (help.contains('--[no-]') || !help.contains('-[no-]obfuscate'))) {
      fail('Build help violates single-dash option syntax');
    }
  }
  for (final entry in projectCommandAliases.entries) {
    final alias = entry.key, command = entry.value;
    final help = await run([dm, 'run', 'help', command]);
    if (await run([dmr, 'help', alias]) != help)
      fail('Alias help differs for $alias');
    final flag = ['build', 'test'].contains(command) ? '-help' : '--help';
    final direct = await run([dm, 'run', command, flag]);
    if (await run([dmr, alias, flag]) != direct)
      fail('Alias flag help differs for $alias');
    if (command == 'analyze' || command == 'format') {
      if (await run([dm, 'dart', 'help', command]) != help ||
          await run([dm, 'dart', command, '--help']) != direct)
        fail('Official help differs for $command');
    }
  }
  await run(
    [dm, 'run', 'help', 'missing'],
    expected: 1,
    contains: 'Unknown dmr command: missing',
  );
  await run(
    [dm, 'run', 'help', 'build', 'extra'],
    expected: 1,
    contains: 'Usage: dmr help',
  );
  await run(
    [dm, 'run', 'help', 'gen_snapshot', 'extra'],
    expected: 1,
    contains: 'Usage: dmr help',
  );
  final legacy = await run([dm, 'gen_snapshot', '--help']);
  if (legacy.contains('dmr gen_snapshot') || legacy.contains('--runtime-mode'))
    fail('Legacy help changed');
  if (empty.listSync().isNotEmpty) fail('Help created project artifacts');
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'checks': checks,
  });
  print('DM_HELP_PASS ${checks.length} checks');
}
