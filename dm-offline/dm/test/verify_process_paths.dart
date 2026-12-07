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
  final out = Directory(args['out']).absolute..createSync(recursive: true);
  final project = p.join(out.path, 'project');
  for (final file in Directory(
    p.join(projectRoot, 'test/fixtures/process_paths'),
  ).listSync(recursive: true).whereType<File>()) {
    final target = File(
      p.join(
        project,
        p.relative(
          file.path,
          from: p.join(projectRoot, 'test/fixtures/process_paths'),
        ),
      ),
    );
    target.parent.createSync(recursive: true);
    file.copySync(target.path);
  }
  final checks = <Map<String, dynamic>>[];

  Future<void> run(List<String> command, {bool execute = false}) async {
    final result = await Process.run(
      command.first,
      command.skip(1).toList(),
      workingDirectory: project,
    );
    final output = '${result.stdout}${result.stderr}';
    final passed =
        result.exitCode == 0 &&
        (!execute || output.contains('DM_PROCESS_PATHS_PASS 18'));
    final log = '${checks.length}.log';
    File(p.join(out.path, log)).writeAsStringSync(output);
    checks.add({
      'command': command,
      'exit_code': result.exitCode,
      'passed': passed,
      'log': log,
    });
    saveJson(p.join(out.path, 'verification.json'), {
      'complete': false,
      'dm_sha256': hashFile(dm),
      'checks': checks,
    });
    if (!passed) fail('Process path regression: $command\n$output');
  }

  await run([dm, 'dart', 'pub', 'get', '--offline']);
  await run([
    dm,
    'dart',
    'run',
    'bin/process_paths.dart',
    p.join(out.path, 'jit-work'),
  ], execute: true);
  for (final mode in ['release', 'profile']) {
    final build = p.join(out.path, 'aot-$mode');
    await run([dm, 'run', 'build', '-C', project, '-mode', mode, '-o', build]);
    await run([
      p.join(build, 'process_paths'),
      p.join(out.path, '$mode-work'),
    ], execute: true);
  }
  saveJson(p.join(out.path, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'checks': checks,
  });
  print('DM_PROCESS_PATHS_VERIFY_PASS JIT and Release/Profile AOT');
}
