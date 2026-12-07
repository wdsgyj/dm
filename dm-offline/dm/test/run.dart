// Entry point for source checks and final SDK regression suites.
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

import 'support.dart';

Future<void> main(List<String> arguments) async {
  const defaults = [
    'source',
    'patches',
    'smoke',
    'tools',
    'aot',
    'layout',
    'minimal',
    'ohos',
  ];
  final args =
      (ArgParser()
            ..addMultiOption(
              'suite',
              defaultsTo: defaults,
              allowed: [
                ...defaults,
                'offline',
                'android-app',
                'ios-app',
                'audit',
              ],
            )
            ..addOption(
              'sdk',
              help: 'SDK directory; defaults to build/sdk during a build, otherwise the running SDK.',
            )
            ..addOption('out', mandatory: true)
            ..addOption(
              'reference',
              help: 'Official SDK for the optional audit suite.',
            )
            ..addOption('ohos-sdk')
            ..addOption('ohos-device')
            ..addOption('deveco-home')
            ..addOption('android-device')
            ..addOption('ios-simulator')
            ..addFlag('cross', defaultsTo: true)
            ..addFlag('reuse-native', negatable: false)
            ..addFlag('resume', negatable: false)
            ..addMultiOption('forbid-read'))
          .parse(arguments);
  final intermediateSdk = p.join(buildRoot, 'sdk');
  final configuredOhos = Platform.environment['DM_OHOS_SDK']?.trim();
  final ohosSdk =
      args['ohos-sdk'] ??
      (configuredOhos == null || configuredOhos.isEmpty
          ? null
          : configuredOhos);
  final sdk = Directory(
    args['sdk'] ??
        (Directory(intermediateSdk).existsSync()
            ? intermediateSdk
            : p.dirname(p.dirname(Platform.resolvedExecutable))),
  ).absolute.path;
  final dm = p.join(sdk, 'bin/dm');
  final dmHash = File(dm).existsSync() ? hashFile(dm) : null;
  final output = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, output)) fail('Test output must be inside build/');
  if (Directory(output).existsSync() ||
      p.equals(output, sdk) ||
      p.isWithin(sdk, output) ||
      p.equals(output, p.join(projectRoot, 'test')) ||
      p.isWithin(p.join(projectRoot, 'test'), output)) {
    fail('Use a new test output directory outside test/ and the SDK');
  }
  Directory(output).createSync(recursive: true);
  Directory(p.join(buildRoot, 'tmp')).createSync(recursive: true);
  final checks = <Map<String, dynamic>>[];

  Future<void> run(String suite, List<String> command) async {
    print('Running $suite ...');
    final process = await Process.start(
      command.first,
      command.skip(1).toList(),
      workingDirectory: projectRoot,
      environment: {
        'TMPDIR': p.join(buildRoot, 'tmp'),
        'PUB_CACHE': p.join(buildRoot, 'cache/pub'),
        'DART_DATA_HOME': p.join(buildRoot, 'cache/dart-data'),
        'ANALYZER_STATE_LOCATION_OVERRIDE': p.join(
          buildRoot,
          'cache/analyzer-state',
        ),
      },
      mode: ProcessStartMode.inheritStdio,
    );
    final code = await process.exitCode;
    checks.add({
      'suite': suite,
      'command': command,
      'exit_code': code,
      'passed': code == 0,
    });
    saveJson(p.join(output, 'verification.json'), {
      'complete': false,
      'dm_sha256': dmHash,
      'checks': checks,
    });
    if (code != 0) fail('Test suite failed: $suite');
  }

  for (final suite in args['suite'] as List<String>) {
    final out = p.join(output, suite);
    final forbidden = [
      for (final path in args['forbid-read'] as List<String>) ...[
        '--forbid-read',
        path,
      ],
    ];
    switch (suite) {
      case 'source':
        await run(suite, [
          'python3',
          '-B',
          p.join(projectRoot, 'test/source_integrity.py'),
        ]);
      case 'patches':
        await run(suite, [
          'python3',
          '-B',
          '-m',
          'unittest',
          'discover',
          '-s',
          p.join(projectRoot, 'test'),
          '-p',
          '*.py',
        ]);
      case 'offline':
        await run(suite, [
          dm,
          'dart',
          'run',
          '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}',
          p.join(projectRoot, 'test/verify_offline.dart'),
          '--project',
          sourceLayout.root.path,
          '--out',
          out,
          if (args['reuse-native']) '--reuse-native',
          if (args['resume']) '--resume',
          ...forbidden,
        ]);
      case 'minimal':
        await run(suite, [
          dm,
          'dart',
          'run',
          '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}',
          p.join(projectRoot, 'test/verify_minimal.dart'),
          '--seed',
          p.join(projectRoot, '../required/tools/bootstrap/dm'),
          '--out',
          out,
          ...forbidden,
        ]);
      case 'layout':
        await run(suite, [
          dm,
          'dart',
          'run',
          '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}',
          p.join(projectRoot, 'test/verify_sdk_layout.dart'),
          '--sdk',
          sdk,
          '--out',
          out,
        ]);
      case 'ohos':
        await run(suite, [
          dm,
          'dart',
          'run',
          '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}',
          p.join(projectRoot, 'test/verify_ohos.dart'),
          '--dm',
          dm,
          '--out',
          out,
          if (ohosSdk != null) ...['--ohos-sdk', ohosSdk],
          if (args['deveco-home'] != null) ...[
            '--deveco-home',
            args['deveco-home'],
          ],
          if (args['ohos-device'] != null) ...[
            '--ohos-device',
            args['ohos-device'],
          ],
        ]);
      case 'audit':
        if (args['reference'] == null)
          fail('audit requires --reference <official SDK>');
        await run(suite, [
          dm,
          'dart',
          'run',
          '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}',
          p.join(projectRoot, 'test/audit_sdk.dart'),
          '--sdk',
          sdk,
          '--reference',
          args['reference'],
          '--out',
          out,
        ]);
      case 'android-app':
      case 'ios-app':
        for (final mode in ['release', 'profile']) {
          await run('$suite-$mode', [
            dm,
            'dart',
            'run',
            '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}',
            p.join(projectRoot, 'test/app_check.dart'),
            '--dm',
            dm,
            '--out',
            '$out-$mode',
            '--target',
            suite == 'android-app' ? 'android-arm64' : 'ios-simulator-arm64',
            '--runtime-mode',
            mode,
            if (args['android-device'] != null) ...[
              '--android-device',
              args['android-device'],
            ],
            if (args['ios-simulator'] != null) ...[
              '--ios-simulator',
              args['ios-simulator'],
            ],
          ]);
        }
      default:
        final script = {
          'smoke': 'smoke.dart',
          'tools': 'verify_tools.dart',
          'aot': 'verify.dart',
        }[suite]!;
        await run(suite, [
          dm,
          'dart',
          'run',
          '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}',
          p.join(projectRoot, 'test', script),
          '--dm',
          dm,
          '--out',
          out,
          if (suite == 'aot') ...[
            if (!args['cross']) '--no-cross',
            if (args['android-device'] != null) ...[
              '--android-device',
              args['android-device'],
            ],
            if (args['ios-simulator'] != null) ...[
              '--ios-simulator',
              args['ios-simulator'],
            ],
          ],
        ]);
        if (suite == 'aot' && args['android-device'] != null) {
          await run('exe-android', [
            dm,
            'dart',
            'run',
            '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}',
            p.join(projectRoot, 'test/verify_exe_android.dart'),
            '--dm',
            dm,
            '--out',
            p.join(output, 'exe-android'),
            '--android-device',
            args['android-device'],
          ]);
        }
    }
  }
  saveJson(p.join(output, 'verification.json'), {
    'complete': true,
    'dm_sha256': dmHash,
    'checks': checks,
  });
  print('DM_TESTS_PASS ${checks.length} suites');
}
