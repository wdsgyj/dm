// Official build/install workflows, isolated from the host's global tools.
import 'dart:convert';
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
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new output directory inside build/');
  }
  Directory(out).createSync(recursive: true);
  final data = p.join(out, 'dart-data');
  final installedBin = p.join(data, 'install/bin');
  final checks = <Map<String, dynamic>>[];

  Future<String> command(
    List<String> command, {
    String? cwd,
    int expected = 0,
    String? contains,
    Map<String, String> environment = const {},
  }) async {
    final process = await Process.start(
      command.first,
      command.skip(1).toList(),
      workingDirectory: cwd ?? out,
      environment: {
        'DART_DATA_HOME': data,
        'DART_SUPPRESS_ANALYTICS': 'true',
        'PUB_CACHE': p.join(out, 'pub-cache'),
        'TMPDIR': p.join(buildRoot, 'tmp/'),
        'PATH': '$installedBin:${Platform.environment['PATH']}',
        ...environment,
      },
    );
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(minutes: 5),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final output = '${await stdoutFuture}${await stderrFuture}';
    final passed =
        code == expected && (contains == null || output.contains(contains));
    final log = '${checks.length.toString().padLeft(3, '0')}.log';
    File(p.join(out, log)).writeAsStringSync(output);
    checks.add({
      'command': command,
      'cwd': cwd,
      'exit_code': code,
      'expected': expected,
      'passed': passed,
      'log': log,
    });
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': hashFile(dm),
      'baseline_kind': 'artifact-execution',
      'baseline': 'Artifact/install execution and current SDK capability; upstream source comparisons are separate suites',
      'checks': checks,
    });
    if (!passed)
      fail(
        'CLI bundle check failed ($code, expected $expected): $command\n$output',
      );
    return output;
  }

  Future<String> run(
    List<String> args, {
    String? cwd,
    int expected = 0,
    String? contains,
    Map<String, String> environment = const {},
  }) => command(
    [dm, 'dart', ...args],
    cwd: cwd,
    expected: expected,
    contains: contains,
    environment: environment,
  );

  void writePackage(
    String dir,
    String name, {
    String version = '1.0.0',
    Map<String, String>? executables,
  }) {
    Directory(p.join(dir, 'bin')).createSync(recursive: true);
    File(p.join(dir, 'pubspec.yaml')).writeAsStringSync(
      jsonEncode({
        'name': name,
        'version': version,
        'environment': {'sdk': '^3.14.0'},
        if (executables != null) 'executables': executables,
      }),
    );
    File(p.join(dir, 'bin/main.dart')).writeAsStringSync('''
import 'dart:io';
Future<void> main(List<String> args) async {
  await Future<void>.delayed(const Duration(milliseconds: 1));
  print('$name $version: \$args');
  var assertions = false;
  assert(assertions = true);
  if (args.contains('assert-status')) print('ASSERTIONS=\$assertions');
  if (args.contains('assert')) assert(false, 'BUNDLE_ASSERTION');
  if (args.contains('failure')) exitCode = 17;
  if (args.contains('throw')) throw StateError('BUNDLE_EXPECTED_ERROR');
}
''');
  }

  for (final command in ['build', 'install', 'installed', 'uninstall']) {
    await run([command, '--help'], contains: 'Usage: dart $command');
    await run([command, '--dm-invalid-option'], expected: 64);
  }
  await run(['build', 'cli', '--help'], contains: '--root-package');
  await run(['help', 'build', 'cli'], contains: '--target');
  await run(['--verbose', 'help', 'install'], contains: '--overwrite');
  await run(['installed'], contains: 'No Dart CLI tools installed');
  await run(['installed', '--all'], contains: 'No Dart CLI tools installed');
  await run(['install'], expected: 64);
  await run(['uninstall'], expected: 64);
  await run(
    ['uninstall', 'dm_missing_cli_fixture'],
    expected: 255,
    contains: 'Did not find',
  );

  final project = p.join(out, 'project with spaces');
  writePackage(
    project,
    'dm_cli_fixture',
    executables: {'dm-fixture': 'main', 'dm-second': 'second'},
  );
  // The complete tools suite has its own ancestor package config. Resolve this
  // independent fixture explicitly instead of inheriting that unrelated graph.
  await run(['pub', 'get', '--offline'], cwd: project);
  await run(['build', 'cli'], cwd: project, contains: 'Generated:');
  final defaultExe = p.join(project, 'build/cli/macos_arm64/bundle/bin/main');
  await command([
    defaultExe,
    'space value',
    '中文',
  ], contains: '[space value, 中文]');
  await command([defaultExe, 'failure'], expected: 17);
  final error = await command(
    [defaultExe, 'throw'],
    expected: 255,
    contains: 'BUNDLE_EXPECTED_ERROR',
  );
  if (!error.contains('main (') || error.contains('isolate_instructions:'))
    fail('Official dart build cli default must retain symbolic Dart stacks');
  if (!Directory(p.join(project, 'build/cli/macos_arm64/bundle/lib'))
      .existsSync()) {
    fail('Missing official bundle/lib layout');
  }
  final custom = p.join(out, 'custom output');
  final depfile = p.join(out, 'bundle.d');
  await run([
    'build',
    'cli',
    '-o',
    custom,
    '--depfile',
    depfile,
    '--packages',
    p.join(project, '.dart_tool/package_config.json'),
  ], cwd: project);
  if (!File(depfile).readAsStringSync().contains('main.dart'))
    fail('Missing bundle depfile input');
  File(p.join(custom, 'stale')).writeAsStringSync('old');
  await run(['build', 'cli', '-o', custom, '--verbosity=error'], cwd: project);
  if (File(p.join(custom, 'stale')).existsSync()) fail('Output not replaced');
  await command([
    p.join(custom, 'bundle/bin/main'),
  ], contains: 'dm_cli_fixture 1.0.0');
  final android = p.join(out, 'android bundle');
  await run([
    'build',
    'cli',
    '--target-os=android',
    '--target-arch=arm64',
    '-o',
    android,
  ], cwd: project);
  final androidBinary = p.join(android, 'bundle/bin/main');
  await command(['/usr/bin/file', androidBinary], contains: 'ELF 64-bit');
  if (!File('$androidBinary.sym').existsSync())
    fail('Missing Android native debug symbols');
  await run(
    ['build', 'cli', '-o', project],
    cwd: project,
    expected: 128,
    contains: 'refuses to delete your project',
  );
  await run(['build', 'cli', '--enable-asserts', '-o', custom], cwd: project);
  await command([
    p.join(custom, 'bundle/bin/main'),
    'assert-status',
  ], contains: 'ASSERTIONS=true');
  await command(
    [p.join(custom, 'bundle/bin/main'), 'assert'],
    expected: 255,
    contains: 'BUNDLE_ASSERTION',
  );
  await run(['build', 'cli', '-o', custom], cwd: project);
  await command([
    p.join(custom, 'bundle/bin/main'),
    'assert-status',
  ], contains: 'ASSERTIONS=false');
  await command([p.join(custom, 'bundle/bin/main'), 'assert']);
  // This SDK lacks a Linux glibc runtime. This is a resource capability
  // assertion; verify_native_targets owns the upstream target comparison.
  await run(
    ['build', 'cli', '--target-os=linux', '-o', custom],
    cwd: project,
    expected: 128,
    contains: 'Unsupported target',
  );
  await run(
    ['build', 'cli', '--target=missing.dart'],
    cwd: project,
    expected: 255,
  );
  File(p.join(project, 'bin/second.dart'))
      .writeAsStringSync("void main() {print('SECOND ENTRY');}\n");
  await run(
    ['build', 'cli'],
    cwd: project,
    expected: 255,
    contains: 'multiple possible targets',
  );
  await run([
    'build',
    'cli',
    '--target=bin/second.dart',
    '-o',
    custom,
  ], cwd: project);
  await command([
    p.join(custom, 'bundle/bin/second'),
  ], contains: 'SECOND ENTRY');

  final hook = File(p.join(project, 'hook/build.dart'))..parent.createSync();
  final marker = p.join(out, 'hook-executed');
  hook.writeAsStringSync(
    "import 'dart:io'; void main() { File(${jsonEncode(marker)}).writeAsStringSync('ran'); throw StateError('BUNDLE_HOOK_FAILURE'); }\n",
  );
  await run(
    ['build', 'cli', '--target=bin/main.dart', '-o', custom],
    cwd: project,
    expected: 255,
    contains: 'BUNDLE_HOOK_FAILURE',
  );
  await run(
    ['install', project],
    expected: 255,
    contains: 'BUNDLE_HOOK_FAILURE',
  );
  if (!File(marker).existsSync()) fail('Native asset hook did not execute');
  hook.deleteSync();

  await run(['install', project], contains: 'Installed:');
  await run(['installed'], contains: 'dm_cli_fixture 1.0.0');
  await command([
    p.join(installedBin, 'dm-fixture'),
    'installed',
  ], contains: '[installed]');
  await command([p.join(installedBin, 'dm-second')], contains: 'SECOND ENTRY');
  Link(p.join(installedBin, 'dm-second')).deleteSync();
  await run(['installed'], contains: '(partially active)');
  Link(p.join(installedBin, 'dm-fixture')).deleteSync();
  await run(['installed'], contains: 'No active Dart CLI tools');
  await run(['installed', '--all'], contains: '(not active)');

  writePackage(
    project,
    'dm_cli_fixture',
    version: '2.0.0',
    executables: {'dm-fixture': 'main'},
  );
  await run([
    'install',
    'dm_cli_fixture@${jsonEncode({'path': project})}',
  ]);
  await run(['installed'], contains: 'dm_cli_fixture 2.0.0');
  await command([p.join(installedBin, 'dm-fixture')], contains: '2.0.0');
  if (Link(p.join(installedBin, 'dm-second')).existsSync())
    fail('Stale executable after upgrade');
  final other = p.join(out, 'other');
  writePackage(other, 'dm_other_cli', executables: {'dm-fixture': 'main'});
  await run(
    ['install', other],
    expected: 255,
    contains: 'Refusing to overwrite',
  );
  await command([
    p.join(installedBin, 'dm-fixture'),
  ], contains: 'dm_cli_fixture 2.0.0');
  await run(['install', '--overwrite', other]);
  await command([p.join(installedBin, 'dm-fixture')], contains: 'dm_other_cli');
  await run(['uninstall', 'dm_cli_fixture']);
  await command([p.join(installedBin, 'dm-fixture')], contains: 'dm_other_cli');
  await run(['uninstall', 'dm_other_cli']);
  await run(['installed', '--all'], contains: 'No Dart CLI tools installed');
  if (Link(p.join(installedBin, 'dm-fixture')).existsSync())
    fail('Executable not removed');

  // Git installs use only a local repository, with no dependency on a remote service.
  final gitProject = p.join(out, 'git project');
  writePackage(
    gitProject,
    'dm_git_cli',
    executables: {'dm-git-fixture': 'main'},
  );
  await command(['/usr/bin/git', 'init', gitProject]);
  await command(['/usr/bin/git', '-C', gitProject, 'add', '.']);
  await command([
    '/usr/bin/git',
    '-C',
    gitProject,
    '-c',
    'user.name=DM Test',
    '-c',
    'user.email=dm-test@invalid',
    '-c',
    'commit.gpgsign=false',
    'commit',
    '-m',
    'fixture',
  ]);
  await run([
    'install',
    'dm_git_cli@${jsonEncode({
      'git': {'url': gitProject},
    })}',
  ]);
  await run(['installed'], contains: 'from Git repository');
  await command([
    p.join(installedBin, 'dm-git-fixture'),
  ], contains: 'dm_git_cli');
  await run(['uninstall', 'dm_git_cli']);

  // Exercise hosted package resolution against a loopback-only registry.
  final hosted = p.join(out, 'hosted');
  writePackage(
    hosted,
    'dm_hosted_cli',
    executables: {'dm-hosted-fixture': 'main'},
  );
  final archive = p.join(out, 'hosted.tar.gz');
  await command(['/usr/bin/tar', '-czf', archive, '-C', hosted, '.']);
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final url = 'http://127.0.0.1:${server.port}';
  server.listen((request) async {
    if (request.uri.path == '/api/packages/dm_hosted_cli') {
      final version = {
        'version': '1.0.0',
        'pubspec': jsonDecode(
          File(p.join(hosted, 'pubspec.yaml')).readAsStringSync(),
        ),
        'archive_url': '$url/package.tar.gz',
        'archive_sha256': hashFile(archive),
        'published': '2026-01-01T00:00:00Z',
      };
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'name': 'dm_hosted_cli',
          'latest': version,
          'versions': [version],
        }),
      );
    } else if (request.uri.path == '/package.tar.gz') {
      request.response.add(File(archive).readAsBytesSync());
    } else if (request.uri.path.endsWith('/advisories')) {
      request.response.write('{"advisories":[]}');
    } else {
      request.response.statusCode = HttpStatus.notFound;
    }
    await request.response.close();
  });
  try {
    await run(
      ['install', 'dm_hosted_cli@^1.0.0'],
      environment: {'PUB_HOSTED_URL': url},
    );
    await run(['installed'], contains: 'dm_hosted_cli 1.0.0');
    await command([
      p.join(installedBin, 'dm-hosted-fixture'),
    ], contains: 'dm_hosted_cli');
    await run(['uninstall', 'dm_hosted_cli']);
  } finally {
    await server.close(force: true);
  }
  await run(['installed', '--all'], contains: 'No Dart CLI tools installed');
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'baseline_kind': 'artifact-execution',
    'baseline': 'Artifact/install execution and current SDK capability; upstream source comparisons are separate suites',
    'checks': checks,
  });
  print('DM_CLI_BUNDLES_PASS ${checks.length} checks');
}
