// Parser and product regression for dmr build. All fixtures stay under --out.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/build.dart' show BuildRequest, RuntimeMode;
import 'package:dm/src/compiler.dart';
import 'package:dm/src/util.dart';
import 'package:dm/src/dart_symbols.dart';

Future<void> main(List<String> arguments) async {
  final options =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(options['dm']).absolute.path;
  final out = Directory(options['out']).absolute.path;
  if (Directory(out).existsSync()) fail('Output already exists: $out');
  Directory(out).createSync(recursive: true);
  var parserChecks = 0;

  void check(bool condition, String message) {
    ++parserChecks;
    if (!condition) fail(message);
  }

  void rejects(List<String> args, String message) {
    try {
      parseBuildOptions(args);
    } on FormatException catch (error) {
      check(
        error.toString().contains(message),
        'Wrong rejection for $args: $error',
      );
      return;
    }
    fail('Accepted invalid build options: $args');
  }

  final defaults = parseBuildOptions([]);
  for (final option in ['ndk', 'ohos-sdk']) {
    rejects(['-$option', '/unused'], 'no longer supported');
    rejects(['-$option=/unused'], 'no longer supported');
    check(
      !buildParser().options.containsKey(option),
      'Toolchain override remains in help: $option',
    );
  }
  check(
    defaults['C'] == '.' &&
        defaults['o'] == './build' &&
        defaults['target'] == 'macos-arm64' &&
        defaults['mode'] == 'release' &&
        defaults['buildmode'] == 'exe' &&
        !defaults['v'],
    'Wrong defaults',
  );
  for (final mode in RuntimeMode.values) {
    final expected = mode == RuntimeMode.release;
    check(
      BuildRequest(runtimeMode: mode).obfuscate == expected,
      'Wrong API obfuscation default: $mode',
    );
    check(
      BuildRequest.fromArguments(parseBuildOptions(['-mode', mode.name]))
              .obfuscate ==
          expected,
      'Wrong CLI obfuscation default: $mode',
    );
    for (final enabled in [false, true]) {
      check(
        BuildRequest(runtimeMode: mode, obfuscate: enabled).obfuscate ==
            enabled,
        'API ignores explicit obfuscation: $mode/$enabled',
      );
      check(
        BuildRequest.fromArguments(
              parseBuildOptions([
                '-mode',
                mode.name,
                enabled ? '-obfuscate' : '-no-obfuscate',
              ]),
            ).obfuscate ==
            enabled,
        'CLI ignores explicit obfuscation: $mode/$enabled',
      );
    }
  }
  rejects(['-no-obfuscate=false'], 'does not take a value');
  rejects(['-no-v'], 'Unknown build option');
  final flags = parseBuildOptions([
    '-kflags',
    '-DNAME="two words"',
    '-kflags=-DOTHER=value',
    '-ldflags',
    '-L"with spaces" -lfoo',
    '-sflags',
    '--deterministic',
  ]);
  check(
    jsonEncode(extraFlags(flags, 'kflags')) ==
        jsonEncode(['-DNAME=two words', '-DOTHER=value']),
    'Repeated kflags changed order or quoting',
  );
  check(
    jsonEncode(extraFlags(flags, 'ldflags')) ==
        jsonEncode(['-Lwith spaces', '-lfoo']),
    'Link flags changed boundaries',
  );
  check(
    jsonEncode(
          splitFlags(
            r'''one '' "" 'two words' escaped\ space '$HOME' '$(false)' *.a "back\slash"''',
            '-kflags',
          ),
        ) ==
        jsonEncode([
          'one',
          '',
          '',
          'two words',
          'escaped space',
          r'$HOME',
          r'$(false)',
          '*.a',
          r'back\slash',
        ]),
    'Shell-like splitting expanded or lost arguments',
  );
  for (final old in [
    '--target',
    '--out',
    '--project',
    '--runtime-mode',
    '-bin',
    '-project',
    '-out',
    '-runtime-mode',
  ]) {
    rejects([
      old,
    ], old.startsWith('--') ? 'single-dash' : 'Unknown build option');
  }
  rejects(['-buildmode', 'c-shared'], 'c-shared');
  rejects(['-buildmode', 'c-archive', '-ldflags', ''], '-ldflags requires');
  rejects(['-target', 'ios-arm64'], '-buildmode exe supports only');
  rejects(['-kflags', '-o /tmp/wrong.dill'], 'managed');
  rejects(['-kflags', '--target-os=android'], 'managed');
  rejects(['-kflags', '--support-mirrors'], 'managed');
  rejects(['-kflags', '--enable-asserts'], 'managed');
  rejects(['-kflags', '--embed-sources'], 'managed');
  rejects(['-kflags', '--invocation-modes=run'], 'managed');
  rejects(['-kflags', '-Ddart.vm.product=false'], 'managed');
  rejects(['-kflags', '-- other.dart'], 'entry file');
  rejects(['-sflags', '--snapshot-kind=core'], 'managed');
  rejects(['-sflags', '--no-precompilation'], 'managed');
  rejects(['-sflags', '--assembly=x.S'], 'managed');
  rejects(['-sflags', '--optimization_counter_threshold=50'], 'managed');
  rejects(['-sflags', '--loading_unit_manifest=units.json'], 'managed');
  rejects(['-sflags', '--no-dwarf-stack-traces'], 'managed');
  rejects(['-ldflags', '-o /tmp/wrong'], 'managed');
  rejects(['-ldflags', '-Wl,--output=/tmp/wrong'], 'managed');
  rejects(['-ldflags', '-Xlinker -arch -Xlinker x86_64'], 'managed');
  rejects(['-ldflags', '@uninspected-response.txt'], 'managed');
  rejects(['-kflags', '"unclosed'], 'unclosed quote');
  rejects(['-kflags', 'incomplete\\'], 'incomplete escape');
  rejects(['-kflags', '-DKEY=\u0000'], 'NUL');

  final sandbox = p.join(out, 'build.sb');
  File(sandbox).writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');
  final records = <Map<String, dynamic>>[];

  Future<String> run(
    List<String> args, {
    required String cwd,
    int code = 0,
    String? contains,
  }) async {
    final process = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox, ...args],
      workingDirectory: cwd,
      environment: {'PWD': cwd},
    );
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final exitCode = await process.exitCode.timeout(
      const Duration(minutes: 3),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final output = '${await stdoutFuture}${await stderrFuture}';
    final log = '${records.length.toString().padLeft(3, '0')}.log';
    File(p.join(out, log)).writeAsStringSync(output);
    final passed =
        exitCode == code && (contains == null || output.contains(contains));
    records.add({
      'command': args,
      'cwd': cwd,
      'passed': passed,
      'exit_code': exitCode,
      'log': log,
    });
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'checks': records,
    });
    if (!passed) fail('Build CLI check failed: $args\n$output');
    return output;
  }

  final project = Directory(p.join(out, 'project with spaces'))..createSync();
  Directory(p.join(project.path, 'bin')).createSync();
  saveJson(p.join(project.path, 'pubspec.yaml'), {
    'name': 'build_cli',
    'environment': {'sdk': '^3.14.0'},
    'executables': {'hello': 'hello'},
    'dart_mobile': {
      'libraries': [
        {
          'library': 'bin/hello.dart',
          'exports': {
            'answer': {'function': 'answer'},
          },
        },
      ],
    },
  });
  saveJson(p.join(project.path, 'package_config.json'), {
    'configVersion': 2,
    'packages': [
      {
        'name': 'build_cli',
        'rootUri': './',
        'packageUri': 'lib/',
        'languageVersion': '3.14',
      },
    ],
  });
  // Locked CFE conditional imports recognize dart.library.*, not dart.vm.*.
  // Verify library availability and product definitions separately.
  File(p.join(project.path, 'bin/env_default.dart'))
      .writeAsStringSync('typedef Value = String;\n');
  File(p.join(project.path, 'bin/env_product.dart'))
      .writeAsStringSync('typedef Value = int;\n');
  File(p.join(project.path, 'bin/hello.dart')).writeAsStringSync(r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'env_default.dart' if (dart.library.io) 'env_product.dart' as env;
env.Value answer(env.Value value) => value;
Future<void> main(List<String> args) async {
  print(const String.fromEnvironment('NAME', defaultValue: 'default'));
  print(const String.fromEnvironment('OTHER'));
  print('PRODUCT=${const bool.fromEnvironment('dart.vm.product')}');
  print('CWD=${Directory.current.path}');
  print('PWD=${Platform.environment['PWD']}');
  var assertions = false;
  assert(assertions = true);
  if (assertions) throw StateError('Assertions must be disabled');
  await Future<void>.delayed(const Duration(milliseconds: 1));
  if (args.contains('--fail')) throw StateError('BUILD_EXPECTED_ERROR');
  Timer(const Duration(milliseconds: 5), () {
    print('LAST_TIMER ARGS=${jsonEncode(args)}');
    exitCode = args.isEmpty ? 0 : 23;
  });
}
''');
  final originalCwd = Directory.current.path,
      originalPwd = Platform.environment['PWD'];
  final defaultOutput = await run(
    [dm, 'run', 'build'],
    cwd: project.path,
    contains: 'Build mode: exe',
  );
  for (final value in [
    'Runtime mode: release',
    'Target: macos-arm64',
    'Obfuscate: true',
    'kflags: []',
    'sflags: []',
    'ldflags: []',
    'Verbose: false',
  ]) {
    if (!defaultOutput.contains(value))
      fail('Missing effective/default configuration: $value');
  }
  final defaultDebug = RegExp(
    r'^  Dart debug info: (.+)$',
    multiLine: true,
  ).firstMatch(defaultOutput)?[1];
  if (defaultDebug == null ||
      !p.equals(
        p.normalize(defaultDebug),
        p.join(project.path, 'build/symbols/dart'),
      ))
    fail('Wrong effective default Dart debug path: $defaultDebug');
  if (defaultOutput.contains('[Kernel frontend'))
    fail('Detailed logs leaked without -v');
  final defaultManifest = readJson(
    p.join(project.path, 'build/hello.manifest.json'),
  );
  if (!p.equals(
    p.normalize(defaultManifest['build_options']['output'] as String),
    p.join(project.path, 'build'),
  ))
    fail('Default output is not cwd/build');
  final defaultRun = await run(
    [p.join(project.path, 'build/hello')],
    cwd: out,
    contains: 'LAST_TIMER ARGS=[]',
  );
  if (!defaultRun.contains('PRODUCT=true'))
    fail('Release runtime has wrong product environment');
  final appArgs = ['', 'two words', '"quoted"', '\\path', 'line\nbreak', '中文'];
  await run(
    [p.join(project.path, 'build/hello'), ...appArgs],
    cwd: out,
    code: 23,
    contains: 'LAST_TIMER ARGS=${jsonEncode(appArgs)}',
  );
  final defaultStack = await run(
    [p.join(project.path, 'build/hello'), '--fail'],
    cwd: out,
    code: 255,
    contains: 'BUILD_EXPECTED_ERROR',
  );
  if (!defaultStack.contains('isolate_instructions:'))
    fail('Default Release must emit a DWARF stack');
  final defaultSymbols = DartSymbolBundle.fromFile(
    p.join(project.path, 'build/symbols/dart/hello-macos-arm64-release.dmsym'),
  );
  if (defaultSymbols.obfuscationBytes == null)
    fail('Default Release is missing its obfuscation map');
  if (defaultManifest['obfuscate'] != true)
    fail('Release default did not enable obfuscation');
  final relativeProject = p.relative(project.path, from: out);
  final verboseOutput = await run(
    [
      dm,
      'run',
      'build',
      '-C',
      relativeProject,
      '-o',
      'explicit output',
      '-v',
      '-no-obfuscate',
      '-kflags',
      '-DNAME="value with spaces"',
      '-kflags',
      r"-DOTHER='$(touch forbidden)'",
      '-sflags',
      '--print_snapshot_sizes',
      '-sflags=--deterministic',
      '-ldflags',
      '-Wl,-map,"link map.txt"',
    ],
    cwd: out,
    contains: 'Total(CodeSize)',
  );
  for (final marker in [
    '[Kernel frontend',
    '"kflags":["-DNAME=value with spaces"',
    '[AOT backend',
    '"sflags":["--print_snapshot_sizes","--deterministic"]',
    '[link] ldflags = ["-Wl,-map,link map.txt"]',
    'elapsed=',
  ]) {
    if (!verboseOutput.contains(marker))
      fail('Verbose stage missing actual arguments: $marker');
  }
  final verboseDir = p.join(out, 'explicit output');
  if (!File(p.join(out, 'link map.txt')).existsSync())
    fail('Link driver did not receive -ldflags in caller cwd');
  final built = await run(
    [p.join(verboseDir, 'hello')],
    cwd: out,
    contains: 'value with spaces',
  );
  if (!built.contains(r'$(touch forbidden)') ||
      File(p.join(out, 'forbidden')).existsSync())
    fail('Flags were expanded by a shell');
  if (!built.contains('CWD=$out') || !built.contains('PWD=$out'))
    fail('-C changed the calling directory/PWD');
  final manifest = readJson(p.join(verboseDir, 'hello.manifest.json'));
  if (manifest['obfuscate'] != false ||
      manifest['dart_stack_traces'] != 'symbolic')
    fail('Explicit -no-obfuscate did not override Release default');
  final symbolicStack = await run(
    [p.join(verboseDir, 'hello'), '--fail'],
    cwd: out,
    code: 255,
    contains: 'BUILD_EXPECTED_ERROR',
  );
  if (!symbolicStack.contains('main (') ||
      symbolicStack.contains('isolate_instructions:'))
    fail('Expected symbolic stack with -no-obfuscate');
  final linkCommand = (manifest['commands'] as List).cast<List>().singleWhere(
    (args) => args.contains('-Wl,-map,link map.txt'),
  );
  if (!p.basename(linkCommand.first as String).contains('clang'))
    fail('ldflags did not reach platform compiler driver');
  for (final phase in ['hello-signatures.log.json', 'hello-kernel.log.json']) {
    final argv =
        readJson(p.join(verboseDir, 'logs', phase))['arguments'] as List;
    if (!argv.contains('-DNAME=value with spaces') ||
        !argv.contains(r'-DOTHER=$(touch forbidden)'))
      fail('kflags missing from frontend phase $phase');
  }
  final aot = readJson(p.join(verboseDir, 'logs/hello-aot.json'));
  if (!(aot['arguments'] as List).contains('--print_snapshot_sizes'))
    fail('sflags missing from backend');
  await run(
    [
      dm,
      'run',
      'build',
      '-C',
      relativeProject,
      '-buildmode',
      'c-archive',
      '-o',
      'archive',
    ],
    cwd: out,
    contains: 'Build mode: c-archive',
  );
  if (!File(p.join(out, 'archive/libbuild_cli.a')).existsSync())
    fail('Missing combined archive');
  final archiveBinding =
      (readJson(p.join(out, 'archive/bindings.json'))['bindings'] as List)
          .single;
  if (archiveBinding['parameters'][0]['type'] != 'int' ||
      archiveBinding['returns'] != 'int')
    fail('Release signature probe used the wrong environment');
  await run([
    dm,
    'run',
    'build',
    '-C',
    relativeProject,
    '-mode',
    'profile',
    '-buildmode',
    'c-archive',
    '-o',
    'profile archive',
  ], cwd: out);
  final profileArchiveManifest = readJson(
    p.join(out, 'profile archive/build_cli.manifest.json'),
  );
  if (profileArchiveManifest['obfuscate'] != false ||
      profileArchiveManifest['dart_stack_traces'] != 'symbolic')
    fail('Profile default enabled obfuscation or DWARF stacks');
  final profileBinding =
      (readJson(p.join(out, 'profile archive/bindings.json'))['bindings']
              as List)
          .single;
  if (profileBinding['parameters'][0]['type'] != 'int' ||
      profileBinding['returns'] != 'int')
    fail('Profile signature probe used the wrong library environment');
  for (final (folder, product) in [
    ('archive', true),
    ('profile archive', false),
  ]) {
    for (final phase in [
      'build_cli-signatures.log.json',
      'build_cli-kernel.log.json',
    ]) {
      final args =
          readJson(p.join(out, folder, 'logs', phase))['arguments'] as List;
      if (!args.contains('-Ddart.vm.product=$product'))
        fail('Product environment missing from $folder/$phase');
    }
  }
  final profileDir = p.join(out, 'profile exe');
  await run([
    dm,
    'run',
    'build',
    '-C',
    relativeProject,
    '-mode',
    'profile',
    '-o',
    profileDir,
    '-obfuscate',
    '-debug-info',
    p.join(profileDir, 'symbols'),
  ], cwd: out);
  final profileRun = await run(
    [p.join(profileDir, 'hello')],
    cwd: out,
    contains: 'LAST_TIMER ARGS=[]',
  );
  if (!profileRun.contains('PRODUCT=false'))
    fail('Profile runtime has wrong product environment');
  final dwarfStack = await run(
    [p.join(profileDir, 'hello'), '--fail'],
    cwd: out,
    code: 255,
    contains: 'BUILD_EXPECTED_ERROR',
  );
  if (!dwarfStack.contains('isolate_instructions:') ||
      !dwarfStack.contains('_kDartSnapshotText+0x'))
    fail('Missing symbolizable DWARF stack');
  final profileManifest = readJson(p.join(profileDir, 'hello.manifest.json'));
  if (profileManifest['dart_stack_traces'] != 'dwarf' ||
      defaultManifest['dart_stack_traces'] != 'dwarf')
    fail('Wrong Dart stack trace metadata');
  final bundle = DartSymbolBundle.fromFile(
    p.join(profileDir, 'symbols/hello-macos-arm64-profile.dmsym'),
  );
  if (bundle.obfuscationBytes == null) fail('Missing Dart obfuscation map');
  final symbols = File(p.join(out, 'profile-lookup.dwarf'))
    ..writeAsBytesSync(bundle.dwarfBytes);
  // Resolve real PCs against this exact Dart DWARF, not just file existence.
  final dwarfInfo = await run([
    '/usr/bin/xcrun',
    'dwarfdump',
    '--debug-info',
    symbols.path,
  ], cwd: out);
  final base = RegExp(r'DW_AT_low_pc\s+\(0x([0-9a-fA-F]+)\)')
      .firstMatch(dwarfInfo);
  if (base == null) fail('Missing Dart DWARF text base');
  final start = int.parse(base[1]!, radix: 16);
  final offsets = RegExp(r'_kDartSnapshotText\+0x([0-9a-fA-F]+)')
      .allMatches(dwarfStack)
      .take(5);
  final decoded = StringBuffer();
  for (final offset in offsets) {
    final pc = start + int.parse(offset[1]!, radix: 16);
    decoded.writeln(
      await run([
        '/usr/bin/xcrun',
        'dwarfdump',
        '--lookup=0x${pc.toRadixString(16)}',
        symbols.path,
      ], cwd: out),
    );
  }
  if (!decoded.toString().contains('hello.dart'))
    fail('Dart DWARF did not resolve the business source frame');
  File(p.join(out, 'decoded-dart-stack.txt'))
      .writeAsStringSync(decoded.toString());
  for (final invalid in [
    ['-C', relativeProject, '-buildmode', 'c-archive', '-ldflags', '-lfoo'],
    ['-C', 'missing project'],
    ['-C', '.', '-o', 'wrong-output'],
    ['-C', relativeProject, '-sflags', '--assembly=wrong.S'],
    ['-C', relativeProject, '-kflags', '--platform=wrong.dill'],
  ]) {
    await run([dm, 'run', 'build', ...invalid], cwd: out, code: 1);
  }
  if (Directory(p.join(out, 'wrong-output')).existsSync())
    fail('Invalid project created output');
  if (Directory.current.path != originalCwd ||
      Platform.environment['PWD'] != originalPwd)
    fail('Test changed its own cwd/PWD');
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'parser_checks': parserChecks,
    'checks': records,
  });
  print(
    'DM_BUILD_CLI_PASS $parserChecks parser checks, ${records.length} commands',
  );
}
