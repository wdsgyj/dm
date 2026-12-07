// Verify package:test orchestration with real standalone AOT suite processes.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final options =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(options['dm']).resolveSymbolicLinksSync();
  final out = Directory(options['out']).absolute.path;
  if (Directory(out).existsSync() || !p.isWithin(buildRoot, out))
    fail('Use a new output directory inside build/');
  Directory(out).createSync(recursive: true);
  final checks = <Map<String, dynamic>>[];
  var lastStdout = '';

  Future<String> run(
    List<String> args, {
    String? cwd,
    int expected = 0,
    String? contains,
  }) async {
    final process = await Process.start(
      dm,
      args,
      workingDirectory: cwd ?? out,
      environment: {
        'DART_SUPPRESS_ANALYTICS': 'true',
        'PUB_CACHE': p.join(buildRoot, 'cache/pub'),
      },
    );
    final output = process.stdout.transform(utf8.decoder).join();
    final errors = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(minutes: 5),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    lastStdout = await output;
    final text = '$lastStdout${await errors}';
    final pass =
        code == expected && (contains == null || text.contains(contains));
    File(p.join(out, '${checks.length}.log')).writeAsStringSync(text);
    checks.add({
      'arguments': args,
      'exit_code': code,
      'passed': pass,
      'contains': contains,
    });
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': hashFile(dm),
      'checks': checks,
    });
    if (!pass) fail('AOT test command failed: $args ($code)\n$text');
    return text;
  }

  final project = p.join(out, '工程 with spaces');
  Directory(p.join(project, 'test')).createSync(recursive: true);
  final vendor = p.join(buildRoot, 'vendor');
  final dependency = Directory(p.join(out, 'local dependency', 'lib'))
    ..createSync(recursive: true);
  saveJson(p.join(dependency.parent.path, 'pubspec.yaml'), {
    'name': 'cache_dependency',
    'environment': {'sdk': '^3.14.0'},
  });
  final dependencySource = File(p.join(dependency.path, 'value.dart'))
    ..writeAsStringSync('int value() => 42;\n');
  saveJson(p.join(project, 'pubspec.yaml'), {
    'name': 'aot_test_project',
    'environment': {'sdk': '^3.14.0'},
    'dev_dependencies': {
      'cache_dependency': {'path': dependency.parent.path},
      'test': {'path': p.join(vendor, 'test')},
    },
    'dependency_overrides': {
      for (final d in Directory(vendor).listSync().whereType<Directory>())
        p.basename(d.path): {'path': d.path},
    },
  });
  await run(['run', 'test', '-h'], contains: 'AOT executables');
  await run(['run', 'test', '-C', project], expected: 65, contains: 'pub get');
  await run(['dart', 'pub', 'get', '--offline'], cwd: project);
  final specHash = hashFile(p.join(project, 'pubspec.yaml'));
  File(p.join(project, 'asset.txt')).writeAsStringSync('relative asset');
  File(p.join(project, 'test/pass_test.dart')).writeAsStringSync(r'''
import 'dart:io';
import 'dart:isolate';
import 'package:test/test.dart';
import 'package:cache_dependency/value.dart' as dependency;
void main() {
  var count = 0;
  setUp(() { count++; });
  tearDown(() { expect(count, greaterThan(0)); });
  test('AOT execution and relative assets', () {
    expect(Platform.resolvedExecutable, isNot(contains('/bin/dm')));
    expect(Platform.resolvedExecutable, contains('/aot/test'));
    expect(dependency.value(), 42);
    expect(Platform.script.scheme, 'file');
    expect(File('asset.txt').readAsStringSync(), 'relative asset');
    var asserts = false; assert(asserts = true); expect(asserts, isFalse);
    print('ACTUAL_AOT_EXECUTABLE=${Platform.resolvedExecutable}');
  }, tags: ['aot']);
  test('async and child isolate', () async {
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(await Isolate.run(() => 6 * 7), 42);
  });
  test('skip respected', () => fail('should not execute'), skip: 'intentional');
}
''');
  File(p.join(project, r'test/other$suite_test.dart')).writeAsStringSync(
    "import 'package:test/test.dart';\nvoid main() { test('other suite', () => expect(2+3, 5)); }\n",
  );
  File(p.join(project, 'dart_test.yaml')).writeAsStringSync('tags:\n  aot:\n');
  await run([
    'run',
    'test',
    '-C',
    project,
    '--reporter=expanded',
  ], contains: 'All tests passed!');
  final defaultOut = Directory(p.join(project, 'build/dmr-test'));
  final firstRun = p.join(defaultOut.path, 'current');
  final record = readJson(p.join(firstRun, 'run.json'));
  if (record['exit_code'] != 0 ||
      record['test_execution'] != 'aot' ||
      record['asserts'] != false)
    fail('Invalid AOT run record');
  final binaries = Directory(p.join(defaultOut.path, 'suites'))
      .listSync(recursive: true)
      .whereType<File>()
      .where(
        (f) =>
            p.basename(f.path) == 'test' &&
            p.basename(p.dirname(f.path)) == 'aot',
      )
      .toList();
  if (binaries.length != 2) fail('Expected standalone binary for each suite');
  for (final binary in binaries) {
    final manifest = readJson('${binary.path}.manifest.json');
    if (manifest['asserts'] != false || manifest['runtime_mode'] != 'release')
      fail('Wrong suite build mode');
  }

  Map<String, dynamic> latest(Directory root) =>
      readJson(p.join(root.path, 'current/run.json'));

  void expectCache(Directory root, int hits, int builds) {
    final record = latest(root);
    if (record['cache_hits'] != hits || record['cache_builds'] != builds) {
      fail(
        'Unexpected cache reuse: $record; expected hits=$hits builds=$builds',
      );
    }
    if (root.listSync().whereType<Directory>().any(
      (d) => p.basename(d.path).startsWith('run-'),
    )) {
      fail('Run directories accumulate');
    }
  }

  final passSuite = Directory(p.join(defaultOut.path, 'suites'))
      .listSync()
      .whereType<Directory>()
      .singleWhere(
        (d) =>
            readJson(p.join(d.path, 'suite.json'))['path'] ==
            'test/pass_test.dart',
      );
  final binary = File(p.join(passSuite.path, 'aot/test'));
  final binaryTime = binary.lastModifiedSync();
  final binaryHash = hashFile(binary.path);
  expectCache(defaultOut, 0, 2);
  // Migrate old run-* output, but preserve unrelated similarly named folders.
  final legacy = Directory(p.join(defaultOut.path, 'run-legacy'))..createSync();
  saveJson(p.join(legacy.path, 'run.json'), {
    'test_execution': 'aot',
    'controller_execution': 'jit',
  });
  final unrelated = Directory(p.join(defaultOut.path, 'run-user'))
    ..createSync();
  File(p.join(unrelated.path, 'keep.txt')).writeAsStringSync('keep');
  await run(['run', 'test', '-C', project, '--reporter=expanded']);
  // The unrelated directory is allowed; only managed history is removed.
  if (legacy.existsSync() || !unrelated.existsSync())
    fail('Unsafe legacy cleanup');
  unrelated.deleteSync(recursive: true);
  expectCache(defaultOut, 2, 0);
  if (binary.lastModifiedSync() != binaryTime ||
      hashFile(binary.path) != binaryHash) {
    fail('A cache hit rebuilt the executable');
  }
  // Pipeline state participates in the cache key; equivalent selectors reuse
  // the same executable, while disabling replaces it in the same location.
  await run([
    'run',
    'test',
    '-C',
    project,
    'test/pass_test.dart',
    '-pipeline=+constant-obfuscation',
  ]);
  expectCache(defaultOut, 0, 1);
  if ((readJson('${binary.path}.manifest.json')['kernel_transforms'] as List)
          .single !=
      'constant-obfuscation')
    fail('Test pipeline was not applied');
  final pipelineReport = File(
    p.join(
      passSuite.path,
      'aot/pipeline/dm_constant_obfuscation/test/report.json',
    ),
  );
  if (!pipelineReport.existsSync() ||
      (readJson(pipelineReport.path)['summary']['total'] as int) == 0) {
    fail('AOT suite pipeline report missing or empty');
  }
  final reportHash = hashFile(pipelineReport.path),
      reportTime = pipelineReport.lastModifiedSync();
  final indexedOutputs =
      readJson(p.join(passSuite.path, 'cache.json'))['outputs'] as Map;
  if (indexedOutputs[pipelineReport.path] != reportHash)
    fail('Pipeline report not included in cache validation');
  await run([
    'run',
    'test',
    '-C',
    project,
    'test/pass_test.dart',
    '-pipeline=-constant-obfuscation',
    '-pipeline=constant-obfuscation',
  ]);
  expectCache(defaultOut, 1, 0);
  if (hashFile(pipelineReport.path) != reportHash ||
      pipelineReport.lastModifiedSync() != reportTime) {
    fail('Cache hit replaced pipeline reports');
  }
  pipelineReport.deleteSync();
  await run([
    'run',
    'test',
    '-C',
    project,
    'test/pass_test.dart',
    '-pipeline=+constant-obfuscation',
  ]);
  expectCache(defaultOut, 0, 1);
  if (!pipelineReport.existsSync())
    fail('Missing audit report was not regenerated');
  await run([
    'run',
    'test',
    '-C',
    project,
    'test/pass_test.dart',
    '-pipeline=-constant-obfuscation',
  ]);
  expectCache(defaultOut, 0, 1);
  if ((readJson('${binary.path}.manifest.json')['kernel_transforms'] as List)
      .isNotEmpty)
    fail('Disabled test pipeline was applied');
  if (pipelineReport.existsSync())
    fail('Disabled test pipeline left stale reports');
  // Hash content, so timestamp-preserving edits invalidate the right suite.
  final dependencyTime = dependencySource.lastModifiedSync();
  dependencySource.writeAsStringSync('int value() => 43;\n');
  dependencySource.setLastModifiedSync(dependencyTime);
  await run(
    ['run', 'test', '-C', project, 'test/pass_test.dart'],
    expected: 1,
    contains: 'Some tests failed',
  );
  expectCache(defaultOut, 0, 1);
  if (binary.path != p.join(passSuite.path, 'aot/test') ||
      hashFile(binary.path) == binaryHash) {
    fail('Stale dependency machine code reused');
  }
  dependencySource.writeAsStringSync('int value() => 42;\n');
  await run(['run', 'test', '-C', project, 'test/pass_test.dart']);
  expectCache(defaultOut, 0, 1);
  await run([
    'run',
    'test',
    '-C',
    project,
    '--name=AOT execution',
    '-v',
    'test/pass_test.dart',
  ], contains: '[aot test cache] hit');
  expectCache(defaultOut, 1, 0);
  // Changing runtime assets requires no compilation; the test still runs again.
  final asset = File(p.join(project, 'asset.txt'))
    ..writeAsStringSync('changed asset');
  await run(['run', 'test', '-C', project, 'test/pass_test.dart'], expected: 1);
  expectCache(defaultOut, 1, 0);
  asset.writeAsStringSync('relative asset');
  // Damaged artifacts and missing symbols must not be accepted as cache hits.
  File(p.join(passSuite.path, 'aot/test.manifest.json'))
      .writeAsStringSync('{}');
  await run(['run', 'test', '-C', project, 'test/pass_test.dart']);
  expectCache(defaultOut, 0, 1);
  final symbols = Directory(
    p.join(passSuite.path, 'aot/symbols/native/test.dSYM'),
  );
  symbols.deleteSync(recursive: true);
  await run(['run', 'test', '-C', project, 'test/pass_test.dart']);
  expectCache(defaultOut, 0, 1);
  final configFile = File(p.join(project, '.dart_tool/package_config.json'));
  final originalConfig = configFile.readAsStringSync();
  configFile.writeAsStringSync('$originalConfig\n');
  await run(['run', 'test', '-C', project, 'test/pass_test.dart']);
  expectCache(defaultOut, 0, 1);
  configFile.writeAsStringSync(originalConfig);
  await run([
    'run',
    'test',
    '-C',
    project,
    '-mode=profile',
    'test/pass_test.dart',
  ]);
  expectCache(defaultOut, 0, 1);
  await run([
    'run',
    'test',
    '-C',
    project,
    '-mode=profile',
    'test/pass_test.dart',
  ]);
  expectCache(defaultOut, 1, 0);
  await run(['run', 'test', '-C', project, 'test/pass_test.dart']);
  expectCache(defaultOut, 0, 1);
  // A syntax error replaces old output and cannot fall back to old code.
  final passSource = File(p.join(project, 'test/pass_test.dart'));
  final originalSource = passSource.readAsStringSync();
  passSource.writeAsStringSync('void main( { syntax error');
  await run(
    ['run', 'test', '-C', project, 'test/pass_test.dart'],
    expected: 1,
    contains: 'AOT compilation failed',
  );
  if (File(p.join(passSuite.path, 'cache.json')).existsSync() ||
      binary.existsSync()) {
    fail('Failed compilation retained a usable stale binary');
  }
  passSource.writeAsStringSync(originalSource);
  await run(['run', 'test', '-C', project, 'test/pass_test.dart']);
  expectCache(defaultOut, 0, 1);
  final deleted = File(p.join(project, r'test/other$suite_test.dart'))
    ..deleteSync();
  await run(['run', 'test', '-C', project]);
  expectCache(defaultOut, 1, 0);
  if (Directory(p.join(defaultOut.path, 'suites'))
          .listSync()
          .whereType<Directory>()
          .length !=
      1) {
    fail('Deleted test cache retained');
  }
  if (Directory(p.join(firstRun, 'tmp')).existsSync())
    fail('Temporary files retained');
  deleted.writeAsStringSync(
    "import 'package:test/test.dart';\nvoid main() { test('other suite', () => expect(2+3, 5)); }\n",
  );

  // Hold a real test open: another invocation must wait before overwriting it.
  final lockingSource = File(p.join(project, 'test/locking_test.dart'))
    ..writeAsStringSync(r"""
import 'dart:async';
import 'dart:io';
import 'package:test/test.dart';
void main() {
  test('holds cache lease', () async {
    File('test-started').writeAsStringSync('ready');
    while (!File('release-test').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
  });
}
""");
  final first = await Process.start(dm, [
    'run',
    'test',
    '-C',
    project,
    'test/locking_test.dart',
  ]);
  final firstOutput = first.stdout.transform(utf8.decoder).join();
  final firstErrors = first.stderr.transform(utf8.decoder).join();
  await first.stdin.close();
  final startedMarker = File(p.join(project, 'test-started'));
  final deadline = DateTime.now().add(const Duration(minutes: 2));
  while (!startedMarker.existsSync()) {
    if (DateTime.now().isAfter(deadline)) {
      first.kill();
      fail('Lock test failed to start');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  final second = await Process.start(dm, [
    'run',
    'test',
    '-C',
    project,
    'test/pass_test.dart',
  ]);
  final secondOutput = second.stdout.transform(utf8.decoder).join();
  final waiting = Completer<void>();
  final secondErrors = StringBuffer();
  final errorsDone = second.stderr.transform(utf8.decoder).listen((chunk) {
    secondErrors.write(chunk);
    if (secondErrors.toString().contains('waiting for the cache lock') &&
        !waiting.isCompleted)
      waiting.complete();
  }).asFuture<void>();
  await second.stdin.close();
  try {
    await waiting.future.timeout(const Duration(seconds: 30));
  } finally {
    File(p.join(project, 'release-test')).writeAsStringSync('release');
  }
  final firstCode = await first.exitCode.timeout(const Duration(minutes: 2));
  final secondCode = await second.exitCode.timeout(const Duration(minutes: 2));
  await errorsDone;
  File(p.join(out, 'concurrent.log')).writeAsStringSync(
    '${await firstOutput}${await firstErrors}${await secondOutput}$secondErrors',
  );
  if (firstCode != 0 || secondCode != 0) fail('Concurrent invocations failed');
  checks.add({
    'scenario': 'concurrent-invocations',
    'passed': true,
    'exit_code': 0,
  });
  expectCache(defaultOut, 1, 0);
  lockingSource.deleteSync();
  final output = p.join(out, 'custom output');
  await run([
    'run',
    'test',
    '-C',
    project,
    '-o',
    output,
    '-mode',
    'profile',
    '-v',
    '--name=AOT execution',
    '--reporter=json',
    'test/pass_test.dart',
  ], contains: 'ACTUAL_AOT_EXECUTABLE=');
  for (final line in const LineSplitter().convert(lastStdout)) {
    if (line.isNotEmpty && jsonDecode(line) is! Map)
      fail('Invalid JSON reporter stdout');
  }
  final profileRun = Directory(p.join(output, 'suites'))
      .listSync()
      .whereType<Directory>()
      .single
      .path;
  final profileManifest = readJson(
    p.join(profileRun, 'aot/test.manifest.json'),
  );
  if (profileManifest['runtime_mode'] != 'profile')
    fail('Profile mode ignored');
  final compileLog = File(p.join(profileRun, 'compile.log')).readAsStringSync();
  if (!compileLog.contains('gen_snapshot') || !compileLog.contains('clang'))
    fail('-v omitted build stage logs');
  await run(
    ['run', 'test', '--tags=aot', '--reporter=expanded', 'test/pass_test.dart'],
    cwd: project,
    contains: 'All tests passed!',
  );
  await run(
    [
      'run',
      'test',
      '-C',
      project,
      '--name=never-matches',
      'test/pass_test.dart',
    ],
    expected: 79,
    contains: 'No tests match',
  );
  File(p.join(project, 'test/fail_test.dart')).writeAsStringSync(
    "import 'package:test/test.dart';\nvoid main(){ test('intentional failure', () => expect(1, 2)); }\n",
  );
  await run(
    ['run', 'test', '-C', project, 'test/fail_test.dart'],
    expected: 1,
    contains: 'Some tests failed',
  );
  File(p.join(project, 'test/broken_test.dart'))
      .writeAsStringSync('void main() { broken syntax }');
  await run(
    ['run', 'test', '-C', project, 'test/broken_test.dart'],
    expected: 1,
    contains: 'AOT compilation failed',
  );
  File(p.join(project, 'test/crash_test.dart'))
      .writeAsStringSync("import 'dart:io';\nvoid main() { exit(17); }\n");
  await run(
    ['run', 'test', '-C', project, 'test/crash_test.dart'],
    expected: 1,
    contains: 'Some tests failed',
  );
  for (final option in [
    '--debug',
    '--coverage=coverage',
    '--compiler=kernel',
    '--platform=chrome',
  ]) {
    await run(
      ['run', 'test', '-C', project, option],
      expected: 64,
      contains: 'dmr test',
    );
  }
  await run(['run', 'test', '-C', project, '--invalid-option'], expected: 64);
  await run(['run', 'test', '-C', project, '-mode=debug'], expected: 64);
  await run(['run', 'test', '-C', out], expected: 64, contains: 'pubspec.yaml');
  final workspace = p.join(out, 'workspace');
  final member = p.join(workspace, 'member');
  Directory(p.join(member, 'test')).createSync(recursive: true);
  final workspaceSpec = readJson(p.join(project, 'pubspec.yaml'));
  workspaceSpec['name'] = 'aot_test_workspace';
  workspaceSpec['workspace'] = ['member'];
  saveJson(p.join(workspace, 'pubspec.yaml'), workspaceSpec);
  saveJson(p.join(member, 'pubspec.yaml'), {
    'name': 'aot_test_member',
    'resolution': 'workspace',
    'environment': {'sdk': '^3.14.0'},
    'dev_dependencies': {'test': 'any'},
  });
  File(p.join(member, 'test/member_test.dart')).writeAsStringSync(
    "import 'package:test/test.dart';\nvoid main() { test('workspace member', () => expect(42, 42)); }\n",
  );
  await run(['dart', 'pub', 'get', '--offline'], cwd: workspace);
  await run([
    'run',
    'test',
    '-C',
    member,
    '--reporter=expanded',
  ], contains: 'All tests passed!');
  File(p.join(member, '-dash_test.dart')).writeAsStringSync(
    "import 'package:test/test.dart';\nvoid main() { test('dash path', () => expect(1, 1)); }\n",
  );
  await run(
    ['run', 'test', '--reporter=expanded', '--', '-dash_test.dart'],
    cwd: member,
    contains: 'All tests passed!',
  );
  if (hashFile(p.join(project, 'pubspec.yaml')) != specHash)
    fail('AOT runner edited pubspec');
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'checks': checks,
  });
  print('DM_AOT_TEST_PASS ${checks.length} checks');
}
