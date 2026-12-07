// R14: locked upstream entry points, SDK discovery and service identity.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:analysis_server/src/server/driver.dart' show Driver;
import 'package:compiler/src/dart2js.dart' as js;
import 'package:dart2native/sdk.dart' as sdk;
import 'package:dartdev/dartdev.dart';
import 'package:dev_compiler/ddc.dart' as ddc;
import 'package:dm/src/tool_wrappers.dart';
import 'package:dm/src/util.dart';
import 'package:path/path.dart' as p;

import 'support.dart';
import 'verify_services.dart' show Peer;

Future<void> main(List<String> arguments) async {
  if (arguments.firstOrNull == '--reference') {
    final mode = arguments[1];
    final root = arguments[2];
    final args = arguments.skip(3).toList();
    switch (mode) {
      case 'raw-js':
        // The reference snapshot lives outside bin/snapshots; supply only
        // its SDK location, leaving tool identity and all options upstream.
        await js.main([
          '--libraries-spec=${p.join(root, 'lib/libraries.json')}',
          ...args,
        ]);
      case 'cli-js':
        // Exact defaults/order from locked CompileJSCommand.run(). SDK path
        // discovery comes from the real candidate executable directory.
        await js.main([
          '--libraries-spec=${p.join(root, 'lib/libraries.json')}',
          '--cfe-invocation-modes=compile',
          '--invoker=dart_cli',
          ...args,
        ]);
      case 'ddc':
        await ddc.internalMain(args);
      case 'doc':
        sdk.embeddedSdk = sdk.Sdk.forDirectory(root);
        final input = ['doc', ...args];
        try {
          exitCode = await DartdevRunner(input).run(input) ?? 0;
        } on UsageException catch (error) {
          stderr.writeln(error);
          exitCode = 64;
        }
      case 'analysis':
        Driver().start(args);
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
  final reference = p.join(
    p.dirname(p.dirname(config)),
    'test/verify_tool_details.dart',
  );
  final dmHash = hashFile(dm);
  final checks = <Map<String, Object?>>[];

  void save(bool complete) => saveJson(p.join(out, 'verification.json'), {
    'complete': complete,
    'dm_sha256': dmHash,
    'baseline': 'Locked dart2js/DDC/DocCommand sources and linked VM; not an independent official SDK binary',
    'checks': checks,
  });

  void check(String name, bool passed, [Object? evidence]) {
    checks.add({'name': name, 'passed': passed, 'evidence': evidence});
    save(false);
    if (!passed) fail('R14 $name\n${jsonEncode(evidence)}');
  }

  final sandbox = p.join(out, 'offline.sb');
  File(sandbox).writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');
  final env = {
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_DATA_HOME': p.join(out, 'dart-data'),
    'ANALYZER_STATE_LOCATION_OVERRIDE': p.join(out, 'analyzer-state'),
  };

  Future<ProcessResult> run(
    List<String> command, {
    Map<String, String> environment = const {},
    String? input,
  }) async {
    final process = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox, dm, ...command],
      workingDirectory: work.path,
      environment: {...env, ...environment},
    );
    if (input != null) process.stdin.write(input);
    await process.stdin.close();
    final stdoutResult = process.stdout.transform(utf8.decoder).join();
    final stderrResult = process.stderr.transform(utf8.decoder).join();
    try {
      final code = await process.exitCode.timeout(const Duration(minutes: 3));
      return ProcessResult(
        process.pid,
        code,
        await stdoutResult,
        await stderrResult,
      );
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      rethrow;
    }
  }

  Map<String, Object?> result(ProcessResult value) => {
    'exit_code': value.exitCode,
    'stdout': value.stdout,
    'stderr': value.stderr,
  };

  final referenceSnapshot = p.join(out, 'upstream-reference.aot');
  final compiledReference = await run([
    'dart',
    'compile',
    'aot-snapshot',
    '--packages=$config',
    '-o',
    referenceSnapshot,
    reference,
  ]);
  check(
    'compile source reference offline',
    compiledReference.exitCode == 0 && File(referenceSnapshot).existsSync(),
    result(compiledReference),
  );

  Future<ProcessResult> original(
    String mode,
    List<String> options, {
    Map<String, String> environment = const {},
  }) => run([
    // A compiled reference also retains raw dart2js's snapshot identity:
    // its script does not end in .dart, so an unmarked invocation fails.
    'dartaotruntime', referenceSnapshot, '--reference', mode, root, ...options,
  ], environment: environment);

  Future<void> compare(
    String name,
    List<String> actualCommand,
    String mode,
    List<String> options, {
    int? code,
    String? contains,
    Map<String, String> environment = const {},
    bool exact = true,
  }) async {
    final expected = await original(mode, options, environment: environment);
    final actual = await run(actualCommand, environment: environment);

    String stable(String text) => text
        .replaceAll(
          RegExp(r'\d+(?:\.\d+)? (?:milliseconds|seconds|s)\b'),
          '<time>',
        )
        .replaceAll(RegExp(r'\d+(?:\.\d+)?s\b'), '<time>');

    check(
      name,
      actual.exitCode == expected.exitCode &&
          (code == null || actual.exitCode == code) &&
          (contains == null ||
              ('${actual.stdout}${actual.stderr}'.contains(contains) &&
                  '${expected.stdout}${expected.stderr}'.contains(contains))) &&
          (!exact ||
              (stable(actual.stdout as String) ==
                      stable(expected.stdout as String) &&
                  stable(actual.stderr as String) ==
                      stable(expected.stderr as String))),
      {'actual': result(actual), 'upstream': result(expected)},
    );
  }

  final source = File(p.join(work.path, 'main.dart'))
    ..writeAsStringSync("void main() { print('r14'); }\n");
  // First case must detect the old shared raw/compile adapter.
  await compare(
    'raw dart2js retains upstream invoker requirement',
    ['dart2js', source.path],
    'raw-js',
    [source.path],
    code: 1,
    contains: 'entrypoint script is deprecated',
  );
  for (final options in [
    ['--help'],
    ['--version'],
    ['--not-an-option'],
    ['--invoker=custom', '--verbose', '--help'],
    ['--invoker=first', '--invoker=second', '--verbose'],
    ['--invoker=custom', '--libraries-spec=missing.json', source.path],
    ['--invoker=custom', '--platform-binaries=missing-platform', source.path],
  ]) {
    await compare(
      'raw JS $options',
      ['dart2js', ...options],
      'raw-js',
      options,
    );
  }
  for (final options in [
    ['--help'],
    ['--not-an-option'],
    ['--invoker=first', '--invoker=second', '--verbose'],
    ['--invoker=custom', '--cfe-invocation-modes=custom', '--verbose'],
    ['--libraries-spec=missing.json', source.path],
  ]) {
    await compare(
      'compile JS $options',
      ['dart', 'compile', 'js', ...options],
      'cli-js',
      options,
    );
  }
  for (final command in [
    <String>['dart2js', '--invoker=custom'],
    ['dart', 'compile', 'js'],
  ]) {
    final output = p.join(work.path, 'program.js');
    final actual = await run([...command, '-o', output, source.path]);
    check(
      'real JS compilation $command',
      actual.exitCode == 0 &&
          File(output).existsSync() &&
          File(output).lengthSync() > 0,
      result(actual),
    );
  }

  final custom = Directory(p.join(work.path, 'custom-sdk/lib/_internal'))
    ..createSync(recursive: true);
  Link(p.join(custom.path, 'ddc_outline.dill'))
      .createSync(p.join(root, 'lib/_internal/ddc_outline.dill'));
  final libraries = File(p.join(p.dirname(custom.path), 'libraries.json'))
    ..writeAsStringSync('{invalid custom SDK library specification');
  final summary = p.join(custom.path, 'ddc_outline.dill');
  for (final options in [
    ['-o', 'help.js', '--help'],
    ['--dart-sdk-summary=missing.dill', '-o', 'missing-ddc.js', source.path],
    ['--dart-sdk-summary', summary, '-o', 'ddc.js', source.path],
    [
      '--dart-sdk-summary=$summary',
      '--libraries-file=${libraries.path}',
      '-o',
      'ddc.js',
      source.path,
    ],
    [
      '--compile-sdk',
      '--libraries-file=${libraries.path}',
      '-o',
      'ddc.js',
      source.path,
    ],
  ]) {
    await compare(
      'DDC explicit SDK $options',
      ['dart', 'compile', 'js-dev', ...options],
      'ddc',
      options,
      exact: options.contains('--help'),
      contains: options.contains('--help')
          ? 'Usage:'
          : options.contains('--compile-sdk')
          ? 'Unhandled exception:'
          : null,
    );
  }
  final explicitDdc = [
    '--dart-sdk-summary=$summary',
    '--libraries-file=${p.join(root, 'lib/libraries.json')}',
    '-o',
    'explicit-ddc.js',
    source.path,
  ];
  await compare(
    'DDC explicit libraries overrides summary inference',
    ['dart', 'compile', 'js-dev', ...explicitDdc],
    'ddc',
    explicitDdc,
    code: 0,
    exact: false,
  );
  final argumentFile = File(p.join(work.path, 'arguments.txt'))
    ..writeAsStringSync(
      ['--dart-sdk-summary=$summary', '-o', 'ddc.js', source.path].join('\n'),
    );
  await compare(
    'DDC @argument-file infers custom libraries',
    ['dart', 'compile', 'js-dev', '@${argumentFile.path}'],
    'ddc',
    ['@${argumentFile.path}'],
    exact: false,
  );
  await compare(
    'DDC resolvedExecutable environment keeps precedence',
    ['dart', 'compile', 'js-dev', '-o', 'ddc.js', source.path],
    'ddc',
    ['-o', 'ddc.js', source.path],
    environment: {
      'resolvedExecutable': p.join(
        p.dirname(p.dirname(custom.path)),
        'bin/dart',
      ),
    },
    exact: false,
  );
  final ddcResult = await run([
    'dart',
    'compile',
    'js-dev',
    '-o',
    'normal-ddc.js',
    source.path,
  ]);
  check(
    'DDC default SDK produces JS',
    ddcResult.exitCode == 0 &&
        File(p.join(work.path, 'normal-ddc.js')).existsSync(),
    result(ddcResult),
  );
  final batchInput = [
    ['--dart-sdk-summary=$summary', '-o', 'batch.js', source.path],
    ['-o', 'batch.js', source.path],
  ].map((line) => line.map(jsonEncode).join(' ')).join('\n');
  final originalBatch = await run([
    'dartaotruntime',
    referenceSnapshot,
    '--reference',
    'ddc',
    root,
    '--batch',
  ], input: '$batchInput\n\n');
  final actualBatch = await run([
    'dart',
    'compile',
    'js-dev',
    '--batch',
  ], input: '$batchInput\n\n');

  List<String> outcomes(ProcessResult r) =>
      RegExp(r'>>> TEST (\w+)')
          .allMatches(r.stdout as String)
          .map((m) => m[1]!)
          .toList();

  check(
    'DDC batch chooses SDK per request and recovers after error',
    originalBatch.exitCode == 0 &&
        actualBatch.exitCode == 0 &&
        jsonEncode(outcomes(originalBatch)) ==
            jsonEncode(outcomes(actualBatch)) &&
        outcomes(actualBatch).length == 2 &&
        outcomes(actualBatch).first != 'PASS' &&
        outcomes(actualBatch).last == 'PASS',
    {'actual': result(actualBatch), 'upstream': result(originalBatch)},
  );

  final package = Directory(p.join(work.path, 'doc package'))..createSync();
  File(p.join(package.path, 'pubspec.yaml')).writeAsStringSync(
    'name: r14_doc\nversion: 1.0.0\ndescription: Offline documentation fixture.\nenvironment:\n  sdk: ^3.14.0\n',
  );
  Directory(p.join(package.path, '.dart_tool')).createSync();
  File(p.join(package.path, '.dart_tool/package_config.json'))
      .writeAsStringSync(
        jsonEncode({
          'configVersion': 2,
          'packages': [
            {
              'name': 'r14_doc',
              'rootUri': '../',
              'packageUri': 'lib/',
              'languageVersion': '3.14',
            },
          ],
        }),
      );
  final library = File(p.join(package.path, 'lib/r14_doc.dart'))
    ..parent.createSync();
  library.writeAsStringSync('/// A documented value.\nconst int value = 14;\n');
  for (final options in [
    ['--help'],
    [p.join(work.path, 'missing')],
    ['--dry-run', '--validate-links', package.path],
    ['--dry-run', package.path],
    ['--verbose', '--dry-run', package.path],
    ['-o', p.join(work.path, 'api docs'), package.path],
  ]) {
    await compare(
      'doc $options',
      ['dart', 'doc', ...options],
      'doc',
      options,
      code:
          options.contains('--dry-run') && options.contains('--validate-links')
          ? 64
          : null,
      exact:
          options.contains('--help') ||
          options.contains('--validate-links') ||
          options.first.endsWith('missing'),
    );
  }
  check(
    'doc generates HTML offline',
    File(p.join(work.path, 'api docs/index.html')).existsSync(),
  );
  library.writeAsStringSync(
    '/// See [MissingR14DocSymbol].\nint invalid = 14;\n',
  );
  File(
    p.join(package.path, 'dartdoc_options.yaml'),
  ).writeAsStringSync('dartdoc:\n  errors:\n    - unresolved-doc-reference\n');
  final failureOptions = ['-o', p.join(work.path, 'failed docs'), package.path];
  await compare(
    'doc expected failure uses upstream stderr prefix and exit',
    ['dart', 'doc', ...failureOptions],
    'doc',
    failureOptions,
    code: 1,
    contains: 'dartdoc ',
    exact: false,
  );
  final failedDoc = await run(['dart', 'doc', ...failureOptions]);
  check(
    'doc failure remains in upstream guarded zone',
    failedDoc.exitCode == 1 &&
        (failedDoc.stderr as String).contains(') failed:') &&
        !(failedDoc.stderr as String).contains('dartdoc failed:'),
    result(failedDoc),
  );

  // Change one SDK library in a disposable view. Definitions prove which SDK
  // the real analysis service selected; accepted flags alone cannot prove it.
  final analyzerSdk = Directory(p.join(work.path, 'analyzer SDK'))
    ..createSync();
  for (final entry in Directory(root).listSync()) {
    if (p.basename(entry.path) != 'lib') {
      Link(p.join(analyzerSdk.path, p.basename(entry.path)))
          .createSync(entry.resolveSymbolicLinksSync());
    }
  }
  final analyzerLib = Directory(p.join(analyzerSdk.path, 'lib'))..createSync();
  for (final entry in Directory(p.join(root, 'lib')).listSync()) {
    if (p.basename(entry.path) != 'async') {
      Link(p.join(analyzerLib.path, p.basename(entry.path)))
          .createSync(entry.resolveSymbolicLinksSync());
    }
  }
  final analyzerAsync = Directory(p.join(analyzerLib.path, 'async'))
    ..createSync();
  for (final entry in Directory(p.join(root, 'lib/async')).listSync()) {
    final target = p.join(analyzerAsync.path, p.basename(entry.path));
    if (p.basename(entry.path) == 'async.dart') {
      File(target).writeAsStringSync(
        '${File(entry.path).readAsStringSync()}\nclass R14SdkMarker {}\n',
      );
    } else {
      Link(target).createSync(entry.resolveSymbolicLinksSync());
    }
  }
  library.writeAsStringSync("import 'dart:async';\nR14SdkMarker? marker;\n");
  for (final (options, customExpected) in <(List<String>, bool)>[
    ([], false),
    (['--sdk=${analyzerSdk.path}'], true),
    (['--dart-sdk', analyzerSdk.path], true),
    (['--sdk=$root', '--dart-sdk=${analyzerSdk.path}'], true),
    (['--sdk=${analyzerSdk.path}', '--dart-sdk=$root'], false),
    (['--sdk=$root', '--sdk=${analyzerSdk.path}'], true),
  ]) {
    for (final baseline in [true, false]) {
      final peer = Peer(
        await Process.start(
          '/usr/bin/sandbox-exec',
          [
            '-f',
            sandbox,
            dm,
            if (baseline) ...[
              'dartaotruntime',
              referenceSnapshot,
              '--reference',
              'analysis',
              root,
            ] else ...[
              'internal',
              'analysis-server',
            ],
            ...options,
          ],
          workingDirectory: work.path,
          environment: env,
        ),
        framed: false,
      );
      try {
        await peer.wait((m) => m['event'] == 'server.connected');
        peer.send({
          'id': '1',
          'method': 'analysis.setAnalysisRoots',
          'params': {
            'included': [package.path],
            'excluded': <String>[],
          },
        });
        await peer.wait((m) => m['id'] == '1');
        peer.send({
          'id': '2',
          'method': 'analysis.getErrors',
          'params': {'file': library.path},
        });
        final response = await peer.wait((m) => m['id'] == '2');
        final errors = response['result']?['errors'] as List?;
        check(
          'analysis SDK option precedence baseline=$baseline $options',
          errors != null &&
              errors.any((e) => e['code'] == 'undefined_class') !=
                  customExpected,
          response,
        );
        peer.send({'id': '3', 'method': 'server.shutdown'});
        await peer.wait((m) => m['id'] == '3');
        check(
          'analysis graceful shutdown baseline=$baseline $options',
          await peer.process.exitCode.timeout(const Duration(seconds: 15)) == 0,
        );
      } finally {
        await peer.stop();
      }
    }
  }

  for (final entry in sdkServiceSnapshots.entries) {
    final canonical = p.join(root, 'bin/snapshots', entry.key);
    check(
      'canonical service ${entry.key}',
      sdkServiceForPath(canonical, root) == entry.value,
    );
    final alias = p.join(work.path, entry.key);
    Link(alias).createSync(File(canonical).resolveSymbolicLinksSync());
    check(
      'service symlink ${entry.key}',
      sdkServiceForPath(alias, root) == entry.value,
    );
    final renamed = p.join(work.path, 'renamed ${entry.key}');
    Link(renamed).createSync(File(canonical).resolveSymbolicLinksSync());
    check(
      'renamed service symlink ${entry.key}',
      sdkServiceForPath(renamed, root) == entry.value,
    );
    Link(alias).deleteSync();
    File(alias).writeAsStringSync('external file');
    check(
      'external same basename ${entry.key}',
      sdkServiceForPath(alias, root) == null,
    );
  }
  final mcpAlias = File(p.join(work.path, 'linked #?服务.snapshot'));
  Link(mcpAlias.path).createSync(
    File(p.join(root, 'bin/snapshots/mcp_server.dart.snapshot'))
        .resolveSymbolicLinksSync(),
  );
  for (final tool in ['dart', 'dartaotruntime']) {
    for (final path in [
      mcpAlias.path,
      mcpAlias.uri.toString(),
      p.relative(mcpAlias.path, from: work.path),
    ]) {
      final launched = await run([tool, path, '--version']);
      check(
        'service identity through $tool $path',
        launched.exitCode == 0 && (launched.stdout as String).contains('1.2.2'),
        result(launched),
      );
    }
  }
  final originalAlias = File(p.join(work.path, 'original #?snapshot.aot'));
  Link(originalAlias.path).createSync(referenceSnapshot);
  for (final path in [originalAlias.path, originalAlias.uri.toString()]) {
    final launched = await run([
      'dartaotruntime',
      path,
      '--reference',
      'raw-js',
      root,
      '--help',
    ]);
    check(
      'original runner accepts renamed/URI snapshot $path',
      launched.exitCode == 0 &&
          (launched.stdout as String).contains('Compile Dart to JavaScript'),
      result(launched),
    );
  }
  final relocated = p.join(work.path, 'SDK alias');
  Link(relocated).createSync(root);
  for (final entry in sdkServiceSnapshots.entries) {
    check(
      'SDK directory symlink ${entry.key}',
      sdkServiceForPath(
            p.join(relocated, 'bin/snapshots', entry.key),
            relocated,
          ) ==
          entry.value,
    );
  }
  check(
    'missing service file',
    sdkServiceForPath(
          p.join(work.path, 'absent/analysis_server.dart.snapshot'),
          root,
        ) ==
        null,
  );
  check('unregistered snapshot', sdkServiceForPath(source.path, root) == null);
  save(true);
  print('DM_TOOL_DETAILS_PASS ${checks.length} checks');
}
