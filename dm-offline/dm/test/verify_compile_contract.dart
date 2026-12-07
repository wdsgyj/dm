// R09: compare command preflight/output against the locked upstream commands,
// and check training-time depfile behavior using the real linked VM.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:dart2native/sdk.dart' as sdk;
import 'package:dartdev/dartdev.dart';
import 'package:dartdev/src/vm_interop_handler.dart';
import 'package:dm/src/dart_cli.dart';
import 'package:dm/src/util.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

// Only relocate artifacts and subprocess launchers. Command parsers, validation,
// argv generation, error handling and success output are original upstream code.
class _ProbeSdk implements sdk.Sdk {
  final String root, compiler, vm, optimizer, marker;

  _ProbeSdk(this.root, this.compiler, this.vm, this.optimizer, this.marker);

  @override
  String get sdkPath => root;

  @override
  String get version => sdk.Runtime.runtime.version;

  @override
  String? get revision => '00891b1a251ec6b56a9819c6e2fedad7a9de5372';

  @override
  String get vmPlatformProductDill =>
      p.join(root, 'lib/_internal/vm_platform_product.dill');

  @override
  String get vmPlatformDill => p.join(root, 'lib/_internal/vm_platform.dill');

  @override
  String get librariesJson => p.join(root, 'lib/libraries.json');

  @override
  String get wasmPlatformDill =>
      p.join(root, 'lib/_internal/dart2wasm_platform.dill');

  @override
  String get wasmStandalonePlatformDill =>
      p.join(root, 'lib/_internal/dart2wasm_standalone_platform.dill');

  @override
  String get dartAotRuntime => compiler;

  @override
  String get dartvm => vm;

  @override
  String get wasmOpt => optimizer;

  @override
  String get genKernelSnapshot => '$marker-kernel';

  @override
  String get genSnapshot => marker;

  @override
  String get dart2wasmSnapshot => marker;

  @override
  String get dart2jsAotSnapshot => marker;

