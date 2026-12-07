import 'dart:convert';
import 'dart:io';

// Regression for SDK #64956: resolve paths with '/' against workingDirectory,
// while a bare executable name on macOS uses the parent process's PATH.
Future<void> main(List<String> arguments) async {
  if (!Platform.isMacOS) throw StateError('This regression requires macOS');
  final root = Directory(arguments.single).absolute
    ..createSync(recursive: true);
  final bin = Directory('${root.path}/bin')..createSync();
  const name = 'dm_process_resolution_64956';
  for (final entry in {name: 'relative-ok', 'sh': 'fake-shell'}.entries) {
    final path = '${bin.path}/${entry.key}';
    File(path).writeAsStringSync('#!/bin/sh\necho ${entry.value}\n');
    final result = Process.runSync('/bin/chmod', ['755', path]);
    if (result.exitCode != 0) throw StateError('chmod: ${result.stderr}');
  }
  var checks = 0;

  Future<void> output(
    String executable,
    String cwd,
    String expected, {
    List<String> args = const [],
    Map<String, String>? environment,
  }) async {
    final async = await Process.run(
      executable,
      args,
      workingDirectory: cwd,
      environment: environment,
    );
    final sync = Process.runSync(
      executable,
      args,
      workingDirectory: cwd,
      environment: environment,
    );
    final process = await Process.start(
      executable,
      args,
      workingDirectory: cwd,
      environment: environment,
    );
    final stdout = process.stdout.transform(utf8.decoder).join();
    final stderr = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final started = ProcessResult(
      process.pid,
      await process.exitCode,
      await stdout,
      await stderr,
    );
    for (final result in [async, sync, started]) {
      if (result.exitCode != 0 || '${result.stdout}'.trim() != expected) {
        throw StateError(
          '$executable: ${result.exitCode} '
          '${result.stdout}${result.stderr}',
        );
      }
      checks++;
    }
  }

  for (final (path, cwd) in [
    ('bin/$name', root.path),
    ('./bin/$name', root.path),
    ('./$name', bin.path),
    ('../bin/$name', bin.path),
  ]) {
    await output(path, cwd, 'relative-ok');
  }
  final environment = {'PATH': bin.path};
  await output(
    'sh',
    root.path,
    'parent-shell',
    args: ['-c', 'echo parent-shell'],
    environment: environment,
  );
  for (final api in ['run', 'runSync', 'start']) {
    try {
      switch (api) {
        case 'run':
          await Process.run(
            name,
            [],
            workingDirectory: bin.path,
            environment: environment,
          );
        case 'runSync':
          Process.runSync(
            name,
            [],
            workingDirectory: bin.path,
            environment: environment,
          );
        case 'start':
          final unexpected = await Process.start(
            name,
            [],
            workingDirectory: bin.path,
            environment: environment,
          );
          await unexpected.stdout.drain<void>();
          await unexpected.stderr.drain<void>();
          await unexpected.exitCode;
      }
      throw StateError('$api incorrectly searched the child PATH');
    } on ProcessException {
      checks++;
    }
  }
  print('DM_PROCESS_PATHS_PASS $checks');
}
