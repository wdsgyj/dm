// Publish a checked SDK; unfinished builds remain below build/.
import 'dart:io';

import 'package:args/args.dart';
import 'package:dm_build/layout.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';
import 'package:dm/src/sdk_platforms.dart';

import 'package.dart' as packaging;

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('resources', mandatory: true)
            ..addOption('verification', mandatory: true)
            ..addOption(
              'build-input-sha256',
              help: 'Offline build checkpoint identity.',
            )
            ..addOption(
              'product-input-sha256',
              help: 'Offline SDK product input identity.',
            )
            ..addMultiOption(
              'additional-verification',
              help:
                  'Additional target acceptance for the same SDK; repeatable.',
            ))
          .parse(arguments);
  final layout = OfflineLayout.fromScript(Platform.script);
  final root = layout.root.path, build = layout.output;
  final sdk = p.join(build, 'sdk');
  final verification = Directory(args['verification']).absolute.path;
  final checks = readJson(p.join(verification, 'verification.json'));
  const requiredSuites = {
    'source',
    'patches',
    'smoke',
    'tools',
    'aot',
    'layout',
    'minimal',
    'ohos',
  };
  final suites = (checks['checks'] as List).cast<Map>();
  if (checks['complete'] != true ||
      !File(p.join(sdk, 'bin/dm')).existsSync() ||
      checks['dm_sha256'] != hashFile(p.join(sdk, 'bin/dm')) ||
      !suites.every((check) => check['passed'] == true) ||
      !suites
          .map((check) => check['suite'])
          .toSet()
          .containsAll(requiredSuites)) {
    fail('Publishing requires all default suites to pass for this exact SDK');
  }
  requireFullSdkPlatforms(readJson(p.join(sdk, 'sdk.json')));
  final allSuites = [...suites];
  for (final path in args['additional-verification'] as List<String>) {
    final extra = readJson(
      p.join(Directory(path).absolute.path, 'verification.json'),
    );
    if (extra['complete'] != true ||
        extra['dm_sha256'] != checks['dm_sha256'] ||
        !(extra['checks'] as List).every((check) => check['passed'] == true)) {
      fail('Additional acceptance does not prove this exact SDK: $path');
    }
    allSuites.addAll((extra['checks'] as List).cast<Map>());
  }
  final now = DateTime.now();

  String digits(int value, [int width = 2]) =>
      value.toString().padLeft(width, '0');

  final stamp =
      '${now.year}-${digits(now.month)}-${digits(now.day)}_'
      '${digits(now.hour)}-${digits(now.minute)}-${digits(now.second)}-${digits(now.millisecond, 3)}';
  final distribution = p.join(root, 'dist', stamp);
  final destination = p.join(distribution, 'dart-sdk');
  final stagingRoot = p.join(build, 'publish', stamp);
  final staging = p.join(stagingRoot, 'dart-sdk');
  final evidence = p.join(build, 'metadata/distributions', stamp);
  if (Directory(distribution).existsSync() ||
      Directory(stagingRoot).existsSync())
    fail('Distribution already exists: $stamp');
  final runner = Runner(p.join(build, 'logs/distributions', stamp));
  // Validate the current source baseline as well as the already checked binary.
  await runner.run([
    'python3',
    '-B',
    p.join(root, 'dm/test/source_integrity.py'),
  ], 'source-integrity.log');
  final stage1 = p.join(build, 'stages/stage1/dm');
  final stage2 = p.join(build, 'stages/stage2/dm');
  final manifest1 = readJson('$stage1.manifest.json');
  final manifest2 = readJson('$stage2.manifest.json');
  // Stage1 runs on the immutable seed runtime; Stage2 targets the rebuilt core.
  // A core/ABI upgrade intentionally changes that runtime ID. Pairing is checked
  // by each compiler and by SDK resource hashes, not by equating both hosts.
  if (manifest1['dart_revision'] != manifest2['dart_revision'])
    fail('Bootstrap stages use different Dart revisions');
  final bootstrapFile = p.join(build, 'metadata/bootstrap.json');
  final previous = File(bootstrapFile).existsSync()
      ? readJson(bootstrapFile)
      : <String, dynamic>{};
  if (previous['stage1_sha256'] != hashFile(stage1) ||
      previous['stage2_sha256'] != hashFile(stage2)) {
    saveJson(bootstrapFile, {
      'complete': true,
      'seed_sha256': hashFile(p.join(layout.required, 'tools/bootstrap/dm')),
      'stage1_sha256': hashFile(stage1),
      'stage2_sha256': hashFile(stage2),
      'dart_revision': manifest2['dart_revision'],
      'runtime_build_id': manifest2['runtime_build_id'],
      'source_lock_sha256': hashFile(
        p.join(layout.required, 'sources.lock.json'),
      ),
      'commands': [
        ...(manifest1['commands'] as List),
        ...(manifest2['commands'] as List),
      ],
    });
  }
  await packaging.main([
    '--sdk',
    Directory(args['resources']).absolute.path,
    '--bootstrap',
    build,
    '--product',
    sdk,
    '--verification',
    verification,
    '--offline-project',
    root,
    for (final extra in args['additional-verification'] as List<String>) ...[
      '--additional-verification',
      extra,
    ],
    '--out',
    staging,
    '--evidence-out',
    evidence,
  ]);
  final packageFile = p.join(staging, 'package.json');
  final metadata = readJson(packageFile);
  metadata['evidence_directory'] = p.relative(evidence, from: destination);
  metadata['published_at'] = now.toIso8601String();
  metadata['source_baseline_sha256'] = hashFile(
    p.join(layout.required, 'offline.json'),
  );
  metadata['build_input_sha256'] = args['build-input-sha256'];
  metadata['product_input_sha256'] = args['product-input-sha256'];
  metadata['verification'] = {
    'complete': true,
    'dm_sha256': checks['dm_sha256'],
    'suites': [
      for (final check in allSuites)
        {'suite': check['suite'], 'passed': check['passed']},
    ],
  };
  saveJson(packageFile, metadata);
  await runner.run([p.join(staging, 'bin/dm'), '--version'], 'version.log');
  Directory(p.dirname(distribution)).createSync(recursive: true);
  Directory(stagingRoot).renameSync(distribution);
  // Persist the publication before deleting build/sdk, so an interrupted caller
  // can identify the completed distribution without compiling or publishing again.
  saveJson(p.join(build, 'metadata/publication.json'), {
    'sdk': p.relative(destination, from: root),
    'build_input_sha256': args['build-input-sha256'],
    'product_input_sha256': args['product-input-sha256'],
    'package_sha256': hashFile(p.join(destination, 'package.json')),
  });
  if (Directory(p.dirname(stagingRoot)).listSync().isEmpty)
    Directory(p.dirname(stagingRoot)).deleteSync();
  // The checked distribution now owns the SDK files; keep no second SDK copy.
  Directory(sdk).deleteSync(recursive: true);
  print('DM_INTERMEDIATE_SDK_REMOVED $sdk');
  print('DM_SDK_DISTRIBUTION_PASS $destination');
}
