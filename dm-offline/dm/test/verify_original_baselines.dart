// R15: use unpatched upstream commands, never a dm alias as the CLI oracle.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:dart2native/sdk.dart' as sdk;
import 'package:dartdev/dartdev.dart';
import 'package:dartdev/src/vm_interop_handler.dart';
import 'package:dm/src/util.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

// Unpatched AnalyzeCommand still owns argv/protocol/diagnostics. Only locate
// the existing service shell via /bin/sh instead of a separate SDK executable.
class _ReferenceSdk implements sdk.Sdk {
  final sdk.Sdk original;

  _ReferenceSdk(String root) : original = sdk.Sdk.forDirectory(root);

  @override
  String get sdkPath => original.sdkPath;

  @override
  String get version => original.version;

  @override
  String? get revision => original.revision;

  @override
  bool get runFromBuildRoot => false;

  @override
  String get dartAotRuntime => '/bin/sh';

  @override
  String get analysisServerAotSnapshot => original.analysisServerAotSnapshot;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

typedef Observation = ({int code, String stdout, String stderr, String source});

bool sameObservation(Observation actual, Observation upstream) =>
    actual == upstream;

Future<void> main(List<String> arguments) async {
  if (arguments.firstOrNull == '--reference') {
    sdk.embeddedSdk = _ReferenceSdk(arguments[1]);
    final argv = arguments.skip(2).toList();
    final port = RawReceivePort((dynamic message) {
      if (message is List && message.first == 4) {
        (message[1] as SendPort).send(null);
      }
    });
    VmInteropHandler.initialize(port.sendPort);
    try {
      exitCode = await DartdevRunner(argv).run(argv) ?? 0;
    } on UsageException catch (error) {
      stderr.writeln(error);
      exitCode = 64;
    } finally {
      port.close();
      VmInteropHandler.initialize(null);
    }
    return;
  }
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final root = p.dirname(p.dirname(dm));
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new directory under build/');
  }
  Directory(out).createSync(recursive: true);
  final work = Directory(p.join(out, '工作 with spaces'))..createSync();
  final config = (await Isolate.packageConfig)!.toFilePath();
  final script = p.join(
    p.dirname(p.dirname(config)),
    'test/verify_original_baselines.dart',
  );
  final dmHash = hashFile(dm);
  final checks = <Map<String, Object?>>[];
  Map<String, dynamic>? provenance;

  void save(bool complete) => saveJson(p.join(out, 'verification.json'), {
    'complete': complete,
    'dm_sha256': dmHash,
    'baseline_kind': 'locked-unpatched-source',
    'baseline': 'Unpatched Dartdev and dart_style from verified locked archives; shared VM/analyzer/SDK artifacts, no independent official SDK binary',
    'provenance': provenance,
    'checks': checks,
  });

  void check(String name, bool passed, [Object? evidence]) {
    checks.add({'name': name, 'passed': passed, 'evidence': evidence});
    save(false);
    if (!passed) fail('R15 $name\n${jsonEncode(evidence)}');
  }

  final restored = await Process.run('python3', [
    '-B',
    p.join(projectRoot, 'test/prepare_original_tool_baseline.py'),
    '--config',
    config,
    '--out',
    p.join(out, 'upstream'),
  ]);
  check('restore locked unpatched command sources', restored.exitCode == 0, {
    'stdout': restored.stdout,
    'stderr': restored.stderr,
  });
  provenance = readJson(p.join(out, 'upstream/provenance.json'));
  check(
    'source provenance excludes dm implementation and official binary claims',
    provenance['kind'] == 'locked-unpatched-source' &&
        provenance['independent_official_sdk'] == false &&
        (provenance['files'] as Map).keys.every(
          (key) =>
              key.startsWith('dartdev/lib/') ||
              key.startsWith('dart_style/lib/'),
        ),
  );

  // Ensure a future comparator cannot silently ignore a stream, exit code,
  // source mutation, whitespace or Unicode while reporting a green result.
  const observed = (
    code: 0,
    stdout: '中文\n',
    stderr: 'warning\n',
    source: 'void main() {}\n',
  );
  check(
    'comparator accepts equal observations',
    sameObservation(observed, observed),
  );
  for (final changed in [
    (
      code: 1,
      stdout: observed.stdout,
      stderr: observed.stderr,
      source: observed.source,
    ),
    (
      code: 0,
      stdout: observed.stderr,
      stderr: observed.stdout,
      source: observed.source,
    ),
    (code: 0, stdout: '中文', stderr: observed.stderr, source: observed.source),
    (code: 0, stdout: observed.stdout, stderr: '', source: observed.source),
    (code: 0, stdout: observed.stdout, stderr: observed.stderr, source: ''),
  ]) {
    check(
      'comparator rejects a changed observable: $changed',
      !sameObservation(changed, observed),
    );
  }
  final sandbox = File(p.join(out, 'offline.sb'))
    ..writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');
  final env = {
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_DATA_HOME': p.join(out, 'data'),
    'PUB_CACHE': p.join(out, 'pub-cache'),
    'ANALYZER_STATE_LOCATION_OVERRIDE': p.join(out, 'analyzer'),
    'DART_VM_OPTIONS': '',
    'NO_COLOR': '1',
    'TERM': 'dumb',
  };
  final source = File(p.join(work.path, 'main.dart'));
  File(p.join(work.path, 'pubspec.yaml'))
      .writeAsStringSync('name: r15_fixture\nenvironment:\n  sdk: ^3.14.0\n');

