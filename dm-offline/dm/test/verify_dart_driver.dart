// R13: compare the adapter against the locked native C++ parser, then execute
// real commands under a network/helper-executable sandbox.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:dartdev/dartdev.dart';
import 'package:dart2native/sdk.dart' as sdk;
import 'package:dm/src/original_dart_arguments.dart';
import 'package:dm/src/util.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

Future<void> main(List<String> arguments) async {
  // Pure upstream Dartdev validation/help, after the ORIGINAL native partition.
  if (arguments.firstOrNull == '--upstream') {
    sdk.embeddedSdk = sdk.Sdk.forDirectory(
      p.dirname(p.dirname(Platform.resolvedExecutable)),
    );
    final native = await Process.run(arguments[1], arguments.skip(2).toList());
    final plan = jsonDecode(native.stdout as String) as Map;
    final input = (plan['dartdev'] as List).cast<String>();
    try {
      exitCode =
          await DartdevRunner(
            input,
            vmArgs: (plan['vm'] as List).cast<String>(),
          ).run(input) ??
          0;
    } on UsageException catch (error) {
      stderr.writeln(error);
      exitCode = 64;
    }
    return;
  }
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new directory under build/');
  }
  Directory(out).createSync(recursive: true);
  final work = Directory(p.join(out, '工作 with spaces'))..createSync();
  final packageConfig = (await Isolate.packageConfig)!.toFilePath();
  final dmHash = hashFile(dm);
  final checks = <Map<String, Object?>>[];

  void save(bool complete) => saveJson(p.join(out, 'verification.json'), {
    'complete': complete,
    'dm_sha256': dmHash,
    'baseline': 'Locked unpatched native C++ parser; original DartdevRunner for command validation/help; linked JIT for raw VM behavior',
    'checks': checks,
  });

  void check(String name, bool passed, [Object? evidence]) {
    checks.add({'name': name, 'passed': passed, 'evidence': evidence});
    save(false);
    if (!passed) fail('R13 $name\n${jsonEncode(evidence)}');
  }

  final builder = await Process.run('python3', [
    '-B',
    p.join(projectRoot, 'test/original_dart_driver.py'),
    '--out',
    p.join(out, 'oracle'),
  ]);
  check(
    'build original C++ parser offline',
    builder.exitCode == 0,
    '${builder.stdout}${builder.stderr}',
  );
  final oracle = p.join(out, 'oracle/original-driver');
  final probe = File(p.join(work.path, 'probe.dart'))
    ..writeAsStringSync(r'''
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
void main(List<String> args) {
  var asserts = false; assert(asserts = true);
  print(jsonEncode({'pid': pid, 'root': Platform.environment['DART_ROOT'],
    'define': const String.fromEnvironment('R13'), 'asserts': asserts, 'args': args}));
}
''');
  File(p.join(work.path, 'run')).writeAsStringSync('not a script');
  for (final name in ['odd#name.dart', 'odd?name.dart', 'encoded name.dart']) {
    probe.copySync(p.join(work.path, name));
  }
  final cases = <List<String>>[
    [],
    ['--'],
    ['-'],
    ['--help'],
    ['-h'],
    ['-v', '-h'],
    ['--version'],
    ['--version', '--help'],
    ['--version', 'compile', '--help'],
    ['--packages=missing', 'compile', 'kernel', '--help'],
    ['--packages=a', '--packages=b', 'run', 'probe.dart'],
    ['--packages', 'missing', 'compile', 'kernel'],
    ['--define', 'R13=value', 'compile', 'kernel'],
    ['--enable-experiment', 'const-functions', 'compile', 'kernel'],
    ['--enable-analytics', '--disable-analytics'],
    ['--disable-telemetry', 'analyze'],
    ['--suppress-analytics', '--help'],
    ['--no-analytics', '--version'],
    ['--analytics', 'info'],
    ['--diagnostics', 'analyze'],
    ['--executable_name=other', 'info'],
    ['run', '-e', 'print(1)', '--enable-asserts'],
    ['run', '-eprint(1)', '--enable-asserts'],
    ['run', '--eval=print(1)', '--observe=0', '--no-dds'],
    ['run', '-P', 'path', '--enable-vm-service=0', '-e', 'print(1)'],
    ['run', '--package-constraint', 'path', '--enable-asserts'],
    ['run', '--', 'probe.dart', '--enable-asserts'],
    ['run', 'probe.dart', '--observe=0', '-DUSER=true'],
    ['compile', 'kernel', '--enable-asserts'],
    ['compile', '--disable-dart-dev'],
    ['run', 'probe.dart', '--disable_dart_dev'],
    ['help', 'compile', 'kernel'],
    ['missing.dart'],
    ['missing.dill'],
    ['probe.dart'],
    ['odd#name.dart'],
    ['odd?name.dart'],
    ['encoded%20name.dart'],
    ['bad%escape.dart'],
    ['--', 'probe.dart'],
    ['--version', 'probe.dart'],
    ['file://${probe.path}'],
    ['https://example.invalid/a.dart'],
    ['package:foo/foo.dart'],
    ['google3://foo/bar'],
    ['data:application/dart,void%20main()%7B%7D'],
    ['--namespace='],
    ['--help=true'],
    ['--disable_exit', 'info'],
  ];
  // Exercise every native VM prefix before commands, inside run, and after the
  // script/-- boundary; include asymmetric underscore and prefix spellings.
  for (final flag in [
    '--enable-asserts',
    '--enable_asserts',
    '--no-enable-asserts',
    '--pause-isolates-on-start',
    '--no-pause-isolates-on-start',
    '--pause-isolates-on-exit',
    '--no-pause-isolates-on-exit',
    '--pause-isolates-on-unhandled-exceptions',
    '--no-pause-isolates-on-unhandled-exception',
    '--warn-on-pause-with-no-debugger',
    '--no-warn-on-pause-with-no-debugger',
    '--timeline-streams=Dart',
    '--timeline-recorder=ring',
    '--dds',
    '--no-dds',
    '--profiler',
    '--disable-service-auth-codes',
    '--write-service-info=service.json',
    '--enable-service-port-fallback',
    '--define=R13=yes',
    '-DR13=yes',
    '--serve-observatory',
    '--print-dtd',
    '--packages=missing',
    '--resident',
    '-r',
    '--resident-server-info-file=x',
    '--resident-compiler-info-file=x',
    '--observe=0',
    '--enable-vm-service=0',
    '--serve-devtools',
    '--no-serve-devtools',
    '--no-serve-observatory',
    '--profile-microtasks',
    '--profile-startup',
    '--enable-experiment=const-functions',
    '--not-a-vm-option',
    '-z',
  ]) {
    cases.addAll([
      [flag, 'compile', 'kernel', 'probe.dart'],
      ['run', flag, 'probe.dart'],
      ['run', 'probe.dart', flag],
      ['run', '--', 'probe.dart', flag],
    ]);
  }
  for (var i = 0; i < cases.length; i++) {
    final input = cases[i];
    final native = await Process.run(
      oracle,
      input,
      workingDirectory: work.path,
    );
    final expected = jsonDecode(native.stdout as String);
    final previous = Directory.current;
    late OriginalDartArguments actual;
    try {
      Directory.current = work;
      actual = OriginalDartArguments(input);
    } finally {
      Directory.current = previous;
    }
    final messages = [
      ...actual.diagnostics,
      if (actual.error != null) actual.error!,
    ];
    final result = {
      'direct': actual.direct,
      'native': actual.native,
      'help': actual.help,
      'version': actual.version,
      'verbose': actual.verbose,
      'vm': actual.vm,
      'dartdev': actual.dartdev,
      'diagnostics': messages.isEmpty ? '' : '${messages.join('\n')}\n',
    };
    check('native partition $i', jsonEncode(result) == jsonEncode(expected), {
      'argv': input,
      'expected': expected,
      'actual': result,
    });
  }
  final sandbox = File(p.join(out, 'offline.sb'))
    ..writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');
  final environment = {
    'HOME': p.join(out, 'home'),
    'PUB_CACHE': p.join(out, 'cache'),
    'DART_DATA_HOME': p.join(out, 'data'),
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_VM_OPTIONS': '',
  };
  Directory(environment['HOME']!).createSync();

  // Build an explicit environment so null removes an inherited caller value.
  Future<({int code, String out, String err, int pid})> execute(
    List<String> command, {
    String? root,
    bool upstream = false,
    bool raw = false,
  }) async {
    final processEnvironment = {...Platform.environment, ...environment};
    if (root == null) {
      processEnvironment.remove('DART_ROOT');
    } else {
      processEnvironment['DART_ROOT'] = root;
    }
    final child = await Process.start(
      '/usr/bin/sandbox-exec',
      [
        '-f',
        sandbox.path,
        dm,
        if (upstream) ...[
          'dartvm',
          '--packages=$packageConfig',
          p.join(
            p.dirname(p.dirname(packageConfig)),
            'test/verify_dart_driver.dart',
          ),
          '--upstream',
          oracle,
        ] else
          raw ? 'dartvm' : 'dart',
        ...command,
      ],
      workingDirectory: work.path,
      environment: processEnvironment,
      includeParentEnvironment: false,
    );
    final output = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    await child.stdin.close();
    final code = await child.exitCode.timeout(
      const Duration(minutes: 2),
      onTimeout: () {
        child.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    return (code: code, out: await output, err: await errors, pid: child.pid);
  }

  for (final command in [
    ['--version', 'compile', '--help'],
    ['--not-a-vm-option', 'compile', 'kernel', '--help'],
    ['--packages=missing', 'compile', 'kernel', '--help'],
    ['--packages=missing', 'analyze', '--help'],
    ['--packages', 'missing', 'compile', 'kernel', '--help'],
    ['--help', 'compile'],
    ['help', 'compile', 'kernel'],
    ['--verbose', 'analyze', '--help'],
    ['analyze', '--verbose', '--help'],
    ['--verbose', 'compile', 'wasm', '--help'],
    ['help', '-v', 'compile', 'wasm'],
    ['--diagnostics', 'analyze', '--help'],
    ['data:application/dart,void%20main()%7B%7D'],
    ['--enable-experiment=const-functions', 'compile', 'kernel', '--help'],
  ]) {
    final reference = await execute(command, upstream: true);
    final actual = await execute(command);
    check(
      'upstream command ${command.join(' ')}',
      actual.code == reference.code &&
          actual.out == reference.out &&
          actual.err == reference.err,
      {
        'expected': [reference.code, reference.out, reference.err],
        'actual': [actual.code, actual.out, actual.err],
      },
    );
  }
  for (final run in [false, true]) {
    for (final root in <String?>[null, '/r13/caller SDK']) {
      final command = [
        if (!run) ...['--enable-asserts', '-DR13=before'],
        if (run) ...['run', '--enable-asserts', '-DR13=after'],
        'probe.dart',
        '--version',
        '--enable-asserts',
        'app argument',
      ];
      final actual = await execute(command, root: root);
      final data = actual.code == 0 ? jsonDecode(actual.out) as Map : null;
      check(
        'JIT argv/env ${run ? 'run' : 'direct'} root=$root',
        data != null &&
            data['pid'] == actual.pid &&
            data['asserts'] == true &&
            data['define'] == (run ? 'after' : 'before') &&
            data['root'] == (root ?? (run ? p.dirname(p.dirname(dm)) : null)) &&
            jsonEncode(data['args']) ==
                jsonEncode(
                  command.skip(command.indexOf('probe.dart') + 1).toList(),
                ),
        [actual.code, actual.out, actual.err],
      );
    }
  }
  for (final command in [
    ['run', '--define', 'R13=separate', 'probe.dart'],
    [
      'run',
      '--define',
      'R13=separate value',
      '--packages',
      'missing',
      'probe.dart',
    ],
    ['run', '--packages', 'missing', 'probe.dart'],
    ['--enable-asserts', 'run', '--no-enable-asserts', 'probe.dart'],
    ['--suppress-analytics', 'probe.dart'],
    ['--version', 'probe.dart'],
    ['odd#name.dart'],
    ['odd?name.dart'],
    ['encoded%20name.dart'],
  ]) {
    final original = await Process.run(
      oracle,
      command,
      workingDirectory: work.path,
    );
    final plan = jsonDecode(original.stdout as String) as Map;
    final reference = await execute(
      plan['direct'] == true
          ? command
          : [...(plan['vm'] as List).cast<String>(), 'probe.dart'],
      raw: true,
      root: '/r13/caller SDK',
    );
    final actual = await execute(command, root: '/r13/caller SDK');

    String normalized(String text) =>
        text.replaceAll(RegExp(r'"pid":\d+'), '"pid":0');

    check(
      'native VM spelling ${command.join(' ')}',
      actual.code == reference.code &&
          normalized(actual.out) == normalized(reference.out) &&
          actual.err == reference.err,
      {
        'expected': [reference.code, reference.out, reference.err],
        'actual': [actual.code, actual.out, actual.err],
      },
    );
  }
  // Compile leaf options still work. Prefix VM defines intentionally do not
  // become compiler defines: this is the original native driver's ownership.
  File(p.join(work.path, 'compile.dart')).writeAsStringSync(
    'void main() => print(const String.fromEnvironment("R13", defaultValue: "default"));',
  );
  for (final leaf in [false, true]) {
    final compiled = await execute([
      if (!leaf) '-DR13=prefix',
      'compile',
      'kernel',
      if (leaf) '-DR13=leaf',
      '-o',
      'out.dill',
      'compile.dart',
    ]);
    check('compile ${leaf ? 'leaf' : 'prefix'}', compiled.code == 0, [
      compiled.code,
      compiled.out,
      compiled.err,
    ]);
    final executed = await execute(['out.dill']);
    check(
      'compile define ownership $leaf',
      executed.code == 0 && executed.out.trim() == (leaf ? 'leaf' : 'default'),
      [executed.code, executed.out, executed.err],
    );
  }
  for (final prefix in <List<String>>[
    [],
    ['--version'],
    ['--help'],
  ]) {
    final actual = await execute([...prefix, 'compile', '--disable-dart-dev']);
    check(
      'native failure precedence $prefix',
      actual.code == (prefix.isEmpty ? 255 : 0) &&
          actual.err.contains(
            'Attempted to use --disable-dart-dev with a Dart CLI command.',
          ) &&
          actual.out.contains(
            prefix.contains('--version')
                ? 'Dart SDK version:'
                : 'Usage: dartvm',
          ),
      [actual.code, actual.out, actual.err],
    );
  }
  final version = await execute(['--version']);
  check(
    'terminal native version',
    version.code == 0 && version.out.contains('Dart SDK version: 3.14.2'),
    [version.code, version.out, version.err],
  );
  save(true);
  print('DM_DART_DRIVER_PASS ${checks.length} checks');
}
