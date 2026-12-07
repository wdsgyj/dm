// R08: upstream main diagnostics and explicit optimizer selection.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/args.dart';
import 'package:dm/src/util.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true)
            ..addOption('node', help: 'Optional Node with Wasm GC support.')
            ..addMultiOption('node-option', splitCommas: false)
            ..addOption(
              'section',
              defaultsTo: 'all',
              allowed: ['all', 'diagnostics', 'optimizer'],
            ))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final sdk = p.dirname(p.dirname(dm));
  final node = args['node'] == null
      ? null
      : File(args['node']).resolveSymbolicLinksSync();
  final nodeOptions = List<String>.from(args['node-option']);
  final config = (await Isolate.packageConfig)!.toFilePath();
  final upstream = p.join(buildRoot, 'vendor/dart2wasm/bin/dart2wasm.dart');
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new directory in build/');
  }
  Directory(out).createSync(recursive: true);
  final work = Directory(p.join(out, '工作 目录'))..createSync();
  final checks = <Map<String, dynamic>>[];

  void save(bool complete) => saveJson(p.join(out, 'verification.json'), {
    'complete': complete,
    'dm_sha256': hashFile(dm),
    'baseline': 'Locked upstream dart2wasm main with default IO, run by the same dm JIT; not an independent original SDK binary',
    'section': args['section'],
    'node': node,
    'node_options': nodeOptions,
    'sandbox': 'Network and independent SDK helper execution denied; explicit test optimizer delegates only to this dm wasm-opt',
    'checks': checks,
  });

  void record(String name, Object evidence) {
    checks.add({'name': name, 'passed': true, 'evidence': evidence});
    save(false);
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
    'DART_DATA_HOME': p.join(out, 'data'),
    'TMPDIR': p.join(out, 'tmp/'),
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_VM_OPTIONS': '',
    'R08_DM': dm,
  };
  for (final name in ['HOME', 'TMPDIR']) {
    Directory(environment[name]!).createSync(recursive: true);
  }

  Future<({int code, String stdout, String stderr})> run(
    String label,
    List<String> argv, {
    int expected = 0,
    Map<String, String> env = const {},
  }) async {
    final child = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox.path, ...argv],
      workingDirectory: work.path,
      environment: {...environment, ...env},
    );
    final output = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    await child.stdin.close();
    final code = await child.exitCode.timeout(
      const Duration(minutes: 3),
      onTimeout: () {
        child.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final stdout = await output, stderr = await errors;
    File(p.join(out, '$label.stdout.log')).writeAsStringSync(stdout);
    File(p.join(out, '$label.stderr.log')).writeAsStringSync(stderr);
    checks.add({
      'name': label,
      'command': argv,
      'exit_code': code,
      'expected': expected,
      'passed': code == expected,
    });
    save(false);
    if (code != expected)
      fail('$label: exit $code, expected $expected\n$stdout$stderr');
    return (code: code, stdout: stdout, stderr: stderr);
  }

  List<String> raw(List<String> values, {bool original = false}) => [
    dm,
    if (original) ...['dart', '--packages=$config', upstream] else 'dart2wasm',
    ...values,
  ];

  final platform = p.join(sdk, 'lib/_internal/dart2wasm_platform.dill');
  File(p.join(work.path, 'main.dart'))
      .writeAsStringSync("void main() { print('R08_PASS'); }\n");
  File(p.join(work.path, 'bad.dart'))
      .writeAsStringSync('void main() { missing(); }\n');
  File(p.join(work.path, 'broken.dill'))
      .writeAsStringSync('R08 invalid Kernel');
  File(p.join(work.path, 'packages.json'))
      .writeAsStringSync('{"configVersion":2,"packages":[]}');
  File(p.join(work.path, 'run.mjs')).writeAsStringSync(r'''
import {readFile} from 'node:fs/promises';
import {pathToFileURL} from 'node:url';
const filename = process.argv[2];
const {compile} = await import(pathToFileURL(filename.replace(/\.wasm$/, '.mjs')));
const app = await compile(await readFile(filename));
const instance = await app.instantiate({});
instance.invokeMain();
''');

  if (args['section'] != 'optimizer') {
    for (final (label, flags, source, expected)
        in <(String, List<String>, String, int)>[
          ('dry-verbose', ['--dry-run', '--verbose'], 'main.dart', 0),
          ('dry-invalid', ['--dry-run'], 'bad.dart', 0),
          ('normal-invalid', ['--phases=cfe'], 'bad.dart', 254),
        ]) {
      final argv = [
        '--platform=$platform',
        '--packages=packages.json',
        ...flags,
        source,
        flags.contains('--phases=cfe') ? 'diagnostic.dill' : 'diagnostic.wasm',
      ];
      final reference = await run(
        'upstream-$label',
        raw(argv, original: true),
        expected: expected,
      );
      final actual = await run(label, raw(argv), expected: expected);
      if (actual.stdout != reference.stdout ||
          actual.stderr != reference.stderr) {
        fail('$label: stdout/stderr differ from upstream');
      }
      if (File(p.join(work.path, 'diagnostic.dill')).existsSync() ||
          File(p.join(work.path, 'diagnostic.wasm')).existsSync()) {
        fail('$label wrote a Wasm artifact');
      }
      record('$label matches upstream streams and no output artifact', true);
    }
    // A corrupt SDK Kernel exercises the actual CFE crash result, including
    // its upstream message prefix and stdout placement (stack frames vary).
    final crashArgs = [
      '--platform=broken.dill',
      '--packages=packages.json',
      '--phases=cfe',
      'main.dart',
      'crash.dill',
    ];
    final reference = await run(
      'upstream-cfe-crash',
      raw(crashArgs, original: true),
      expected: 252,
    );
    final actual = await run('cfe-crash', raw(crashArgs), expected: 252);
    if (!reference.stdout.startsWith('The compiler crashed with: ') ||
        actual.stdout.split('\n').first != reference.stdout.split('\n').first ||
        actual.stderr != reference.stderr ||
        actual.stdout.split('\n').length < 3) {
      fail('CFE crash text/stream/stack changed');
    }
    record('CFE crash diagnostic and exit match upstream', true);
    await run('cli-dry-verbose', [
      dm,
      'dart',
      'compile',
      'wasm',
      '--verbose',
      '-E--dry-run',
      '-o',
      'cli-dry.wasm',
      'main.dart',
    ]);
    if (File(p.join(work.path, 'cli-dry.wasm')).existsSync())
      fail('CLI dry-run wrote Wasm');
    final text = File(p.join(out, 'cli-dry-verbose.stdout.log'))
        .readAsStringSync();
    if (!text.contains('Running dart compile wasm...') ||
        !text.contains('Translator options:')) {
      fail('Public compile CLI did not preserve upstream verbose output');
    }
    record('compile wasm forwards verbose/dry-run', true);
  }

  if (args['section'] != 'diagnostics') {
    // The explicitly selected executable records exact argv and overlap, then
    // runs the real linked optimizer. It can also simulate a failing program.
    final proxySource = File(p.join(work.path, 'optimizer.dart'))
      ..writeAsStringSync(r'''
import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  final env = Platform.environment;
  final directory = Directory(env['R08_EVENTS']!)..createSync(recursive: true);
  final file = File('${directory.path}/$pid.json');
  final data = <String, Object?>{'pid': pid, 'argv': args,
    'start': DateTime.now().microsecondsSinceEpoch};
  file.writeAsStringSync(jsonEncode(data));
  final delay = int.parse(env['R08_DELAY'] ?? '0');
  await Future<void>.delayed(Duration(milliseconds: delay));
  if (env['R08_FAIL'] == '1') {
    stdout.writeln('R08_OPT_STDOUT'); stderr.writeln('R08_OPT_STDERR'); exitCode = 23;
  } else {
    final result = await Process.run(env['R08_DM']!, ['wasm-opt', ...args]);
    stdout.write(result.stdout); stderr.write(result.stderr); exitCode = result.exitCode;
    // Upstream captures successful optimizer output instead of printing it.
    stdout.writeln('R08_OPT_SUCCESS_CAPTURED');
  }
  data['end'] = DateTime.now().microsecondsSinceEpoch;
  data['exit_code'] = exitCode;
  file.writeAsStringSync(jsonEncode(data));
}
''');

    String quote(String s) => "'${s.replaceAll("'", "'\"'\"'")}'";

    final proxy = File(p.join(work.path, 'selected optimizer with spaces'))
      ..writeAsStringSync(
        '#!/bin/sh\nexec ${quote(dm)} dart ${quote('--packages=$config')} ${quote(proxySource.path)} "\$@"\n',
      );
    final chmod = await Process.run('/bin/chmod', ['755', proxy.path]);
    if (chmod.exitCode != 0) fail('Cannot prepare optimizer fixture');

    List<Map<String, dynamic>> events(String label) =>
        !Directory(p.join(work.path, label)).existsSync()
        ? []
        : Directory(p.join(work.path, label))
              .listSync()
              .whereType<File>()
              .map(
                (f) => jsonDecode(f.readAsStringSync()) as Map<String, dynamic>,
              )
              .toList();

    Future<void> artifact(
      String name, {
      bool maps = false,
      bool deferred = false,
    }) async {
      final f = File(p.join(work.path, name));
      if (f.readAsBytesSync().take(8).join(',') != '0,97,115,109,1,0,0,0')
        fail('Invalid Wasm: $name');
      if (!File(p.setExtension(f.path, '.mjs')).existsSync())
        fail('Missing JS runtime');
      if (maps) {
        final map = jsonDecode(File('${f.path}.map').readAsStringSync()) as Map;
        if (map['version'] != 3 || map['sources'] is! List)
          fail('Invalid source map');
      }
      record('$name actual artifact', {
        'sha256': hashFile(f.path),
        'bytes': f.lengthSync(),
      });
      if (node != null && !deferred) {
        final result = await run('$name-node', [
          node,
          ...nodeOptions,
          'run.mjs',
          f.path,
        ]);
        if (result.stdout.trim() != 'R08_PASS')
          fail('Incorrect optimized program result');
        record('$name optimized program executed', true);
      }
    }

    final base = [
      '--platform=$platform',
      '--packages=packages.json',
      '--phases=cfe,tfa,codegen,opt',
    ];
    // Original IO proves the explicit tool is executable before testing dm.
    final explicit = [
      ...base,
      '--wasm-opt=${proxy.path}',
      '--verbose',
      '--save-unopt',
      '--no-strip-wasm',
      'main.dart',
      'selected output.wasm',
    ];
    final reference = await run(
      'upstream-explicit',
      raw(explicit, original: true),
      env: {'R08_EVENTS': p.join(work.path, 'reference-events')},
    );
    final referenceEvents = events('reference-events');
    if (referenceEvents.length != 1)
      fail('Upstream did not execute selected optimizer');
    final actual = await run(
      'explicit',
      raw(explicit),
      env: {'R08_EVENTS': p.join(work.path, 'actual-events')},
    );
    final actualEvents = events('actual-events');
    if (actualEvents.length != 1 ||
        jsonEncode(actualEvents.single['argv']) !=
            jsonEncode(referenceEvents.single['argv'])) {
      fail('Explicit optimizer was ignored or argv changed');
    }
    for (final value in [reference, actual]) {
      if (!value.stdout.contains('Running wasm-opt [') ||
          !value.stdout.contains('wasm-opt path = ${File(proxy.path).uri}') ||
          value.stdout.contains('R08_OPT_SUCCESS_CAPTURED') ||
          value.stderr.isNotEmpty) {
        fail('Optimizer verbose/output capture behavior changed');
      }
    }
    final flags = (actualEvents.single['argv'] as List).cast<String>();
    if (!flags.contains('-g') ||
        !flags.contains('-ism') ||
        !flags.contains('-osm') ||
        flags[flags.indexOf('-osu') + 1] != 'selected%20output.wasm.map' ||
        !File(p.join(work.path, 'selected output.unopt.wasm')).existsSync()) {
      fail('Optimizer source-map/strip/save-unopt arguments changed');
    }
    record(
      'explicit optimizer exact upstream argv, capture and artifacts',
      flags,
    );
    await artifact('selected output.wasm', maps: true);
    // Relative paths and repeated URI options keep upstream last-value rules.
    await run(
      'explicit-relative-last-wins',
      raw([
        ...base,
        '--wasm-opt=missing-optimizer',
        '--wasm-opt',
        p.basename(proxy.path),
        '--no-source-maps',
        'main.dart',
        'relative.wasm',
      ]),
      env: {'R08_EVENTS': p.join(work.path, 'relative-events')},
    );
    if (events('relative-events').length != 1)
      fail('Relative selected optimizer not used');
    await artifact('relative.wasm');
    await run(
      'cli-explicit-uri',
      [
        dm,
        'dart',
        'compile',
        'wasm',
        '--no-source-maps',
        '-E--wasm-opt=${proxy.uri}',
        '-o',
        'cli-explicit.wasm',
        'main.dart',
      ],
      env: {'R08_EVENTS': p.join(work.path, 'cli-events')},
    );
    if (events('cli-events').length != 1)
      fail('Public CLI dropped optimizer selection');
    await artifact('cli-explicit.wasm');
    for (final original in [true, false]) {
      final label = original
          ? 'upstream-failing-optimizer'
          : 'failing-optimizer';
      final failed = await run(
        label,
        raw([
          ...base,
          '--wasm-opt=${proxy.path}',
          '--no-source-maps',
          'main.dart',
          'failed.wasm',
        ], original: original),
        expected: 255,
        env: {
          'R08_FAIL': '1',
          'R08_EVENTS': p.join(work.path, '$label-events'),
        },
      );
      if (!failed.stderr.contains('with exit code 23:') ||
          !failed.stderr.contains('R08_OPT_STDOUT\n\nR08_OPT_STDERR') ||
          failed.stdout.isNotEmpty)
        fail('Lost external optimizer failure information');
    }
    record('external optimizer exit, stdout and stderr preserved', true);
    for (final original in [true, false]) {
      final label = original
          ? 'upstream-missing-optimizer'
          : 'missing-optimizer';
      final failed = await run(
        label,
        raw([
          ...base,
          '--wasm-opt=does-not-exist',
          '--no-source-maps',
          'main.dart',
          'missing.wasm',
        ], original: original),
        expected: 255,
      );
      if (!failed.stderr.contains('ProcessException:') ||
          !failed.stderr.contains('does-not-exist')) {
        fail('Missing optimizer silently fell back to embedded implementation');
      }
    }
    record('missing optimizer rejected without fallback', true);
    // No optimization phase must not launch even an explicitly invalid tool.
    await run(
      'no-opt',
      raw([
        '--platform=$platform',
        '--wasm-opt=does-not-exist',
        '--phases=cfe,tfa,codegen',
        'main.dart',
        'no-opt.wasm',
      ]),
    );
    await artifact('no-opt.wasm', maps: true);

    File(p.join(work.path, 'a.dart'))
        .writeAsStringSync("int answer() => int.parse('21');\n");
    File(p.join(work.path, 'b.dart'))
        .writeAsStringSync("int answer() => int.parse('22');\n");
    File(p.join(work.path, 'multi.dart')).writeAsStringSync('''
import 'a.dart' deferred as a;
import 'b.dart' deferred as b;
Future<void> main() async {
  await a.loadLibrary(); print(a.answer());
  await b.loadLibrary(); print(b.answer());
}
''');
    for (final limit in [1, 2, -1]) {
      final label = 'concurrency-$limit';
      await run(
        label,
        raw([
          ...base,
          '--wasm-opt=${proxy.path}',
          '--enable-deferred-loading',
          '--no-source-maps',
          '--wasm-opt-process-limit=$limit',
          'multi.dart',
          '$label.wasm',
        ]),
        env: {
          'R08_EVENTS': p.join(work.path, '$label-events'),
          'R08_DELAY': '1000',
        },
      );
      final records = events('$label-events');
      if (records.length < 3 || records.any((v) => v['exit_code'] != 0)) {
        fail('Not all deferred modules used the selected optimizer');
      }
      final points =
          <(int, int)>[
            for (final v in records) ...[
              (v['start'] as int, 1),
              (v['end'] as int, -1),
            ],
          ]..sort(
            (a, b) =>
                a.$1 == b.$1 ? a.$2.compareTo(b.$2) : a.$1.compareTo(b.$1),
          );
      var active = 0, maxActive = 0;
      for (final point in points) {
        active += point.$2;
        if (active > maxActive) maxActive = active;
      }
      if ((limit == 1 && maxActive != 1) ||
          (limit == 2 && maxActive != 2) ||
          (limit == -1 && maxActive < 2))
        fail('Optimizer concurrency limit ignored: $limit / $maxActive');
      record('$label real process overlap', {
        'modules': records.length,
        'max_active': maxActive,
      });
      await artifact('$label.wasm', deferred: true);
    }
    // The default path must stay offline and use linked native code. A failing
    // executable named wasm-opt on PATH must never be launched implicitly.
    final poison = File(p.join(work.path, 'poison/wasm-opt'))
      ..parent.createSync(recursive: true);
    poison.writeAsStringSync('#!/bin/sh\nexit 91\n');
    await Process.run('/bin/chmod', ['755', poison.path]);
    await run(
      'embedded-default',
      raw([...base, '--verbose', 'main.dart', 'embedded.wasm']),
      env: {'PATH': poison.parent.path},
    );
    await artifact('embedded.wasm', maps: true);
    record('default linked optimizer ignores PATH executables', true);
  }
  save(true);
  print('DM_WASM_TOOL_BEHAVIOR_PASS ${checks.length}');
}
