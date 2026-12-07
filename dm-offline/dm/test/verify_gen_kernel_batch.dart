// R05: compare the real batch protocol with the locked upstream entry point.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/args.dart';
import 'package:dm/src/util.dart';
import 'package:kernel/kernel.dart';
import 'package:path/path.dart' as p;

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
    fail('Use a new directory in build/');
  }
  Directory(out).createSync(recursive: true);
  final config = (await Isolate.packageConfig)!.toFilePath();
  final upstream = p.join(buildRoot, 'vendor/vm/bin/gen_kernel.dart');
  final sdk = p.dirname(p.dirname(dm));
  final checks = <Map<String, dynamic>>[];

  void record(String name, Object? evidence) {
    checks.add({'name': name, 'passed': true, 'evidence': evidence});
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': hashFile(dm),
      'baseline': 'Locked vm/bin/gen_kernel.dart executed by the same linked dm; not an independent SDK binary',
      'checks': checks,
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
    'PUB_CACHE': p.join(out, 'pub-cache'),
    'TMPDIR': p.join(out, 'tmp/'),
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_VM_OPTIONS': '',
  };
  Directory(environment['HOME']!).createSync();
  Directory(environment['TMPDIR']!).createSync();

  // Batch lines deliberately use relative paths: upstream splits whitespace,
  // without shell quoting. The working directory itself may contain spaces.
  final work = Directory(p.join(out, '工作 目录'))..createSync();
  Link(p.join(work.path, 'platform.dill'))
      .createSync(p.join(sdk, 'lib/_internal/vm_platform_product.dill'));
  File(p.join(work.path, 'package_config.json'))
      .writeAsStringSync('{"configVersion":2,"packages":[]}');
  File(p.join(work.path, 'main.dart')).writeAsStringSync('''
const value = String.fromEnvironment('R05', defaultValue: 'default');
const product = bool.fromEnvironment('dart.vm.product');
void main() { print('R05=\$value PRODUCT=\$product'); }
''');
  File(p.join(work.path, 'broken.dart')).writeAsStringSync('void main( {');

  Future<({String stdout, String stderr, int code})> run(
    String label,
    List<String> argv, {
    List<String>? jobs,
    bool terminateWithBlank = true,
    int expected = 0,
  }) async {
    final child = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox.path, ...argv],
      workingDirectory: work.path,
      environment: environment,
    );
    final lines = <String>[];
    Completer<void>? changed;
    var finished = false;

    void wake() {
      changed?.complete();
      changed = null;
    }

    final outputDone = Completer<void>();
    child.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            lines.add(line);
            wake();
          },
          onDone: outputDone.complete,
          onError: outputDone.completeError,
        );
    final errors = child.stderr.transform(utf8.decoder).join();
    final exit = child.exitCode.then((code) {
      finished = true;
      wake();
      return code;
    });

    Future<void> until(bool Function() ready) async {
      while (!ready()) {
        if (finished)
          fail('$label exited before a batch response: ${lines.join('\n')}');
        final signal = changed ??= Completer<void>();
        await signal.future.timeout(const Duration(seconds: 90));
      }
    }

    try {
      if (jobs != null) {
        await until(() => lines.contains('>>> BATCH START'));
        for (var i = 0; i < jobs.length; ++i) {
          child.stdin.writeln(jobs[i]);
          await child.stdin.flush();
          await until(
            () => lines.where((l) => l.startsWith('>>> TEST ')).length == i + 1,
          );
        }
        if (terminateWithBlank) {
          child.stdin.writeln();
          await child.stdin.flush();
          await until(() => lines.any((l) => l.startsWith('>>> BATCH END ')));
        }
      }
      await child.stdin.close();
      final code = await exit.timeout(const Duration(seconds: 90));
      await outputDone.future;
      final stdout = '${lines.join('\n')}\n';
      final stderr = await errors;
      File(p.join(out, '$label.stdout.log')).writeAsStringSync(stdout);
      File(p.join(out, '$label.stderr.log')).writeAsStringSync(stderr);
      if (code != expected)
        fail('$label: exit $code, expected $expected\n$stdout$stderr');
      record(label, {'exit_code': code, 'jobs': jobs?.length});
      return (stdout: stdout, stderr: stderr, code: code);
    } finally {
      child.kill();
      await child.stdin.close();
      await exit.timeout(const Duration(seconds: 15));
      await outputDone.future;
      File(p.join(out, '$label.stdout.log'))
          .writeAsStringSync('${lines.join('\n')}\n');
      File(p.join(out, '$label.stderr.log')).writeAsStringSync(await errors);
    }
  }

  const common =
      '--platform=platform.dill --packages=package_config.json --no-aot --no-support-mirrors';
  final jobs = [
    '$common -DR05=first -Ddart.vm.product=false -o first.dill main.dart',
    '$common -o broken.dill broken.dart',
    '--platform=platform.dill --aot --no-link-platform main.dart',
    '--definitely-invalid',
    '$common -o second.dill main.dart',
    '--help',
    '$common -DR05=last -Ddart.vm.product=true -o last.dill main.dart',
  ];
  final original = await run('upstream', [
    dm,
    'dart',
    '--packages=$config',
    upstream,
    '--batch',
  ], jobs: jobs);
  final actual = await run('direct', [dm, 'gen_kernel', '--batch'], jobs: jobs);

  List<String> protocol(String text) => const LineSplitter()
      .convert(text)
      .where((line) => line.startsWith('>>> '))
      .map((line) => line.replaceAll(RegExp(r'\d+ms'), '<time>'))
      .toList();

  if (jsonEncode(protocol(original.stdout)) !=
      jsonEncode(protocol(actual.stdout))) {
    fail('Batch protocol differs from locked upstream');
  }
  record(
    'interactive protocol matches upstream after failure/crash and blank terminator',
    protocol(actual.stdout),
  );
  final outcomes = protocol(actual.stdout)
      .where((l) => l.startsWith('>>> TEST '))
      .toList();
  if (outcomes.join('|') !=
      [
        '>>> TEST PASS <time>',
        '>>> TEST FAIL <time>',
        '>>> TEST FAIL <time>',
        '>>> TEST CRASH',
        '>>> TEST PASS <time>',
        '>>> TEST PASS <time>',
        '>>> TEST PASS <time>',
      ].join('|'))
    fail('Unexpected per-job outcomes: $outcomes');
  if ('>>> EOF STDERR'.allMatches(actual.stderr).length != jobs.length ||
      !actual.stdout.contains('broken.dart') ||
      !actual.stderr.contains('definitely-invalid')) {
    fail('Batch stderr framing or diagnostics lost');
  }
  record(
    'stderr has one EOF marker per job including compiler errors and parser crash',
    jobs.length,
  );

  for (final entry in {
    'first': ('first', false),
    'second': ('default', false),
    'last': ('last', true),
  }.entries) {
    final file = p.join(work.path, '${entry.key}.dill');
    final component = loadComponentFromBytes(File(file).readAsBytesSync());
    final library = component.libraries.singleWhere(
      (l) => l.importUri == File(p.join(work.path, 'main.dart')).uri,
    );
    final fields = {
      for (final f in library.fields)
        f.name.text: (f.initializer as ConstantExpression).constant,
    };
    if ((fields['value'] as StringConstant).value != entry.value.$1 ||
        (fields['product'] as BoolConstant).value != entry.value.$2) {
      fail('Per-job compiler options leaked into ${entry.key}');
    }
    record(
      '${entry.key} Kernel retains only its request options',
      entry.value.toString(),
    );
    final result = await run('execute-${entry.key}', [dm, 'dartvm', file]);
    if (!result.stdout.contains(
      'R05=${entry.value.$1} PRODUCT=${entry.value.$2}',
    )) {
      fail('Compiled batch artifact execution failed');
    }
    record('${entry.key} Kernel executes', true);
  }
  if (File(p.join(work.path, 'broken.dill')).existsSync())
    fail('Failed job wrote a Kernel');
  record('failed compilation does not produce a Kernel', true);

  // EOF differs from a blank terminator in the locked upstream protocol.
  final eofOriginal = await run(
    'upstream-eof',
    [dm, 'dart', '--packages=$config', upstream, '--batch'],
    jobs: ['--help'],
    terminateWithBlank: false,
  );
  final eof = await run(
    'direct-eof',
    [dm, 'gen_kernel', '--batch'],
    jobs: ['--help'],
    terminateWithBlank: false,
  );
  if (jsonEncode(protocol(eofOriginal.stdout)) !=
          jsonEncode(protocol(eof.stdout)) ||
      eof.stdout.contains('>>> BATCH END')) {
    fail('EOF lifecycle differs from upstream');
  }
  record('EOF closes without a synthetic batch-end record', true);
  final wrapper = await run(
    'wrapper',
    ['/bin/sh', p.join(sdk, 'bin/utils/gen_kernel'), '--batch'],
    jobs: ['--help'],
  );
  if (!wrapper.stdout.contains('>>> TEST PASS'))
    fail('SDK wrapper lost batch mode');
  record('SDK gen_kernel wrapper forwards batch mode', true);
  final prefixed = await run(
    'batch-prefix',
    [dm, 'gen_kernel', '--definitely-invalid', '--batch'],
    jobs: ['--help\r'],
  );
  if (jsonEncode(protocol(prefixed.stdout)) !=
      jsonEncode(protocol(wrapper.stdout))) {
    fail('Leading arguments or CRLF changed the upstream batch lifecycle');
  }
  record(
    'final batch sentinel ignores leading arguments; CRLF remains supported',
    true,
  );
  final empty = await run('batch-empty', [
    dm,
    'gen_kernel',
    '--batch',
  ], jobs: []);
  if (protocol(empty.stdout).join('|') !=
      '>>> BATCH START|>>> BATCH END (0)/0 <time>') {
    fail('Empty batch did not terminate correctly');
  }
  record('empty batch terminates without inventing a compiler request', true);
  await run('single', [
    dm,
    'gen_kernel',
    ...common.split(' '),
    '-o',
    'single.dill',
    'main.dart',
  ]);
  await run('nonterminal-batch', [
    dm,
    'gen_kernel',
    '--batch',
    '--help',
  ], expected: 1);
  record(
    'batch sentinel must be the final argument as upstream requires',
    true,
  );

  // Observe real library state at each response. Seed the name table with AST
  // references so an unreset table would retain them and continue numbering.
  final observer = File(p.join(out, 'observe.dart'))
    ..writeAsStringSync('''
import 'dart:async';
import 'package:kernel/ast.dart';
import 'package:kernel/text/ast_to_text.dart';
import 'package:dm/src/frontend.dart';
Future<void> main() async {
  var previous = globalDebuggingNames;
  previous.nameLibrary(Reference());
  previous.nameLibrary(Reference());
  await runZoned(() => runGenKernel(['--batch']), zoneSpecification: ZoneSpecification(
    print: (self, parent, zone, line) {
      if (line.startsWith('>>> TEST PASS') || line.startsWith('>>> TEST FAIL')) {
        if (identical(previous, globalDebuggingNames) ||
            globalDebuggingNames.nameLibrary(Reference()) != NameSystem().nameLibrary(Reference())) {
          throw StateError('R05 debug AST references leaked across jobs');
        }
        previous = globalDebuggingNames;
        parent.print(zone, 'R05_NAME_TABLE_RESET');
      }
      parent.print(zone, line);
    },
  ));
}
''');
  final observed = await run(
    'state-reset',
    [dm, 'dart', '--packages=$config', observer.path],
    jobs: [
      '--help',
      '--platform=platform.dill --aot --no-link-platform main.dart',
      '--help',
    ],
  );
  if ('R05_NAME_TABLE_RESET'.allMatches(observed.stdout).length != 3)
    fail('Global debug state was not reset after each returned outcome');
  record(
    'AST debug-name tables reset after both successful and failed jobs',
    3,
  );

  final bootstrap = File(p.join(out, 'bootstrap.dart'))
    ..writeAsStringSync('''
import 'package:dm/src/minimal.dart' as bootstrap;
Future<void> main(List<String> arguments) => bootstrap.main(['gen_kernel', ...arguments]);
''');
  final minimal = await run(
    'bootstrap-entry',
    [dm, 'dart', '--packages=$config', bootstrap.path, '--batch'],
    jobs: ['--help'],
  );
  if (jsonEncode(protocol(minimal.stdout)) !=
      jsonEncode(protocol(wrapper.stdout)))
    fail('Minimal bootstrap entry lost batch mode');
  record(
    'maintained minimal bootstrap entry uses the same batch lifecycle',
    true,
  );

  Directory(environment['TMPDIR']!).deleteSync(recursive: true);
  final report = readJson(p.join(out, 'verification.json'))
    ..['complete'] = true;
  saveJson(p.join(out, 'verification.json'), report);
  print('DM_GEN_KERNEL_BATCH_PASS ${checks.length} checks');
}
