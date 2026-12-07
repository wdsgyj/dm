// Verify the portable source project without access to the original checkout,
// package cache, network or standalone SDK tool executables.
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

// Keep ordinary packaging usable for a bootstrap proved by the offline check.
void recordOfflineBootstrap(String project, Map<String, dynamic> proof) {
  final build = p.join(project, 'build');
  final stage1 = p.join(build, 'stages/stage1/dm'),
      stage2 = p.join(build, 'stages/stage2/dm');
  if (proof['complete'] != true ||
      proof['stage1_sha256'] != hashFile(stage1) ||
      proof['stage2_sha256'] != hashFile(stage2) ||
      proof['seed_sha256'] !=
          hashFile(p.join(project, 'required/tools/bootstrap/dm'))) {
    fail('Offline verification does not prove this bootstrap');
  }
  final manifest = readJson(p.join(build, 'stages/stage2/dm.manifest.json'));
  saveJson(p.join(build, 'metadata/bootstrap.json'), {
    'complete': true,
    'seed_sha256': proof['seed_sha256'],
    'stage1_sha256': proof['stage1_sha256'],
    'stage2_sha256': proof['stage2_sha256'],
    'sdk_dm_sha256': proof['dm_sha256'],
    'dart_revision': manifest['dart_revision'],
    'runtime_build_id': manifest['runtime_build_id'],
    'source_lock_sha256': proof['source_lock_sha256'],
    'native_build': proof['native_build'],
    'commands': proof['checks'],
  });
  for (final stage in ['stage1', 'stage2']) {
    for (final file in Directory(
      p.join(build, 'stages', stage, 'logs'),
    ).listSync().whereType<File>()) {
      final target = File(
        p.join(build, 'logs/bootstrap', '$stage-${p.basename(file.path)}'),
      )..parent.createSync(recursive: true);
      file.copySync(target.path);
    }
  }
}

