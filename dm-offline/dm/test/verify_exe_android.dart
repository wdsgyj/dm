import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/build.dart';
import 'package:dm/src/util.dart';

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true)
            ..addOption('android-device', mandatory: true))
          .parse(arguments);
  final out = Directory(args['out']).absolute.path;
  Directory(out).createSync(recursive: true);
  final dm = File(args['dm']).absolute.path,
      resources = Resources.open(
        executablePath: File(args['dm']).absolute.path,
      );
  final adb = p.join(
    Platform.environment['HOME']!,
    'Library/Android/sdk/platform-tools/adb',
  );
  final prefix = [adb, '-s', args['android-device'] as String];
  final remote = '/data/local/tmp/dm-exe-compat-${pid}';
  final checks = <Map<String, dynamic>>[];

  Future<String> run(
    List<String> command, {
    int expected = 0,
    String? contains,
  }) async {
    final process = await Process.start(
      command.first,
      command.skip(1).toList(),
    );
    final stdout = process.stdout.transform(utf8.decoder).join(),
        stderr = process.stderr.transform(utf8.decoder).join();
    final code = await process.exitCode.timeout(
      const Duration(seconds: 30),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final text = '${await stdout}${await stderr}',
        passed =
            code == expected && (contains == null || text.contains(contains));
    checks.add({'command': command, 'exit_code': code, 'passed': passed});
    File(p.join(out, '${checks.length}.log')).writeAsStringSync(text);
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'checks': checks,
    });
    if (!passed)
      fail('Android exe compatibility failed ($code): $command\n$text');
    return text;
  }

  await run([...prefix, 'shell', 'mkdir', '-p', remote]);
  final source = p.join(projectRoot, 'test/fixtures/exe/main.dart');
  try {
    for (final mode in RuntimeMode.values) {
      final binary = (await build(
        BuildRequest(
          inputFile: source,
          outputName: 'app',
          target: 'android-arm64',
          runtimeMode: mode,
          outputDirectory: p.join(out, mode.name),
        ),
        behavior: MainBehavior(),
        emitter: ExecutableEmitter(),
        resources: resources,
      )).artifacts.single.path;
      final app = '$remote/${mode.name}';
      await run([...prefix, 'push', binary, app]);
      await run([...prefix, 'shell', 'chmod', '700', app]);
      for (final entry in {
        'normal': 'MAIN_OK:',
        'socket': 'SOCKET=100000',
        'watch': 'WATCH_OK',
        'worker': '42',
        'signal': 'SIGNAL_OK',
      }.entries) {
        await run([...prefix, 'shell', app, entry.key], contains: entry.value);
      }
      await run([
        ...prefix,
        'shell',
        'env',
        'DART_VM_OPTIONS=--disable-exit',
        app,
        'disable-exit',
      ], contains: 'EXIT_DISABLED');
      await run([
        ...prefix,
        'shell',
        'env',
        'DART_VM_OPTIONS=--short-socket-read,--short-socket-write,--deterministic',
        app,
        'socket',
      ], contains: 'SOCKET=100000');
      await run([
        ...prefix,
        'shell',
        'env',
        'DART_VM_OPTIONS=--delayed-filewatch-callback',
        app,
        'watch',
      ], contains: 'WATCH_OK');
      final context = await run([
        ...prefix,
        'shell',
        'env',
        'DART_VM_OPTIONS=--old_gen_heap_size=128',
        app,
        'context',
      ]);
      if (!context.contains('VM_ARGS=["--old_gen_heap_size=128"]'))
        fail('Android executable arguments lost');
      await run([
        ...prefix,
        'shell',
        'env',
        'DART_VM_OPTIONS=--version',
        app,
      ], contains: 'Dart SDK version: 3.14.2');
      final sentinel = File(p.join(out, 'sentinel'))
        ..writeAsStringSync('NAMESPACE_OK');
      await run([...prefix, 'push', sentinel.path, '$remote/sentinel']);
      await run([
        ...prefix,
        'shell',
        'env',
        'DART_VM_OPTIONS=--namespace=$remote',
        app,
        'namespace',
      ], contains: 'NAMESPACE_OK');
      await run([...prefix, 'shell', app, 'exit'], expected: 23);
      await run(
        [...prefix, 'shell', app, 'error'],
        expected: 255,
        contains: 'EXE_ERROR',
      );
    }
  } finally {
    await run([...prefix, 'shell', 'rm', '-rf', remote]);
    resources.close();
  }
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'checks': checks,
  });
  print('DM_ANDROID_EXE_COMPATIBILITY_PASS ${checks.length} checks');
}