  @override
  bool get runFromBuildRoot => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DisabledRecordUseRuntime implements sdk.Runtime {
  @override
  String get version => '3.14.2';

  @override
  String get channel => 'r09-test-disabled';
}

Future<void> main(List<String> arguments) async {
  if (arguments.firstOrNull == '--linked-disabled') {
    sdk.Runtime.runtime = _DisabledRecordUseRuntime();
    exitCode = await runDartCli(arguments.skip(1).toList());
    return;
  }
  if (arguments.firstOrNull == '--upstream' ||
      arguments.firstOrNull == '--upstream-disabled') {
    if (arguments.first == '--upstream-disabled')
      sdk.Runtime.runtime = _DisabledRecordUseRuntime();
    final work = Platform.environment['R09_WORK']!;
    sdk.embeddedSdk = _ProbeSdk(
      Platform.environment['R09_SDK']!,
      p.join(work, 'compiler-runner'),
      p.join(work, 'vm-runner'),
      p.join(work, 'optimizer-runner'),
      p.join(work, 'artifact'),
    );
    final runner = DartdevRunner(arguments.skip(1).toList());
    List<dynamic>? execution;
    final drained = Completer<void>();
    final port = RawReceivePort((dynamic message) {
      if (message == null) {
        drained.complete();
      } else {
        final data = message as List<dynamic>;
        if (data.first == 1 || data.first == 2) execution = data;
        if (data.first == 4) (data[1] as SendPort).send(null);
      }
    });
    VmInteropHandler.initialize(port.sendPort);
    try {
      exitCode = await runner.run(arguments.skip(1)) ?? 0;
      port.sendPort.send(null);
      await drained.future;
      if (execution != null) {
        // The original JS command requested VM-host execution of dart2js.
        final child = await Process.start(Platform.environment['R09_DM']!, [
          'dart2js',
          ...(execution![4] as List).cast<String>(),
        ], mode: ProcessStartMode.inheritStdio);
        exitCode = await child.exitCode;
      }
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
            ..addOption('out', mandatory: true)
            ..addOption(
              'section',
              defaultsTo: 'all',
              allowed: ['all', 'validation', 'wasm', 'jit'],
            ))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new directory in build/');
  Directory(out).createSync(recursive: true);
  final work = Directory(p.join(out, '工作 with spaces'))..createSync();
  final config = (await Isolate.packageConfig)!.toFilePath();
  // main is also imported by verify_tools; Platform.script is then the suite.
  final script = p.join(projectRoot, 'test', 'verify_compile_contract.dart');
  final checks = <Map<String, dynamic>>[];

  void save(bool complete) => saveJson(p.join(out, 'verification.json'), {
    'complete': complete,
    'dm_sha256': hashFile(dm),
    'section': args['section'],
    'baseline': 'Locked upstream DartdevRunner/CompileCommand, only SDK paths/process launchers relocated to the same dm; no independent original SDK binary',
    'checks': checks,
  });

  void check(String name, bool passed, [Object? evidence]) {
    checks.add({
      'name': name,
      'passed': passed,
      'evidence': jsonDecode(
        jsonEncode(evidence, toEncodable: (value) => value.toString()),
      ),
    });
    save(false);
    if (!passed) fail('R09: $name\n$evidence');
  }

  final environment = {
    'HOME': p.join(out, 'home'),
    'PUB_CACHE': p.join(out, 'pub-cache'),
    'TMPDIR': p.join(out, 'tmp/'),
    'DART_DATA_HOME': p.join(out, 'data'),
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_VM_OPTIONS': '',
    'R09_DM': dm,
    'R09_WORK': work.path,
    'R09_SDK': p.dirname(p.dirname(dm)),
  };
  for (final key in ['HOME', 'TMPDIR'])
    Directory(environment[key]!).createSync(recursive: true);
  final sandbox = File(p.join(out, 'offline.sb'))
    ..writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');
  for (final entry in {
    'compiler-runner': 'tool=dart2wasm\ncase "\$1" in *-kernel) tool=gen_kernel;; esac\nshift\nexec "\$R09_DM" "\$tool" "\$@"',
    'vm-runner': 'exec "\$R09_DM" dartvm "\$@"',
    'optimizer-runner': 'exec "\$R09_DM" wasm-opt "\$@"',
  }.entries) {
    final file = File(p.join(work.path, entry.key))
      ..writeAsStringSync('#!/bin/sh\n${entry.value}\n');
    if ((await Process.run('/bin/chmod', ['+x', file.path])).exitCode != 0)
      fail('chmod failed');
  }
  File(p.join(work.path, 'artifact')).writeAsStringSync('linked');
  File(p.join(work.path, 'artifact-kernel')).writeAsStringSync('linked');

  Future<({int code, String stdout, String stderr})> run(
    String name,
    List<String> command, {
    String input = '',
  }) async {
    final child = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox.path, ...command],
      workingDirectory: work.path,
      environment: environment,
    );
    final output = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    child.stdin.write(input);
    await child.stdin.close();
    final code = await child.exitCode.timeout(
      const Duration(minutes: 3),
      onTimeout: () {
        child.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final result = (code: code, stdout: await output, stderr: await errors);
    File(p.join(out, '$name.stdout.log')).writeAsStringSync(result.stdout);
    File(p.join(out, '$name.stderr.log')).writeAsStringSync(result.stderr);
    check('$name terminates', code != -999, code);
    return result;
  }

  List<String> candidate(List<String> argv) => [dm, 'dart', ...argv];

  final probeKernel = p.join(out, 'upstream-probe.dill');
  final probe = await run('compile-upstream-probe', [
    dm,
    'gen_kernel',
    '--platform=${p.dirname(p.dirname(dm))}/lib/_internal/vm_platform_product.dill',
    '--packages=$config',
    '-o',
    probeKernel,
    script,
  ]);
  check('Locked upstream probe compiles', probe.code == 0, probe);

  List<String> upstream(List<String> argv) => [
    dm,
    'dartvm',
    probeKernel,
    '--upstream',
    ...argv,
  ];

  File file(String name, String contents) =>
      File(p.join(work.path, name))..writeAsStringSync(contents);

  file('web.dart', "void main() { print('R09_WEB'); }\n");
  file('static dep.dart', "String value() => 'STATIC';\n");
  final package = File(p.join(work.path, 'package/lib/value.dart'))
    ..parent.createSync(recursive: true);
  package.writeAsStringSync("String packageValue() => 'PACKAGE';\n");
  final packages = file(
    'packages.json',
    jsonEncode({
      'configVersion': 2,
      'packages': [
        {
          'name': 'r09_fixture',
          'rootUri': 'package/',
          'packageUri': 'lib/',
          'languageVersion': '3.14',
        },
      ],
    }),
  );
  final source = file('training.dart', r'''
import 'dart:io';
import 'static dep.dart';
import 'package:r09_fixture/value.dart';
Future<void> main(List<String> args) async {
  print('DEP_BEFORE=${File(args[0]).existsSync() ? File(args[0]).readAsStringSync() : "ABSENT"}');
  print('TRAIN=${value()}/${packageValue()}/${args.skip(2).toList()}');
  print('TRAILING   ');
  await Future<void>.delayed(const Duration(milliseconds: 5));
  if (args[1] == 'throw') throw StateError('TRAIN_FAILURE');
  if (args[1] != '0') exit(int.parse(args[1]));
}
''');

  if (args['section'] == 'all' || args['section'] == 'validation') {
    file('broken.dart', 'void main( { syntax error\n');
    var index = 0;
    final cases = <List<String>>[
      for (final kind in ['js', 'exe', 'aot-snapshot', 'wasm']) ...[
        ['compile', kind, '--recorded-uses=uses.json', 'missing.dart'],
        ['compile', kind, '--recorded-uses', 'uses.json'],
      ],
      for (final kind in ['exe', 'aot-snapshot', 'wasm'])
        [
          'compile',
          kind,
          '--enable-experiment=record-use',
          '--recorded-uses=uses.json',
          'missing.dart',
        ],
      for (final kind in [
        'kernel',
        'jit-snapshot',
        'exe',
        'aot-snapshot',
        'wasm',
      ]) ...[
        ['compile', kind],
        ['compile', kind, '--unknown-r09'],
        ['compile', kind, '--help'],
      ],
      ['compile', 'kernel', 'web.dart', 'extra.dart'],
      ['compile', 'kernel', '-o', 'successful.dill', 'web.dart'],
      ['compile', 'kernel', '-o', 'failed.dill', 'broken.dart'],
      for (final kind in ['kernel', 'jit-snapshot', 'exe', 'aot-snapshot']) ...[
        ['compile', kind, '--no-sound-null-safety', 'missing.dart'],
        ['compile', kind, '--no-sound-null-safety', 'web.dart'],
      ],
      for (final kind in ['kernel', 'jit-snapshot'])
        [
          'compile',
          kind,
          '--no-sound-null-safety',
          '-o',
          'missing/output',
          'web.dart',
        ],
      ['compile', 'wasm', '--shared-memory=invalid', 'web.dart'],
    ];
    for (final argv in cases) {
      final id = index++;
      final expected = await run('baseline-$id', upstream(argv));
      final actual = await run('candidate-$id', candidate(argv));
      check(
        'preflight/output matches upstream: $argv',
        actual.code == expected.code &&
            actual.stdout == expected.stdout &&
            actual.stderr == expected.stderr,
        {'baseline': expected.toString(), 'candidate': actual.toString()},
      );
    }
    // record-use is enabled by default in this locked SDK. Exercise the
    // dormant experiment gate in source as well, using the same upstream
    // mutable Runtime test seam for both implementations.
    for (final kind in ['js', 'exe', 'aot-snapshot', 'wasm']) {
      final argv = [
        'compile',
        kind,
        '--recorded-uses=uses.json',
        'missing.dart',
      ];
      final base = await run('disabled-base-$kind', [
        dm,
        'dartvm',
        probeKernel,
        '--upstream-disabled',
        ...argv,
      ]);
      final linked = await run('disabled-linked-$kind', [
        dm,
        'dartvm',
        probeKernel,
        '--linked-disabled',
        ...argv,
      ]);
      check(
        'Disabled record-use gate $kind',
        base.code == 64 &&
            linked.code == base.code &&
            base.stderr == linked.stderr &&
            base.stdout == linked.stdout,
        {'baseline': base.toString(), 'linked': linked.toString()},
      );
    }
    // Positive record-use paths must still compile, rather than rejecting the
    // option unconditionally or letting it disappear before the backend.
    for (final kind in ['wasm', 'aot-snapshot', 'exe']) {
      final uses = p.join(work.path, '$kind.uses.json');
      final result = await run(
        'record-use-$kind',
        candidate([
          'compile',
          kind,
          '--enable-experiment=record-use',
          '--recorded-uses=$uses',
          '-o',
          'recorded.$kind',
          'web.dart',
        ]),
      );
      check(
        'record-use $kind reaches backend',
        result.code == 0 && File(uses).existsSync(),
        result,
      );
    }
  }

  if (args['section'] == 'all' || args['section'] == 'wasm') {
    for (final standalone in [false, true]) {
      final argv = [
        'compile',
        'wasm',
        '-O0',
        '--no-source-maps',
        if (standalone) '--standalone',
        '-o',
        'result.wasm',
        'web.dart',
      ];
      final baseline = await run('wasm-baseline-$standalone', upstream(argv));
      final result = await run('wasm-$standalone', candidate(argv));
      check(
        'Wasm success output matches upstream ($standalone)',
        baseline.code == 0 &&
            result.code == 0 &&
            result.stdout == baseline.stdout &&
            result.stderr == baseline.stderr,
        {'baseline': baseline.toString(), 'candidate': result.toString()},
      );
      check(
        'Wasm artifact ($standalone)',
        File(p.join(work.path, 'result.wasm'))
                .readAsBytesSync()
                .take(4)
                .join(',') ==
            '0,97,115,109',
      );
    }
    for (final tail in [
      <String>['-E--dry-run'],
      <String>['missing.dart'],
    ]) {
      final argv = [
        'compile',
        'wasm',
        '-O0',
        '-o',
        'dry.wasm',
        ...tail,
        if (!tail.contains('missing.dart')) 'web.dart',
      ];
      final result = await run(
        'wasm-no-success-${tail.first}',
        candidate(argv),
      );
      check(
        'No Generated message for dry-run/failure',
        !result.stdout.contains('Generated wasm module'),
        result,
      );
    }
  }

  if (args['section'] == 'all' || args['section'] == 'jit') {
    String escaped(String value) =>
        value.replaceAll('\\', '\\\\').replaceAll(' ', r'\ ');

    final dep = p.join(work.path, 'training.d');
    final snapshot = p.join(work.path, r'trained \ result.jit');

    Future<({int code, String stdout, String stderr})> train(
      String label,
      String behavior, {
      String? depfile,
      String? entry,
      bool baseline = false,
    }) => run(
      label,
      (baseline ? upstream : candidate)([
        'compile',
        'jit-snapshot',
        '--depfile=${depfile ?? dep}',
        '--packages=${packages.path}',
        '-o',
        snapshot,
        entry ?? source.path,
        depfile ?? dep,
        behavior,
        '--training',
        '',
        '中文',
      ]),
      input: 'STDIN\n',
    );

    final trained = await train('jit-success', '0');
    check(
      'Training sees no frontend depfile',
      trained.code == 0 && trained.stdout.contains('DEP_BEFORE=ABSENT'),
      trained,
    );
    check(
      'Training preserves ordered argv',
      trained.stdout.contains('TRAIN=STATIC/PACKAGE/[--training, , 中文]'),
      trained,
    );
    check(
      'Training output follows upstream line forwarding',
      trained.stdout.contains('TRAILING\n') &&
          !trained.stdout.contains('TRAILING   '),
      trained,
    );
    final dependencies = File(dep).readAsStringSync();
    check(
      'JIT depfile target escapes spaces/backslashes',
      dependencies.startsWith('${escaped(p.canonicalize(snapshot))}: '),
      dependencies,
    );
    check(
      'JIT depfile retains source and static import',
      dependencies.contains(escaped(source.path)) &&
          dependencies.contains(escaped(p.join(work.path, 'static dep.dart'))),
      dependencies,
    );
    check(
      'JIT depfile includes package import',
      dependencies.contains(escaped(package.path)),
      dependencies,
    );
    check(
      'JIT depfile has no deleted temporary Kernel path',
      !dependencies.contains('dm-compile-jit-'),
      dependencies,
    );
    File(p.join(out, 'source-dependencies.txt'))
        .writeAsStringSync(dependencies);
    for (final behavior in ['23', 'throw']) {
      for (final existing in [false, true]) {
        final f = File(dep);
        if (f.existsSync()) f.deleteSync();
        if (existing) f.writeAsStringSync('SENTINEL');
        final result = await train('jit-failure-$behavior-$existing', behavior);
        check(
          'Training failure preserves depfile ($behavior/$existing)',
          result.code == (behavior == '23' ? 23 : 255) &&
              (existing ? f.readAsStringSync() == 'SENTINEL' : !f.existsSync()),
          result,
        );
      }
    }
    // A bad depfile path must fail after training, as in the real VM, rather
    // than preventing the user's training program from executing.
    final bad = await train(
      'jit-bad-depfile',
      '0',
      depfile: p.join(work.path, 'absent/deps'),
    );
    check(
      'Depfile open failure belongs to training VM',
      bad.code == 255 &&
          bad.stdout.contains('TRAIN=STATIC') &&
          bad.stderr.contains('Unable to open snapshot depfile'),
      bad,
    );
    // Original VM on precompiled Kernel has no frontend dependency service.
    final kernel = p.join(work.path, 'training.dill');
    final compiled = await run(
      'jit-kernel',
      candidate([
        'compile',
        'kernel',
        '--packages=${packages.path}',
        '-o',
        kernel,
        source.path,
      ]),
    );
    check('Kernel fixture compiles', compiled.code == 0, compiled);
    File(dep).deleteSync();
    final baseline = await train(
      'jit-dill-baseline',
      '0',
      entry: kernel,
      baseline: true,
    );
    final baselineDeps = File(dep).readAsStringSync();
    File(dep).deleteSync();
    final fromKernel = await train('jit-dill', '0', entry: kernel);
    check(
      'Kernel-input JIT depfile matches upstream VM',
      baseline.code == 0 &&
          fromKernel.code == 0 &&
          fromKernel.stdout == baseline.stdout &&
          fromKernel.stderr == baseline.stderr &&
          File(dep).readAsStringSync() == baselineDeps,
      {'baseline': baselineDeps, 'actual': File(dep).readAsStringSync()},
    );
    final childSource = file(
      'child.dart',
      "import 'dart:isolate';\nvoid main(List<String> args, SendPort port) { port.send('DYNAMIC_CHILD'); }\n",
    );
    final childKernel = p.join(work.path, 'child.dill');
    final dynamicSource = file('dynamic.dart', r"""
import 'dart:io';
import 'dart:isolate';
Future<void> main(List<String> args) async {
  print('DEP_BEFORE=${File(args[0]).existsSync()}');
  final port = ReceivePort();
  await Isolate.spawnUri(Uri.file(args[1]), [], port.sendPort);
  print(await port.first);
}
""");
    final dynamicKernel = p.join(work.path, 'dynamic.dill');
    for (final pair in [
      (childSource.path, childKernel),
      (dynamicSource.path, dynamicKernel),
    ]) {
      final r = await run(
        'dynamic-compile-${p.basename(pair.$2)}',
        candidate(['compile', 'kernel', '-o', pair.$2, pair.$1]),
      );
      check('Dynamic fixture compiles ${pair.$2}', r.code == 0, r);
    }
    String? expectedDynamic;
    for (final baseline in [true, false]) {
      final dynamicDep = File(p.join(work.path, 'dynamic.d'));
      if (dynamicDep.existsSync()) dynamicDep.deleteSync();
      final argv = [
        'compile',
        'jit-snapshot',
        '--depfile=${dynamicDep.path}',
        '-o',
        p.join(work.path, 'dynamic.jit'),
        dynamicKernel,
        dynamicDep.path,
        childKernel,
      ];
      final r = await run(
        'dynamic-training-$baseline',
        (baseline ? upstream : candidate)(argv),
      );
      check(
        'Training loads dynamic Kernel isolate ($baseline)',
        r.code == 0 &&
            r.stdout.contains('DYNAMIC_CHILD') &&
            r.stdout.contains('DEP_BEFORE=false'),
        r,
      );
      if (baseline) {
        expectedDynamic = dynamicDep.readAsStringSync();
      } else {
        check(
          'Dynamic Kernel dependency behavior matches upstream VM',
          dynamicDep.readAsStringSync() == expectedDynamic,
          {
            'baseline': expectedDynamic,
            'actual': dynamicDep.readAsStringSync(),
          },
        );
      }
    }
    // The successfully trained snapshot must be usable by the same linked VM.
    final replay = await run('jit-replay', [
      dm,
      'dartvm',
      snapshot,
      dep,
      '0',
      'replay',
    ], input: 'REPLAY\n');
    check(
      'Trained JIT snapshot executes',
      replay.code == 0 &&
          replay.stdout.contains('TRAIN=STATIC/PACKAGE/[replay]'),
      replay,
    );
    check(
      'Training temporary directories cleaned',
      Directory(environment['TMPDIR']!)
          .listSync()
          .where((e) => p.basename(e.path).startsWith('dm-compile-jit-'))
          .isEmpty,
    );
  }
  save(true);
  print('DM_COMPILE_CONTRACT_PASS ${checks.length} checks');
}
