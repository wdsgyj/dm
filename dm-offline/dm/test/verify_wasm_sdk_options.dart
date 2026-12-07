// R06: SDK defaults must respect the raw upstream platform/spec alternatives.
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
            ..addOption(
              'node',
              help: 'Optional Node with Wasm GC/js-string support.',
            )
            ..addMultiOption('node-option', splitCommas: false))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new directory in build/');
  }
  Directory(out).createSync(recursive: true);
  final sdk = p.dirname(p.dirname(dm));
  final config = (await Isolate.packageConfig)!.toFilePath();
  final upstream = p.join(buildRoot, 'vendor/dart2wasm/bin/dart2wasm.dart');
  final String? node = args['node'] == null
      ? null
      : File(args['node']).resolveSymbolicLinksSync();
  final nodeOptions = List<String>.from(args['node-option']);
  final checks = <Map<String, dynamic>>[];
  final hash = hashFile(dm);

  void save(bool complete) => saveJson(p.join(out, 'verification.json'), {
    'complete': complete,
    'dm_sha256': hash,
    'baseline': 'Locked dart2wasm source executed by the same dm; not an independent SDK binary',
    'sandbox': 'network and independent SDK helper execution denied',
    'node': node ?? 'not requested: artifact checks only; pass --node to execute JS-hosted modules',
    'node_options': nodeOptions,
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
    'DART_DATA_HOME': p.join(out, 'data'),
    'PUB_CACHE': p.join(out, 'pub-cache'),
    'TMPDIR': p.join(out, 'tmp/'),
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_VM_OPTIONS': '',
  };
  Directory(environment['HOME']!).createSync();
  Directory(environment['TMPDIR']!).createSync();
  final work = Directory(p.join(out, '工作 目录'))..createSync();
  Link(p.join(work.path, 'SDK libraries with spaces'))
      .createSync(p.join(sdk, 'lib'));
  const spec = 'SDK libraries with spaces/libraries.json';
  const platform = 'caller platform.dill';
  Link(p.join(work.path, platform))
      .createSync(p.join(sdk, 'lib/_internal/dart2wasm_platform.dill'));
  const source = 'main with spaces.dart';
  const program = "void main() { print('R06_WASM_PASS'); }\n";
  File(p.join(work.path, source)).writeAsStringSync(program);
  File(p.join(work.path, '--libraries-spec=source.dart'))
      .writeAsStringSync(program);
  File(p.join(work.path, 'run.mjs')).writeAsStringSync(r'''
import {readFile} from 'node:fs/promises';
import {pathToFileURL} from 'node:url';
const modulePath = process.argv[2];
const {compile} = await import(pathToFileURL(modulePath.replace(/\.wasm$/, '.mjs')));
const app = await compile(await readFile(modulePath));
const instance = await app.instantiate({});
instance.invokeMain();
''');

  Future<({int code, String text})> run(
    String label,
    List<String> argv, {
    int? expected = 0,
    String? contains,
  }) async {
    final child = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox.path, ...argv],
      workingDirectory: work.path,
      environment: environment,
    );
    final stdout = child.stdout.transform(utf8.decoder).join();
    final stderr = child.stderr.transform(utf8.decoder).join();
    await child.stdin.close();
    final code = await child.exitCode.timeout(
      const Duration(minutes: 3),
      onTimeout: () {
        child.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final output = '${await stdout}${await stderr}';
    File(p.join(out, '$label.log')).writeAsStringSync(output);
    final passed =
        code != -999 &&
        (expected == null ? code != 0 : code == expected) &&
        (contains == null || output.contains(contains));
    checks.add({
      'name': label,
      'command': argv,
      'exit_code': code,
      'expected': expected ?? 'nonzero',
      'passed': passed,
      'log': '$label.log',
    });
    save(false);
    if (!passed) fail('$label: exit $code, expected $expected\n$output');
    return (code: code, text: output);
  }

  List<String> raw(List<String> argv, {bool original = false}) => [
    dm,
    if (original) ...['dart', '--packages=$config', upstream] else 'dart2wasm',
    ...argv,
  ];

  Future<void> artifact(String label, {bool standalone = false}) async {
    final file = File(p.join(work.path, '$label.wasm'));
    final bytes = file.readAsBytesSync();
    if (bytes.length < 8 || bytes.take(8).join(',') != '0,97,115,109,1,0,0,0') {
      fail('$label: invalid Wasm module');
    }
    if (!standalone && !File(p.setExtension(file.path, '.mjs')).existsSync()) {
      fail('$label: missing JS runtime');
    }
    record('$label artifact', {
      'wasm_bytes': bytes.length,
      'sha256': hashFile(file.path),
    });
    if (node != null && !standalone) {
      await run('$label-execute', [
        node,
        ...nodeOptions,
        'run.mjs',
        file.path,
      ], contains: 'R06_WASM_PASS');
    }
  }

  // Compile the SDK from source using the actual mutually exclusive alternative,
  // not merely a parser probe. This also establishes the before-fix baseline.
  await run(
    'upstream-spec',
    raw([
      '--libraries-spec=$spec',
      source,
      'upstream-spec.wasm',
    ], original: true),
  );
  await artifact('upstream-spec');
  await run(
    'spec-equals',
    raw(['--libraries-spec=$spec', source, 'spec-equals.wasm']),
  );
  await artifact('spec-equals');
  await run(
    'spec-separated',
    raw(['--libraries-spec', spec, source, 'spec-separated.wasm']),
  );
  await artifact('spec-separated');
  final specUri = File(p.join(work.path, spec)).uri.toString();
  await run(
    'spec-uri-last-wins',
    raw([
      '--libraries-spec=missing.json',
      '--libraries-spec=$specUri',
      source,
      'spec-uri-last-wins.wasm',
    ]),
  );
  await artifact('spec-uri-last-wins');
  await run('default', raw([source, 'default.wasm']));
  await artifact('default');
  await run(
    'platform-last-wins',
    raw([
      '--platform=missing.dill',
      '--platform',
      platform,
      source,
      'platform-last-wins.wasm',
    ]),
  );
  await artifact('platform-last-wins');

  // A token consumed as an option's value, or following --, is not a selector.
  await run(
    'option-looking-value',
    raw([
      '--depfile',
      '--libraries-spec=dependency-file',
      source,
      'option-looking-value.wasm',
    ]),
  );
  await artifact('option-looking-value');
  if (!File(p.join(work.path, '--libraries-spec=dependency-file'))
      .existsSync()) {
    fail('The option-looking depfile value was lost');
  }
  record('option-looking depfile written', true);
  await run(
    'end-of-options',
    raw(['--', '--libraries-spec=source.dart', 'end-of-options.wasm']),
  );
  await artifact('end-of-options');

  // Compare errors against the locked original parser/compiler. Explicit invalid
  // paths must fail, never silently fall back to a working SDK default.
  const conflict = 'Either --libraries-spec or --platform has to be supplied.';
  final invalid = <(String, List<String>, int?, String)>[
    (
      'both',
      ['--platform=$platform', '--libraries-spec=$spec', source, 'bad.wasm'],
      64,
      conflict,
    ),
    (
      'both-separated',
      ['--libraries-spec', spec, '--platform', platform, source, 'bad.wasm'],
      64,
      conflict,
    ),
    (
      'missing-value',
      [source, 'bad.wasm', '--libraries-spec'],
      64,
      'Missing argument for',
    ),
    (
      'unknown-option',
      ['--unknown-r06-option', source, 'bad.wasm'],
      64,
      'Could not find an option',
    ),
    (
      'invalid-spec-last',
      [
        '--libraries-spec=$spec',
        '--libraries-spec=missing.json',
        source,
        'bad.wasm',
      ],
      null,
      'missing.json',
    ),
    (
      'invalid-platform-last',
      ['--platform=$platform', '--platform=missing.dill', source, 'bad.wasm'],
      null,
      'missing.dill',
    ),
    ('empty-spec', ['--libraries-spec=', source, 'bad.wasm'], null, ''),
  ];
  for (final (label, argv, expected, message) in invalid) {
    final baseline = await run(
      'upstream-$label',
      raw(argv, original: true),
      expected: expected,
      contains: message,
    );
    await run(label, raw(argv), expected: baseline.code, contains: message);
    if (File(p.join(work.path, 'bad.wasm')).existsSync()) {
      fail('$label: invalid invocation produced a module');
    }
  }

  // dartdev's public compile CLI explicitly selects its normal/standalone
  // platform before -E options. Adding libraries-spec is an upstream conflict.
  for (final standalone in [false, true]) {
    final label = standalone ? 'cli-standalone' : 'cli-default';
    await run(label, [
      dm,
      'dart',
      'compile',
      'wasm',
      '-O0',
      '--no-source-maps',
      if (standalone) '--standalone',
      '-o',
      '$label.wasm',
      source,
    ]);
    await artifact(label, standalone: standalone);
  }
  await run('cli-platform-override', [
    dm,
    'dart',
    'compile',
    'wasm',
    '-O0',
    '-E--platform=missing.dill',
    '-E--platform=$platform',
    '-o',
    'cli-platform-override.wasm',
    source,
  ]);
  await artifact('cli-platform-override');
  await run(
    'cli-spec-conflict',
    [
      dm,
      'dart',
      'compile',
      'wasm',
      '-E--libraries-spec=$spec',
      '-o',
      'bad.wasm',
      source,
    ],
    expected: 64,
    contains: conflict,
  );

  // Preserve the pre-existing in-process native optimizer and module pipeline.
  await run(
    'optimized-spec',
    raw([
      '--libraries-spec=$spec',
      '--phases=cfe,tfa,codegen,opt',
      '--save-unopt',
      source,
      'optimized-spec.wasm',
    ]),
  );
  await artifact('optimized-spec');
  if (!File(p.join(work.path, 'optimized-spec.unopt.wasm')).existsSync()) {
    fail('Missing unoptimized module');
  }
  File(p.join(work.path, 'deferred.dart'))
      .writeAsStringSync("int answer() => int.parse('42');\n");
  File(p.join(work.path, 'multi.dart')).writeAsStringSync(
    "import 'deferred.dart' deferred as d;\nFuture<void> main() async { await d.loadLibrary(); print(d.answer()); }\n",
  );
  await run(
    'deferred-default',
    raw([
      '--enable-deferred-loading',
      '--phases=cfe,tfa,codegen,opt',
      'multi.dart',
      'multi.wasm',
    ]),
  );
  final modules = work
      .listSync()
      .whereType<File>()
      .where(
        (f) =>
            p.basename(f.path).startsWith('multi') && f.path.endsWith('.wasm'),
      )
      .length;
  if (modules < 2) fail('Missing deferred modules');
  record('optimized deferred modules', modules);
  save(true);
  print('DM_WASM_SDK_OPTIONS_PASS ${checks.length}');
}