Future<void> main(List<String> arguments) async {
  final options =
      (ArgParser()
            ..addOption('project', mandatory: true)
            ..addFlag('reuse-native', negatable: false)
            ..addFlag('resume', negatable: false)
            ..addMultiOption(
              'forbid-read',
              help: 'Additional source/tool directories denied to the build.',
            )
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final project = p.normalize(Directory(options['project']).absolute.path);
  final out = p.normalize(Directory(options['out']).absolute.path);
  if (Directory(out).existsSync()) fail('Output already exists: $out');
  Directory(out).createSync(recursive: true);
  final seed = p.join(project, 'required/tools/bootstrap/dm');
  final seedHash = hashFile(seed);
  final sandbox = p.join(out, 'offline.sb');
  final forbidden = (options['forbid-read'] as List<String>)
      .map((path) => Directory(path).absolute.path)
      .toList();
  if (forbidden.any(
    (path) => p.equals(path, project) || p.isWithin(path, project),
  ))
    fail('Cannot forbid reading the project being tested');
  File(sandbox).writeAsStringSync('''(version 1)
(allow default)
(deny network*)
(deny file-write* (subpath ${quote(p.join(project, 'dm'))}) (subpath ${quote(p.join(project, 'required'))}))
${forbidden.map((path) => '(deny file-read* (subpath ${quote(path)}))').join('\n')}
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)\$"))
''');
  final cache = Directory(p.join(out, 'empty-pub-cache'))..createSync();
  final command = [
    '/usr/bin/sandbox-exec',
    '-f',
    sandbox,
    '/bin/sh',
    p.join(project, 'build.sh'),
    '--skip-version-check',
    if (options['reuse-native']) '--reuse-native',
    if (options['resume']) '--resume',
  ];
  final result = await Process.run(
    command.first,
    command.skip(1).toList(),
    workingDirectory: project,
    environment: {
      'PUB_CACHE': cache.path,
      'TMPDIR': p.join(project, 'build/tmp'),
      'PATH': '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin',
    },
  );
  var output = '${result.stdout}${result.stderr}';
  File(p.join(out, 'build.log')).writeAsStringSync(output);
  var smokeCommand = <String>[];
  String? publishedSdk;
  ProcessResult? smoke;
  if (result.exitCode == 0) {
    if (Directory(p.join(project, 'build/sdk')).existsSync())
      fail('Successful build retained build/sdk');
    final publications = RegExp(
      r'^DM_SDK_DISTRIBUTION_PASS (.+)$',
      multiLine: true,
    ).allMatches(output);
    if (publications.isEmpty)
      fail('Successful build did not report its published SDK');
    publishedSdk = p.normalize(publications.last.group(1)!.trim());
    if (!p.isWithin(p.join(project, 'dist'), publishedSdk) ||
        p.basename(publishedSdk) != 'dart-sdk') {
      fail(
        'Build published outside dist/<build-date-time>/dart-sdk: $publishedSdk',
      );
    }
    final dm = p.join(publishedSdk, 'bin/dm');
    smokeCommand = [
      '/usr/bin/sandbox-exec',
      '-f',
      sandbox,
      dm,
      'dart',
      'run',
      '--packages=${p.join(project, 'build/workspace/.dart_tool/package_config.json')}',
      p.join(project, 'dm/test/smoke.dart'),
      '--dm',
      dm,
      '--out',
      p.join(out, 'smoke'),
    ];
    smoke = await Process.run(
      smokeCommand.first,
      smokeCommand.skip(1).toList(),
      workingDirectory: project,
      environment: {
        'PUB_CACHE': cache.path,
        'TMPDIR': p.join(project, 'build/tmp'),
        'PATH':
            '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin',
      },
    );
    final text = '${smoke.stdout}${smoke.stderr}';
    File(p.join(out, 'smoke.log')).writeAsStringSync(text);
    output += text;
  }
  final passed =
      result.exitCode == 0 &&
      smoke?.exitCode == 0 &&
      output.contains('DM_OFFLINE_BUILD_PASS') &&
      output.contains('DM_SMOKE_PASS') &&
      output.contains('DM_SDK_LAYOUT_PASS') &&
      (options['reuse-native'] || output.contains('DM_OFFLINE_NATIVE_PASS'));
  final sourceBuild = passed && !options['reuse-native']
      ? readJson(p.join(project, 'build/metadata/source-build.json'))
      : null;
  saveJson(p.join(out, 'verification.json'), {
    'complete': passed,
    'seed_sha256': seedHash,
    if (passed) 'dm_sha256': hashFile(p.join(publishedSdk!, 'bin/dm')),
    if (passed) 'published_sdk': publishedSdk,
    if (passed) 'intermediate_sdk_removed': true,
    'seed_profile': 'bootstrap-macos-arm64',
    'seed_bytes': File(seed).lengthSync(),
    'native_build': options['reuse-native']
        ? 'reused locked archives'
        : sourceBuild?['native_commands_reused'] == true
        ? 'rebuilt runtimes; verified command archives reused from preceding locked source build'
        : 'rebuilt all native modules from locked sources',
    'source_lock_sha256': hashFile(
      p.join(project, 'required/sources.lock.json'),
    ),
    'host_policy_sha256': hashFile(p.join(project, 'required/host-tools.json')),
    if (sourceBuild != null) 'source_build': sourceBuild,
    'sandbox':
        'network denied; empty Pub cache; SDK helper executable names denied',
    'forbidden_read_paths': forbidden,
    if (passed)
      'stage1_sha256': hashFile(p.join(project, 'build/stages/stage1/dm')),
    if (passed)
      'stage2_sha256': hashFile(p.join(project, 'build/stages/stage2/dm')),
    'checks': [
      {
        'command': command,
        'exit_code': result.exitCode,
        'passed': result.exitCode == 0,
        'log': 'build.log',
      },
      {
        'command': smokeCommand,
        'exit_code': smoke?.exitCode,
        'passed': smoke?.exitCode == 0 && output.contains('DM_SMOKE_PASS'),
        'log': 'smoke.log',
      },
    ],
  });
  if (!passed) fail('Offline build failed:\n$output');
  recordOfflineBootstrap(project, readJson(p.join(out, 'verification.json')));
  print('DM_OFFLINE_VERIFY_PASS $project');
}
