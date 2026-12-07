// Official dartdev run/analyze/global options, with no SDK helper execution.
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
            ..addOption('out', mandatory: true)
            ..addOption(
              'group',
              defaultsTo: 'all',
              allowed: ['all', 'run', 'analyze', 'globals'],
            ))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new build/ test directory');
  Directory(out).createSync(recursive: true);
  final checks = <Map<String, dynamic>>[];
  final home = Directory(p.join(out, 'home'))..createSync();
  final project = Directory(p.join(out, 'project with spaces'))..createSync();
  final dependency = Directory(p.join(out, 'dependency'))..createSync();
  final sandbox = File(p.join(out, 'linked-tools.sb'))
    ..writeAsStringSync(r'''(version 1)
(allow default)
(deny network-outbound (remote ip "*:443"))
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');

  Future<ProcessResult> run(
    List<String> argv, {
    int code = 0,
    String? contains,
    String? cwd,
    bool telemetry = false,
    bool sandboxed = true,
    Map<String, String> environment = const {},
  }) async {
    final process = await Process.start(
      sandboxed ? '/usr/bin/sandbox-exec' : dm,
      [
        if (sandboxed) ...['-f', sandbox.path, dm],
        'dart',
        ...argv,
      ],
      workingDirectory: cwd ?? project.path,
      environment: {
        'HOME': home.path,
        'DART_DATA_HOME': p.join(out, 'data'),
        'PUB_CACHE': p.join(out, 'pub-cache'),
        'TMPDIR': p.join(buildRoot, 'tmp/'),
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        'DASH__SUPPRESS_ANALYTICS': telemetry ? 'false' : 'true',
        ...environment,
      },
      includeParentEnvironment: false,
    );
    final outputFuture = process.stdout.transform(utf8.decoder).join();
    final errorsFuture = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final status = await process.exitCode.timeout(
      const Duration(minutes: 3),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final result = ProcessResult(
      process.pid,
      status,
      await outputFuture.timeout(const Duration(seconds: 10)),
      await errorsFuture.timeout(const Duration(seconds: 10)),
    );
    final output = '${result.stdout}${result.stderr}';
    final passed =
        result.exitCode == code &&
        (contains == null || output.contains(contains));
    final log = '${checks.length.toString().padLeft(3, '0')}.log';
    File(p.join(out, log)).writeAsStringSync(output);
    checks.add({
      'args': argv,
      'sandboxed': sandboxed,
      'exit_code': result.exitCode,
      'expected': code,
      'passed': passed,
      'log': log,
    });
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': hashFile(dm),
      'checks': checks,
    });
    if (!passed)
      fail(
        'run/analyze/global check failed: $argv (${result.exitCode}, expected $code)\n$output',
      );
    return result;
  }

  void write(String root, String name, String content) {
    final file = File(p.join(root, name));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
  }

  write(
    project.path,
    'pubspec.yaml',
    'name: run_fixture\nenvironment:\n  sdk: ^3.14.0\ndependencies:\n  dep_fixture:\n    path: "${dependency.path}"\n',
  );
  write(
    dependency.path,
    'pubspec.yaml',
    'name: dep_fixture\nenvironment:\n  sdk: ^3.14.0\nexecutables:\n  dep_fixture: dep_fixture\n',
  );
  const source = r'''import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  var asserts = false; assert(() { asserts = true; return true; }());
  await Future<void>.delayed(const Duration(milliseconds: 1));
  print(jsonEncode({'args': args, 'define': const String.fromEnvironment('DM_VALUE'),
    'asserts': asserts, 'cwd': Directory.current.path, 'script': Platform.script.toString(),
    'suppress': Platform.environment['DASH__SUPPRESS_ANALYTICS']}));
  if (args.contains('exit17')) exitCode = 17;
}
''';
  write(project.path, 'bin/run_fixture.dart', source);
  write(project.path, 'bin/other.dart', source);
  write(dependency.path, 'bin/dep_fixture.dart', source);
  write(dependency.path, 'bin/other.dart', source);
  final group = args['group'];
  if (group == 'all' || group == 'run') {
    await run(['pub', 'get', '--offline']);
    for (final argv in [
      <String>[],
      ['run_fixture'],
      [':other'],
      ['run_fixture:other'],
      ['dep_fixture'],
      ['dep_fixture:other'],
      ['bin/other.dart'],
      [File(p.join(project.path, 'bin/other.dart')).uri.toString()],
    ]) {
      await run(['run', ...argv], contains: '"asserts":false');
    }
    const appArgs = [
      'space value',
      '',
      '中文',
      '--help',
      r'$(false)',
      'line\nbreak',
    ];
    final result = await run(['run', 'dep_fixture:other', ...appArgs]);
    if (!(result.stdout as String).contains(jsonEncode(appArgs)))
      fail('Application arguments changed');
    await run(['run', 'dep_fixture:other', 'exit17'], code: 17);
    // R13: the locked native driver forwards bare --define/--packages to
    // the JIT, which rejects them; do not normalize into extra SDK behavior.
    await run(
      ['run', '--define', 'DM_VALUE=separate value', 'bin/other.dart'],
      code: 255,
      contains: 'Unrecognized flags: define',
    );
    await run([
      '-DDM_VALUE=global',
      'run',
      '--define=DM_VALUE=local',
      'bin/other.dart',
    ], contains: '"define":"local"');
    await run([
      'run',
      '--enable-asserts',
      'bin/other.dart',
    ], contains: '"asserts":true');
    await run([
      '--enable-asserts',
      'run',
      '--no-enable-asserts',
      'bin/other.dart',
    ], contains: '"asserts":true');
    await run(
      [
        'run',
        '--packages',
        p.join(project.path, '.dart_tool/package_config.json'),
        'bin/other.dart',
      ],
      code: 255,
      contains: 'Unrecognized flags: packages',
    );
    await run([
      'run',
      '--eval',
      "void main(List<String> args) { print('EVAL: \$args'); }",
      '中文',
    ], contains: 'EVAL: [中文]');
    await run([
      '--suppress-analytics',
      'run',
      'bin/other.dart',
    ], contains: '"suppress":"true"');
    await run(['run', 'does_not_exist'], code: 255, contains: 'Could not find');
    await run(
      ['run', '--resident-compiler-info-file=missing'],
      code: 255,
      contains: '--resident',
    );
    await run(
      ['run', '--quiet', 'bin/other.dart'],
      code: 255,
      contains: '--resident',
    );
    await run(
      ['run', '--dm-invalid'],
      code: 64,
      contains: 'Could not find an option',
    );
    await run([
      'run',
      '--observe=0',
      '--no-pause-isolates-on-exit',
      '--no-dds',
      'bin/other.dart',
    ], contains: 'The Dart VM service is listening on');
    await run(['run', '--help'], contains: '<local-pkg>');
    await run(['help', 'run'], contains: 'enable-asserts');
    await run(['help', '-v', 'run'], contains: '--resident');
    await run(['help', 'compile', 'exe'], contains: '--output');

    await run([
      '--dm-invalid-global',
      'analyze',
      '--help',
    ], contains: 'Usage: dart analyze');
    await run(['--enable-experiment=dm-invalid-experiment', 'info'], code: 254);
    await run([
      'run',
      'dep_fixture@{path: "${dependency.path}"}',
      'remote-argv',
    ], contains: 'remote-argv');

    await run(
      ['--suppress-analytics', 'bin/other.dart'],
      code: 255,
      contains: 'Unrecognized flags: suppress_analytics',
    );

    write(
      project.path,
      'ffi.dart',
      "import 'dart:ffi'; import 'dart:io'; void main() { final nativePid = DynamicLibrary.process().lookupFunction<Int32 Function(), int Function()>('getpid')(); if (nativePid != pid) throw StateError('FFI PID mismatch'); print('FFI_OK'); }",
    );
    await run(['run', 'ffi.dart'], contains: 'FFI_OK');
    final hooked = p.join(out, 'link-only hook');
    write(
      hooked,
      'pubspec.yaml',
      'name: link_hook_fixture\nenvironment:\n  sdk: ^3.14.0\n',
    );
    write(
      hooked,
      'bin/link_hook_fixture.dart',
      "void main() { print('must not run'); }",
    );
    write(
      hooked,
      'hook/link.dart',
      "import 'dart:io'; void main() { File('HOOK_RAN').writeAsStringSync('bad'); }",
    );
    await run(['pub', 'get', '--offline'], cwd: hooked);
    await run(['run'], cwd: hooked, contains: 'must not run');
    if (File(p.join(hooked, 'HOOK_RAN')).existsSync())
      fail('Link-only hook must not execute in JIT');

    final customConfig = File(
      p.join(project.path, 'custom_package_config.json'),
    );
    final originalConfig = File(
      p.join(project.path, '.dart_tool/package_config.json'),
    );
    final customPackages =
        jsonDecode(originalConfig.readAsStringSync()) as Map<String, dynamic>;
    for (final entry in customPackages['packages'] as List) {
      entry['rootUri'] = originalConfig.uri
          .resolve(entry['rootUri'] as String)
          .toString();
    }
    customConfig.writeAsStringSync(jsonEncode(customPackages));
    write(
      project.path,
      'packages_probe.dart',
      "import 'dart:isolate'; import 'dart:io'; Future<void> main() async { print('PACKAGES: \${await Isolate.packageConfig}'); print('ROOT: \${Platform.environment['DART_ROOT']}'); }",
    );
    final customRun = await run([
      '--packages=${customConfig.path}',
      'run',
      'packages_probe.dart',
    ], contains: 'custom_package_config.json');
    if (!(customRun.stdout as String).contains(
      'ROOT: ${p.dirname(p.dirname(dm))}',
    ))
      fail('SDK environment root was not propagated');

    // The ordinary upstream package executable cache is reused and invalidated.
    final cached = File(
      p.join(
        project.path,
        '.dart_tool/dartdev/bin/dep_fixture/bin/other.dart.snapshot',
      ),
    );
    if (!cached.existsSync())
      fail('Official executable snapshot cache missing');
    // Simulate a cache created by a different host with the same Dart version.
    final cacheMetadata = File('${cached.path}.json');
    final metadata =
        jsonDecode(cacheMetadata.readAsStringSync()) as Map<String, dynamic>;
    // R01 changed frontend policy: the old forced-Product cache must not
    // survive even though the Dart version and source inputs are unchanged.
    metadata['embeddedHost'] = 'dm-product-jit-v1';
    cacheMetadata.writeAsStringSync(jsonEncode(metadata));
    cached.writeAsStringSync('old forced-Product kernel must not be loaded');
    await run(['run', 'dep_fixture:other'], contains: '"args":[]');
    metadata.remove('embeddedHost');
    cacheMetadata.writeAsStringSync(jsonEncode(metadata));
    cached.writeAsStringSync('foreign host kernel must not be loaded');
    await run(['run', 'dep_fixture:other'], contains: '"args":[]');
    metadata['embeddedHost'] = 'dm-linked-jit-v2';
    cacheMetadata.writeAsStringSync(jsonEncode(metadata));
    cached.writeAsStringSync('old linked JIT cache must not be loaded');
    await run(['run', 'dep_fixture:other'], contains: '"args":[]');
    final stamp = cached.lastModifiedSync();
    await run(['run', 'dep_fixture:other']);
    if (cached.lastModifiedSync() != stamp)
      fail('Fresh snapshot was recompiled');
    write(
      dependency.path,
      'bin/other.dart',
      source.replaceFirst("'args': args", "'updated': true, 'args': args"),
    );
    await run(['run', 'dep_fixture:other'], contains: '"updated":true');

    final info = p.join(out, 'resident-info');
    try {
      await run([
        'run',
        '--resident',
        '--resident-compiler-info-file=$info',
        '-DDM_VALUE=resident',
        '--enable-asserts',
        'bin/other.dart',
      ], contains: '"define":"resident"');
      final identity = File(info).readAsStringSync();
      await run([
        'run',
        '--resident',
        '--resident-compiler-info-file=$info',
        'bin/other.dart',
      ], contains: '"asserts":false');
      if (File(info).readAsStringSync() != identity)
        fail('Resident compiler was not reused');
      write(
        project.path,
        'bin/other.dart',
        source.replaceFirst("'args': args", "'changed': true, 'args': args"),
      );
      await run([
        'run',
        '-r',
        '--resident-compiler-info-file=$info',
        'bin/other.dart',
      ], contains: '"changed":true');
    } finally {
      await run([
        'compilation-server',
        'shutdown',
        '--resident-compiler-info-file=$info',
      ]);
    }
  }
  if (group == 'all' || group == 'analyze') {
    final clean = p.join(out, 'analysis clean');
    write(
      clean,
      'pubspec.yaml',
      'name: analyze_fixture\nenvironment:\n  sdk: ^3.14.0\n',
    );
    write(clean, 'main.dart', 'void main() {}\n');
    await run(['pub', 'get', '--offline'], cwd: clean);
    await run(['analyze'], cwd: clean, contains: 'No issues found!');
    final emptyJson = await run(['analyze', '--format=json'], cwd: clean);
    if ((jsonDecode(emptyJson.stdout as String)['diagnostics'] as List)
        .isNotEmpty)
      fail('Unexpected clean diagnostic');
    write(clean, 'main.dart', "int value = 'wrong';\n");
    await run(['analyze'], cwd: clean, code: 3, contains: 'invalid_assignment');
    await run(
      ['analyze', '--format=machine'],
      cwd: clean,
      code: 3,
      contains: 'ERROR|COMPILE_TIME_ERROR|INVALID_ASSIGNMENT|',
    );
    final errorsJson = await run(
      ['analyze', '--format=json', '--memory'],
      sandboxed: false,
      cwd: clean,
      code: 3,
    );
    final diagnostics =
        jsonDecode(errorsJson.stdout as String)['diagnostics'] as List;
    if (diagnostics.single['code'] != 'invalid_assignment' ||
        diagnostics.single['location']['range']['start']['line'] != 1)
      fail('Invalid LSP JSON diagnostic');
    await run(
      ['analyze', '--no-use-aot-snapshot', 'main.dart'],
      cwd: clean,
      code: 3,
      contains: 'invalid_assignment',
    );
    write(clean, 'main.dart', 'void main() { int unused = 1; }\n');
    await run(
      ['analyze'],
      cwd: clean,
      code: 2,
      contains: 'unused_local_variable',
    );
    await run(
      ['analyze', '--no-fatal-warnings'],
      cwd: clean,
      contains: 'unused_local_variable',
    );
    write(clean, 'main.dart', 'void main() { print(1); }\n');
    write(
      clean,
      'analysis_options.yaml',
      'linter:\n  rules:\n    - avoid_print\n',
    );
    await run(
      ['analyze', '--fatal-infos'],
      cwd: clean,
      code: 1,
      contains: 'avoid_print',
    );
    await run(['analyze'], cwd: clean, contains: 'avoid_print');
    await run(
      ['analyze', 'missing'],
      cwd: clean,
      code: 64,
      contains: "doesn't exist",
    );
    await run(['analyze', '--format=invalid'], cwd: clean, code: 64);
    await run(
      [
        '--diagnostics',
        '--enable-experiment=const-functions',
        'analyze',
        '--format=machine',
      ],
      cwd: clean,
      contains: 'AVOID_PRINT',
    );
    await run(['analyze', '--verbose', '--help'], contains: '--format');
    await run(
      ['--diagnostics', 'analyze', '--format=machine', '--fatal-infos'],
      cwd: clean,
      code: 1,
      contains: 'AVOID_PRINT',
    );
  }
  if (group == 'all' || group == 'globals') {
    // The official analytics config lives under an isolated HOME (not DART_DATA_HOME).
    await run(
      ['--disable-analytics'],
      telemetry: true,
      contains: 'Analytics reporting disabled',
    );
    final config = File(
      p.join(home.path, '.dart-tool/dart-flutter-telemetry.config'),
    );
    if (!config.existsSync() ||
        !RegExp(
          r'^reporting=0$',
          multiLine: true,
        ).hasMatch(config.readAsStringSync()))
      fail('Telemetry opt-out was not persisted');
    await run(['--enable-analytics'], telemetry: true, contains: 'analytics');
    if (!RegExp(
      r'^reporting=1$',
      multiLine: true,
    ).hasMatch(config.readAsStringSync()))
      fail('Telemetry opt-in was not persisted');
    await run(['--disable-analytics'], telemetry: true);
    final before = config.readAsStringSync();
    await run(['--suppress-analytics', '--help'], contains: 'Usage: dart');
    if (config.readAsStringSync() != before)
      fail('One-run suppression changed persistent settings');
    await run(
      ['--suppress-analytics', '--enable-analytics'],
      telemetry: true,
      code: 254,
      contains: 'cannot be used',
    );
    await run(['--no-analytics', '--help'], contains: 'deprecated');
    await run(['--enable-analytics'], telemetry: true);
    await run(
      ['--disable-telemetry'],
      telemetry: true,
      contains: 'Analytics reporting disabled',
    );
    if (!RegExp(
      r'^reporting=0$',
      multiLine: true,
    ).hasMatch(config.readAsStringSync()))
      fail('Legacy telemetry opt-out was not persisted');
    await run(['--version'], contains: 'Dart SDK version: 3.14.2');
    await run(['--help'], contains: '--enable-analytics');
  }
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'group': group,
    'dm_sha256': hashFile(dm),
    'checks': checks,
  });
  print('DM_RUN_ANALYZE_GLOBALS_PASS ${checks.length} checks');
}
