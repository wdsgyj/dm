// SDK maintainer entry point. The seed alone uses the official SDK compiler.
import 'dart:io';

import 'package:dm_build/layout.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';
import 'package:dm/src/compiler.dart';
import 'package:dm/src/resources.dart';

Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption(
      'sdk',
      mandatory: true,
      help: 'Resources produced by tool/prepare.dart.',
    )
    ..addOption(
      'seed',
      help: 'Use an already linked dm seed instead of the maintainer SDK compiler.',
    )
    ..addOption('out', mandatory: true);
  final options = parser.parse(args);
  final project = OfflineLayout.fromScript(Platform.script).workspace;
  final out = Directory(options['out']).absolute.path;
  if (Directory(out).existsSync())
    fail('Bootstrap output already exists: $out');
  Directory(out).createSync(recursive: true);
  final resources = Directory(options['sdk']).absolute.path;
  final runner = Runner(p.join(out, 'logs'));
  final seedOut = p.join(out, 'seed');
  final seed = p.join(seedOut, 'dm');
  if (options['seed'] != null) {
    Directory(seedOut).createSync();
    File(options['seed']).absolute.copySync(seed);
    await runner.run(['/bin/chmod', '700', seed], 'seed-executable.log');
  } else {
    final seedOptions = parseBuildOptions([
      '-C',
      project,
      '-target',
      'macos-arm64',
      '-o',
      seedOut,
      '-buildmode',
      'exe',
      '-bundle-sdk',
    ]);
    final officialBackend = p.join(
      p.dirname(Platform.resolvedExecutable),
      'utils/gen_snapshot',
    );
    final compiler = Compiler(
      seedOptions,
      Resources(resources),
      seedSnapshotCompiler: (arguments) async {
        await runner.run([officialBackend, ...arguments], 'seed-snapshot.log');
        return 0;
      },
    );
    await compiler.initialize();
    await compiler.compile();
  }
  final stage1 = p.join(out, 'stage1');
  await runner.run([
    seed,
    'run',
    'build',
    '-C',
    project,
    '-target',
    'macos-arm64',
    '-o',
    stage1,
    '-sdk',
    resources,
    '-buildmode',
    'exe',
    '-bundle-sdk',
  ], 'stage1.log');
  final isolated = Directory(p.join(out, 'isolated'))..createSync();
  final dm1 = File(p.join(stage1, 'dm'))
      .copySync(p.join(isolated.path, 'dm'))
      .path;
  await runner.run(['/bin/chmod', '700', dm1], 'executable.log');
  final stage2 = p.join(out, 'stage2');
  await runner.run(
    [
      dm1,
      'run',
      'build',
      '-C',
      project,
      '-target',
      'macos-arm64',
      '-o',
      stage2,
      '-buildmode',
      'exe',
      '-bundle-sdk',
    ],
    'stage2.log',
    cwd: isolated.path,
  );
  final manifest1 = readJson(p.join(stage1, 'dm.manifest.json'));
  final manifest2 = readJson(p.join(stage2, 'dm.manifest.json'));
  if (manifest1['runtime_build_id'] != manifest2['runtime_build_id'])
    fail('Bootstrap runtime changed between stages');
  final dm2 = p.join(stage2, 'dm');
  await runner.run([dm2, '--version'], 'version.log');
  saveJson(p.join(out, 'bootstrap.json'), {
    'complete': true,
    'seed_sha256': hashFile(seed),
    'stage1_sha256': hashFile(dm1),
    'stage2_sha256': hashFile(dm2),
    'project_pubspec_sha256': hashFile(p.join(project, 'pubspec.yaml')),
    'package_config_sha256': hashFile(
      p.join(project, '.dart_tool/package_config.json'),
    ),
    'resources_sha256': hashFile(p.join(resources, 'resources.dm')),
    'runtime_build_id': manifest2['runtime_build_id'],
    'dart_revision': manifest2['dart_revision'],
    'commands': runner.commands,
  });
  print('DM_BOOTSTRAP_PASS $dm2');
}
