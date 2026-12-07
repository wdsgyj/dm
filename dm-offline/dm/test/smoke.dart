// Build and execute a product-level AOT regression without external fixtures.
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
  final out = Directory(args['out']).absolute.path;
  if (Directory(out).existsSync()) fail('Output exists: $out');
  Directory(out).createSync(recursive: true);
  final fixtures = await prepareFixtures(dm, out);
  final runner = Runner(p.join(out, 'logs'));
  final app = p.join(fixtures, 'app');
  final dmr = p.join(p.dirname(dm), 'dmr');
  final compile = File(dmr).existsSync()
      ? ['/bin/sh', dmr, 'build']
      : [dm, 'run', 'build'];
  await runner.run([
    ...compile,
    '-buildmode',
    'c-archive',
    '-C',
    app,
    '-target',
    'macos-arm64',
    '-o',
    p.join(out, 'library'),
  ], 'library.log');
  await runner.run([
    ...compile,
    '-C',
    app,
    '-target',
    'macos-arm64',
    '-o',
    p.join(out, 'bin'),
    '-buildmode',
    'exe',
  ], 'bin.log');
  final result = await runner.run([p.join(out, 'bin/maintenance')], 'run.log');
  if (!result.contains('MAINTENANCE_PASS'))
    fail('AOT executable returned an unexpected result');
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'checks': [
      {'passed': true, 'commands': runner.commands},
    ],
  });
  print('DM_SMOKE_PASS');
}