  Future<Observation> run(List<String> command, {String? input}) async {
    final process = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox.path, dm, ...command],
      workingDirectory: work.path,
      environment: env,
    );
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    if (input != null) process.stdin.write(input);
    await process.stdin.close();
    try {
      final code = await process.exitCode.timeout(const Duration(minutes: 3));
      return (
        code: code,
        stdout: await stdoutFuture,
        stderr: await stderrFuture,
        source: source.existsSync() ? source.readAsStringSync() : '',
      );
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      rethrow;
    }
  }

  final snapshot = p.join(out, 'reference.aot');
  final compiled = await run([
    'dart',
    'compile',
    'aot-snapshot',
    '--packages=${p.join(out, 'upstream/package_config.json')}',
    '-o',
    snapshot,
    script,
  ]);
  check('compile unpatched source oracle offline', compiled.code == 0, {
    'stdout': compiled.stdout,
    'stderr': compiled.stderr,
  });

  Future<void> compare(
    String name,
    List<String> argv,
    String contents, {
    String? input,
    int? expected,
  }) async {
    source.writeAsStringSync(contents);
    final upstream = await run([
      'dartaotruntime',
      snapshot,
      '--reference',
      root,
      ...argv,
    ], input: input);
    source.writeAsStringSync(contents);
    final actual = await run(['dart', ...argv], input: input);

    Map<String, Object> json(Observation value) => {
      'exit_code': value.code,
      'stdout': value.stdout,
      'stderr': value.stderr,
      'source_after': value.source,
    };

    check(
      name,
      sameObservation(actual, upstream) &&
          (expected == null || upstream.code == expected),
      {
        'arguments': argv,
        'stdin': input,
        'actual': json(actual),
        'upstream': json(upstream),
      },
    );
  }

  const formatted = 'void main() {}\n';
  const unformatted = 'void main(){print("中文");}\n';
  for (final entry in {
    'valid': formatted,
    'error': 'void main() { missing(); }\n',
    'warning': "import 'dart:io';\nvoid main() {}\n",
  }.entries) {
    for (final options in [
      ['--format=machine'],
      ['--format', 'json'],
      ['--format=machine', '--no-fatal-warnings'],
      ['--format=json', '--format=machine'],
    ]) {
      await compare(
        'analyze ${entry.key} $options',
        ['analyze', ...options, 'main.dart'],
        entry.value,
        expected: entry.key == 'error'
            ? 3
            : entry.key == 'warning' && !options.contains('--no-fatal-warnings')
            ? 2
            : 0,
      );
    }
  }
  for (final options in [
    ['--summary=none', '--output=show'],
    ['--summary=none', '--output=none', '--set-exit-if-changed'],
    ['--summary=none', '--output=write'],
    ['--summary=none', '--output=none', '--output=show'],
    [
      '--summary=none',
      '--line-length',
      '40',
      '--line-length=80',
      '--output=show',
    ],
  ]) {
    await compare(
      'format $options',
      ['format', ...options, 'main.dart'],
      unformatted,
      expected: options.contains('--set-exit-if-changed') ? 1 : 0,
    );
  }
  for (final options in [
    ['--summary=line', '--output=json', 'main.dart'],
    ['--stdin-name=input.dart', 'main.dart'],
    ['--line-length=0', 'main.dart'],
  ]) {
    await compare(
      'formatter conflicting or invalid options $options',
      ['format', ...options],
      formatted,
      expected: 64,
    );
  }
  await compare(
    'formatter refuses write mode on stdin',
    ['format', '--output=write'],
    formatted,
    input: unformatted,
    expected: 64,
  );
  await compare(
    'formatter already formatted check succeeds',
    [
      'format',
      '--summary=none',
      '--output=none',
      '--set-exit-if-changed',
      'main.dart',
    ],
    formatted,
    expected: 0,
  );
  await compare(
    'formatter syntax failure',
    ['format', '--summary=none', 'main.dart'],
    'void main( {\n',
    expected: 65,
  );
  await compare(
    'formatter stdin separate value',
    [
      'format',
      '--summary=none',
      '--output=show',
      '--stdin-name',
      'input 中文 with spaces.dart',
    ],
    formatted,
    input: unformatted,
    expected: 0,
  );
  await compare(
    'formatter stdin equals value',
    [
      'format',
      '--summary=none',
      '--output=show',
      '--stdin-name=input 中文 with spaces.dart',
    ],
    formatted,
    input: unformatted,
    expected: 0,
  );
  for (final command in ['analyze', 'format']) {
    for (final options in [
      ['--help'],
      ['--not-a-real-option'],
      ['missing.dart'],
    ]) {
      await compare(
        '$command $options',
        [command, ...options],
        formatted,
        expected:
            options.first == '--help' ||
                (command == 'format' && options.first == 'missing.dart')
            ? 0
            : 64,
      );
    }
  }
  // Compile/build policy regressions have real output/runtime suites alongside
  // this test. Their parser/help/error baseline must also be upstream-owned.
  for (final argv in [
    ['build', 'cli', '--help'],
    ['build', 'cli', '--not-a-real-option'],
    ['compile', 'aot-snapshot', '--help'],
    ['compile', 'exe', '--help'],
    ['compile', 'kernel', '--not-a-real-option'],
  ]) {
    await compare(
      'upstream command validation $argv',
      argv,
      formatted,
      expected: argv.last == '--help' ? 0 : 64,
    );
  }
  save(true);
  print('DM_ORIGINAL_BASELINES_PASS ${checks.length} checks');
}
