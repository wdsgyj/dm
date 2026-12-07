// Exercise the official command implementations through a finished SDK.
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
  if (Directory(out).existsSync() || !p.isWithin(buildRoot, out))
    fail('Use a new output directory inside build/');
  Directory(out).createSync(recursive: true);
  final dmHash = hashFile(dm);
  final checks = <Map<String, dynamic>>[];

  Future<String> run(
    List<String> arguments, {
    String? cwd,
    int expected = 0,
    String? contains,
    Map<String, String> environment = const {},
  }) async {
    final process = await Process.start(
      dm,
      ['dart', ...arguments],
      workingDirectory: cwd ?? out,
      environment: {
        'DART_SUPPRESS_ANALYTICS': 'true',
        'DART_DATA_HOME': p.join(out, 'dart-data'),
        'ANALYZER_STATE_LOCATION_OVERRIDE': p.join(out, 'analyzer-state'),
        ...environment,
      },
    );
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(minutes: 4),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final output = '${await stdoutFuture}${await stderrFuture}';
    final log = '${checks.length.toString().padLeft(3, '0')}.log';
    File(p.join(out, log)).writeAsStringSync(output);
    final passed =
        code == expected && (contains == null || output.contains(contains));
    checks.add({
      'arguments': arguments,
      'cwd': cwd,
      'exit_code': code,
      'expected': expected,
      'passed': passed,
      'log': log,
    });
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': dmHash,
      'checks': checks,
    });
    if (!passed)
      fail('dart $arguments failed ($code, expected $expected):\n$output');
    return output;
  }

  for (final command in ['create', 'fix', 'migrate', 'doc', 'info']) {
    await run([command, '--help'], contains: 'Usage: dart $command');
    await run([command, '--dm-invalid-option'], expected: 64);
  }
  await run(['help', 'create'], contains: 'Usage: dart create');
  await run(['--verbose', 'create', '--help'], contains: '--template');
  final templates =
      jsonDecode(await run(['create', '--list-templates'])) as List;
  for (final template in templates) {
    final name = template['name'] as String;
    await run([
      'create',
      '--no-pub',
      '-t',
      name,
      'template_${name.replaceAll('-', '_')}',
    ]);
  }
  await run(
    ['create', '--no-pub', 'template_console'],
    expected: 73,
    contains: 'already exists',
  );
  await run(['create', '--no-pub', '123-invalid'], expected: 73);
  await run(['create', '--no-pub', '--force', 'template_console']);

  // Exercise default pub get against a test-only local registry, without
  // depending on pub.dev availability or adding production tool dependencies.
  final registry = p.join(out, 'registry');
  final lintPackage = p.join(registry, 'lints');
  Directory(p.join(lintPackage, 'lib')).createSync(recursive: true);
  final lintSpec = {
    'name': 'lints',
    'version': '6.0.0',
    'environment': {'sdk': '^3.8.0'},
  };
  File(p.join(lintPackage, 'pubspec.yaml'))
      .writeAsStringSync(jsonEncode(lintSpec));
  File(p.join(lintPackage, 'lib/recommended.yaml'))
      .writeAsStringSync('linter: {rules: []}\n');
  final lintArchive = p.join(registry, 'lints.tar.gz');
  final tar = await Process.run('/usr/bin/tar', [
    '-czf',
    lintArchive,
    '-C',
    lintPackage,
    '.',
  ]);
  if (tar.exitCode != 0) fail('Cannot prepare local registry fixture');
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final url = 'http://127.0.0.1:${server.port}';
  var metadataRequests = 0;
  server.listen((request) async {
    if (request.uri.path == '/api/packages/lints') {
      metadataRequests++;
      final version = {
        'version': '6.0.0',
        'pubspec': lintSpec,
        'archive_url': '$url/lints.tar.gz',
        'archive_sha256': hashFile(lintArchive),
        'published': '2026-01-01T00:00:00Z',
      };
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'name': 'lints',
          'latest': version,
          'versions': [version],
        }),
      );
    } else if (request.uri.path == '/lints.tar.gz') {
      request.response.add(File(lintArchive).readAsBytesSync());
    } else if (request.uri.path.endsWith('/advisories')) {
      request.response.write('{"advisories":[]}');
    } else {
      request.response.statusCode = HttpStatus.notFound;
    }
    await request.response.close();
  });
  try {
    await run(
      ['create', '--template=console-simple', 'default_pub'],
      environment: {'PUB_HOSTED_URL': url},
      contains: 'Created project',
    );
    if (metadataRequests == 0 ||
        !File(p.join(out, 'default_pub/.dart_tool/package_config.json'))
            .existsSync()) {
      fail('create did not run the linked pub implementation');
    }
  } finally {
    await server.close(force: true);
  }

  final project = p.join(out, 'project with spaces');
  Directory(p.join(project, 'lib')).createSync(recursive: true);
  File(p.join(project, 'pubspec.yaml')).writeAsStringSync(
    'name: integrated_tools\nversion: 1.0.0\nenvironment:\n  sdk: ^3.12.0\n',
  );
  await run(['pub', 'get', '--offline'], cwd: project);
  final code = File(p.join(project, 'lib/integrated_tools.dart'));
  code.writeAsStringSync(
    "import 'dart:math';\n/// Adds two numbers.\nint add(int a, int b) => a + b;\n",
  );
  final original = code.readAsStringSync();
  await run(['fix', '--dry-run'], cwd: project, contains: 'unused_import');
  if (code.readAsStringSync() != original) fail('fix dry-run changed source');
  await run(['fix', '--apply', '--code=unused_import'], cwd: project);
  if (code.readAsStringSync().contains('dart:math'))
    fail('fix did not remove unused import');
  await run(['fix', '--dry-run'], cwd: project, contains: 'Nothing to fix');
  await run(
    ['--suppress-analytics', 'fix', '--dry-run'],
    cwd: project,
    contains: 'Nothing to fix',
  );
  final spec = File(p.join(project, 'pubspec.yaml'));
  final originalSpec = spec.readAsStringSync();
  await run(['migrate', '--dry-run', '--target-sdk=3.13.0'], cwd: project);
  if (spec.readAsStringSync() != originalSpec)
    fail('migrate dry-run changed pubspec');
  await run(['migrate', '--apply', '--target-sdk=3.13.0'], cwd: project);
  if (!spec.readAsStringSync().contains('3.13.0'))
    fail('migrate did not update SDK constraint');
  await run(['migrate'], cwd: project, expected: 64);
  await run(
    ['fix', '--apply', '--dry-run'],
    cwd: project,
    contains: 'Usage: dart fix',
  );
  final docs = p.join(project, 'generated docs');
  await run(['doc', '--output', docs], cwd: project, contains: 'Success!');
  for (final name in ['index.html', 'integrated_tools/add.html']) {
    if (!File(p.join(docs, name)).existsSync())
      fail('Missing generated documentation: $name');
  }
  if (!Directory(p.join(docs, 'static-assets')).existsSync())
    fail('Missing dartdoc assets');
  await run(
    ['doc', '--dry-run', '--validate-links'],
    cwd: project,
    expected: 64,
  );
  await run(['info'], cwd: project, contains: 'Project info');
  await run(
    ['info', '--no-remove-file-paths'],
    cwd: project,
    contains: 'Dart 3.14.2',
  );
  await run(['info', 'record-performance', '--help'], contains: '--output-dir');
  await run(
    ['test'],
    cwd: project,
    expected: 65,
    contains: 'dev_dependency on package:test',
  );

  await run([
    'info',
    'record-performance',
    '--tag=dm-integration-no-match',
    '--output-dir',
    p.join(out, 'performance'),
  ], contains: 'matched 0 processes');

  // This is the project's chosen package:test, resolved from locked source
  // dependencies; test runner code is never baked into dm.
  final vendor = p.join(buildRoot, 'vendor');
  final packageNames = Directory(vendor)
      .listSync()
      .whereType<Directory>()
      .map((dir) => p.basename(dir.path));
  spec.writeAsStringSync(
    jsonEncode({
      'name': 'integrated_tools',
      'version': '1.0.0',
      'environment': {'sdk': '^3.14.0'},
      'dev_dependencies': {
        'test': {'path': p.join(vendor, 'test')},
      },
      'dependency_overrides': {
        for (final name in packageNames) name: {'path': p.join(vendor, name)},
      },
    }),
  );
  await run(['pub', 'get', '--offline'], cwd: project);
  Directory(p.join(project, 'test')).createSync();
  File(p.join(project, 'test/pass_test.dart')).writeAsStringSync("""
import 'package:test/test.dart';
void main() {
  test('synchronous', () { expect(2 + 3, 5); });
  test('async timer', () async {
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect('hello', startsWith('he'));
  });
  test('assertions enabled by test runner', () {
    var enabled = false;
    assert(enabled = true);
    expect(enabled, isTrue);
  });
}
""");
  File(p.join(project, 'test/other_test.dart')).writeAsStringSync(
    "import 'package:test/test.dart';\nvoid main() { test('second suite', () {expect(42, 42);}); }\n",
  );
  await run(
    ['test', '--reporter=expanded'],
    cwd: project,
    contains: 'All tests passed!',
  );
  await run(
    ['test', '--name=async timer', '--reporter=expanded'],
    cwd: project,
    contains: 'All tests passed!',
  );
  await run(['test', '--help'], cwd: project, contains: '--reporter');
  final cached = File(
    p.join(project, '.dart_tool/dartdev/bin/test/bin/test.dart.snapshot'),
  );
  if (!cached.existsSync())
    fail('Official test runner compilation cache missing');
  await run(
    ['test', '--reporter=json'],
    cwd: project,
    contains: '"success":true',
  );
  File(p.join(project, '.dart_tool/package_config.json')).deleteSync();
  await run(
    ['test', '--reporter=expanded'],
    cwd: project,
    contains: 'All tests passed!',
  );
  final workspace = p.join(out, 'test workspace');
  final member = p.join(workspace, 'member');
  Directory(p.join(member, 'test')).createSync(recursive: true);
  final workspaceSpec =
      jsonDecode(spec.readAsStringSync()) as Map<String, dynamic>;
  workspaceSpec['name'] = 'test_workspace';
  workspaceSpec['workspace'] = ['member'];
  File(p.join(workspace, 'pubspec.yaml'))
      .writeAsStringSync(jsonEncode(workspaceSpec));
  File(p.join(member, 'pubspec.yaml')).writeAsStringSync(
    jsonEncode({
      'name': 'workspace_member',
      'environment': {'sdk': '^3.14.0'},
      'resolution': 'workspace',
      'dev_dependencies': {'test': 'any'},
    }),
  );
  File(p.join(member, 'test/member_test.dart')).writeAsStringSync(
    "import 'package:test/test.dart';\nvoid main() { test('workspace member', () => expect(1, 1)); }\n",
  );
  await run(['pub', 'get', '--offline'], cwd: workspace);
  await run(
    ['test', '--reporter=expanded'],
    cwd: member,
    contains: 'All tests passed!',
  );
  File(p.join(project, 'test/fail_test.dart')).writeAsStringSync(
    "import 'package:test/test.dart';\nvoid main() {test('intentional failure', () { expect(1, 2); });}\n",
  );
  await run(
    ['test', '--reporter=expanded'],
    cwd: project,
    expected: 1,
    contains: 'Some tests failed',
  );
  await run(['test', '--dm-invalid-option'], cwd: project, expected: 64);
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': dmHash,
    'checks': checks,
  });
  print('DM_DARTDEV_PASS ${checks.length} checks');
}
