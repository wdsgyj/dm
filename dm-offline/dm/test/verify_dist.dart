// Check published SDK contents, reject unverified publication, and run AOT.
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';
import 'package:dm/src/sdk_platforms.dart';

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('sdk', mandatory: true)
            ..addOption('resources', mandatory: true)
            ..addOption('verification', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final sdk = Directory(args['sdk']).absolute.path;
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new test output directory inside build/');
  }
  Directory(out).createSync(recursive: true);
  if (p.basename(sdk) != 'dart-sdk' ||
      !p.equals(
        p.dirname(p.dirname(sdk)),
        p.join(sourceLayout.root.path, 'dist'),
      )) {
    fail('Published SDK must use dist/<build-date-time>/dart-sdk/');
  }
  final dm = p.join(sdk, 'bin/dm');
  final metadata = readJson(p.join(sdk, 'package.json'));
  requireFullSdkPlatforms(readJson(p.join(sdk, 'sdk.json')));
  final checked = metadata['verification'] as Map;
  if (checked['complete'] != true ||
      checked['dm_sha256'] != hashFile(dm) ||
      !(checked['suites'] as List).every((check) => check['passed'] == true)) {
    fail('Published verification does not prove this SDK');
  }
  final indexed = metadata['files'] as Map;
  final actual =
      Directory(sdk)
          .listSync(recursive: true)
          .whereType<File>()
          .map((file) => p.relative(file.path, from: sdk))
          .toSet()
        ..remove('package.json');
  if (actual.length != indexed.length ||
      !actual.containsAll(indexed.keys.cast<String>())) {
    fail('Published SDK files differ from its index');
  }
  for (final entry in indexed.entries) {
    if (hashFile(p.join(sdk, entry.key as String)) != entry.value) {
      fail('Published file hash mismatch: ${entry.key}');
    }
  }
  final evidence = p.normalize(
    p.join(sdk, metadata['evidence_directory'] as String),
  );
  if (!p.isWithin(buildRoot, evidence) ||
      !File(p.join(evidence, 'evidence.json')).existsSync()) {
    fail('Distribution evidence must remain in build/');
  }
  final packages =
      '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}';
  final dist = Directory(p.join(sourceLayout.root.path, 'dist'));

  Set<String> distributions() =>
      dist.listSync().map((entry) => entry.path).toSet();

  final before = distributions();
  // Point the rejected publication attempts at the actual checked SDK, so a
  // missing intermediate directory cannot accidentally mask a broken gate.
  final intermediate = Link(p.join(buildRoot, 'sdk'));
  if (FileSystemEntity.typeSync(intermediate.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    fail('Published SDK verification requires build/sdk to have been removed');
  }
  intermediate.createSync(sdk);
  final scenarios = [
    'incomplete',
    'missing-suite',
    'missing-ohos-suite',
    'wrong-binary',
  ];
  try {
    for (final scenario in scenarios) {
      final checks = readJson(
        p.join(args['verification'], 'verification.json'),
      );
      switch (scenario) {
        case 'incomplete':
          checks['complete'] = false;
        case 'missing-suite':
          (checks['checks'] as List).removeWhere(
            (check) => check['suite'] == 'aot',
          );
        case 'missing-ohos-suite':
          (checks['checks'] as List).removeWhere(
            (check) => check['suite'] == 'ohos',
          );
        case 'wrong-binary':
          checks['dm_sha256'] = '0' * 64;
      }
      final directory = Directory(p.join(out, scenario))..createSync();
      saveJson(p.join(directory.path, 'verification.json'), checks);
      final result = await Process.run(dm, [
        'dart',
        'run',
        packages,
        p.join(projectRoot, 'tool/dist.dart'),
        '--resources',
        args['resources'],
        '--verification',
        directory.path,
      ]);
      final output = '${result.stdout}${result.stderr}';
      File(p.join(directory.path, 'rejection.log')).writeAsStringSync(output);
      if (result.exitCode == 0 ||
          !output.contains('Publishing requires all default suites to pass')) {
        fail('Invalid verification was not rejected: $scenario');
      }
    }
  } finally {
    intermediate.deleteSync();
  }
  if (before.difference(distributions()).isNotEmpty ||
      distributions().difference(before).isNotEmpty) {
    fail('Rejected publication changed dist/');
  }
  final runner = Runner(p.join(out, 'logs'));
  await runner.run([
    dm,
    'dart',
    'run',
    packages,
    p.join(projectRoot, 'test/smoke.dart'),
    '--dm',
    dm,
    '--out',
    p.join(out, 'smoke'),
  ], 'smoke.log');
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'indexed_files': actual.length,
    'rejected_publications': scenarios.length,
    'commands': runner.commands,
  });
  print('DM_DISTRIBUTION_VERIFY_PASS');
}
