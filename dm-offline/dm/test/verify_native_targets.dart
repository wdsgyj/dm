// R12: distinguish linked snapshot backends from exact-ABI executable runtimes.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:dart2native/sdk.dart' as sdk;
import 'package:dart2native/generate.dart' show Kind;
import 'package:dartdev/dartdev.dart';
import 'package:dartdev/src/commands/compile.dart';
import 'package:dartdev/src/target.dart';
import 'package:dartdev/src/vm_interop_handler.dart';
import 'package:dm/src/original_targets.dart';
import 'package:dm/src/resources.dart';
import 'package:dm/src/util.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

Future<void> main(List<String> arguments) async {
  if (arguments.firstOrNull == '--upstream') {
    final argv = arguments.skip(1).toList();
    sdk.embeddedSdk = sdk.Sdk.forDirectory(Platform.environment['R12_SDK']!);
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
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new directory in build/');
  }
  Directory(out).createSync(recursive: true);
  final checks = <Map<String, Object?>>[];

  void save(bool complete) => saveJson(p.join(out, 'verification.json'), {
    'complete': complete,
    'dm_sha256': hashFile(dm),
    'baseline':
        'Locked upstream target resolver and DartdevRunner/parser; '
        'actual linked backends and target file headers; no independent upstream SDK',
    'sandbox': 'network and independent SDK helpers denied',
    'checks': checks,
  });

  void check(String name, bool passed, [Object? evidence]) {
    checks.add({'name': name, 'passed': passed, 'evidence': evidence});
    save(false);
    if (!passed) fail('R12 check failed: $name\n$evidence');
  }

  void write(String relative, String contents) {
    final file = File(p.join(out, relative))
      ..parent.createSync(recursive: true);
    file.writeAsStringSync(contents);
  }

  final environment = {
    'HOME': p.join(out, 'home'),
    'PUB_CACHE': p.join(out, 'pub-cache'),
    'DART_DATA_HOME': p.join(out, 'data'),
    'TMPDIR': p.join(out, 'tmp/'),
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_VM_OPTIONS': '',
    'R12_SDK': p.dirname(p.dirname(dm)),
  };
  Directory(environment['HOME']!).createSync();
  Directory(environment['TMPDIR']!).createSync();
  write('offline.sb', r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');

  Future<ProcessResult> run(
    List<String> argv, {
    int expected = 0,
    String? cwd,
  }) async {
    final process = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', p.join(out, 'offline.sb'), ...argv],
      workingDirectory: cwd ?? out,
      environment: environment,
    );
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(minutes: 4),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final result = ProcessResult(
      process.pid,
      code,
      await stdoutFuture,
      await stderrFuture,
    );
    final log = '${checks.length}.log';
    write(log, '${result.stdout}${result.stderr}');
    check('process: ${argv.join(' ')}', code == expected, {
      'code': code,
      'expected': expected,
      'log': log,
    });
    return result;
  }

  final resources = Resources.open(executablePath: dm);
  final upstream = CompileNativeCommand(
    commandName: 'aot-snapshot',
    format: Kind.aot,
    help: 'to an AOT snapshot.',
  );
  for (final options in <List<String>>[
    [],
    ['--target-os=macos'],
    ['--target-arch=arm64'],
    ['--target-os=linux'],
    ['--target-arch=x64'],
    ['--target-os=linux', '--target-arch=arm64'],
    ['--target-os=linux', '--target-os=macos'],
  ]) {
    final parsed = upstream.argParser.parse(options);
    final expected = upstream.crossCompilationTarget(parsed) ?? Target.current;
    check(
      'Upstream target defaults/precedence: $options',
      originalCompileTarget(parsed['target-os'], parsed['target-arch']) ==
          expected,
    );
  }
  check(
    'macOS upstream sanitizer range',
    Sanitizer.available().length == 1 &&
        Sanitizer.available().single == Sanitizer.none,
  );

  // Compile one reusable upstream parser probe; importing this test through
  // verify_tools must still resolve the test's own entry point.
  final probe = p.join(out, 'upstream.dill');
  await run([
    dm,
    'gen_kernel',
    '--platform=${resources.path('platform/vm_platform_product.dill')}',
    '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
    '-o',
    probe,
    p.join(projectRoot, 'test/verify_native_targets.dart'),
  ]);
  for (final prefix in <List<String>>[
    ['compile', 'exe'],
    ['compile', 'aot-snapshot'],
    ['build', 'cli'],
    ['install'],
  ]) {
    for (final sanitizer in ['asan', 'msan', 'tsan', 'invalid']) {
      final argv = [...prefix, '--target-sanitizer=$sanitizer'];
      final baseline = await run([
        dm,
        'dartvm',
        probe,
        '--upstream',
        ...argv,
      ], expected: 64);
      final actual = await run([dm, 'dart', ...argv], expected: 64);
      check(
        'Original sanitizer diagnostics: $argv',
        actual.stdout == baseline.stdout && actual.stderr == baseline.stderr,
      );
    }
  }

  write(
    'main.dart',
    "import 'dart:io'; import 'dart:ffi';\n"
        "void main() { print('R12_OS=\${Platform.operatingSystem} PTR=\${sizeOf<IntPtr>()}'); }\n",
  );
  final source = p.join(out, 'main.dart');
  for (final os in ['linux', 'android', 'ios', 'macos']) {
    final snapshot = p.join(out, '$os.aot');
    await run([
      dm,
      'dart',
      'compile',
      'aot-snapshot',
      '--target-os=$os',
      '--target-arch=arm64',
      '--target-sanitizer=none',
      '-o',
      snapshot,
      source,
    ]);
    final header = File(snapshot).readAsBytesSync();
    final machine = ByteData.sublistView(header).getUint16(18, Endian.little);
    check(
      '$os snapshot is ELF64 AArch64',
      header.take(5).join(',') == '127,69,76,70,2' && machine == 183,
    );
  }
  final host = await run([dm, 'dartaotruntime', p.join(out, 'macos.aot')]);
  check(
    'Host AOT snapshot executes',
    '${host.stdout}'.contains('R12_OS=macos PTR=8'),
  );

  // Linux is deliberately not mapped to the available OHOS musl runtime.
  // Both the target failure and parser rejection must preserve existing output.
  write(
    'package/pubspec.yaml',
    'name: r12_fixture\nversion: 1.0.0\nenvironment:\n  sdk: ^3.14.0\n'
        'executables:\n  r12-main: main\n',
  );
  write('package/bin/main.dart', File(source).readAsStringSync());
  final package = p.join(out, 'package');
  await run([dm, 'dart', 'pub', 'get', '--offline'], cwd: package);
  write('existing-bundle/sentinel', 'keep');
  write('existing-output', 'keep');
  for (final osArch in [
    ('linux', 'arm64'),
    ('linux', 'x64'),
    ('linux', 'riscv64'),
    ('macos', 'x64'),
    ('windows', 'arm64'),
    ('ios', 'arm64'),
  ]) {
    final options = ['--target-os=${osArch.$1}', '--target-arch=${osArch.$2}'];
    final executable = await run([
      dm,
      'dart',
      'compile',
      'exe',
      ...options,
      '-o',
      p.join(out, 'existing-output'),
      source,
    ], expected: 128);
    check(
      'Missing target capability is explicit: $options',
      '${executable.stderr}'.contains(
        osArch.$1 == 'ios'
            ? 'no executable linker'
            : osArch.$1 == 'linux' && osArch.$2 == 'arm64'
            ? 'no matching libdm_runtime.a'
            : 'no linked Release gen_snapshot',
      ),
    );
    await run(
      [
        dm,
        'dart',
        'build',
        'cli',
        ...options,
        '-o',
        p.join(out, 'existing-bundle'),
      ],
      cwd: package,
      expected: 128,
    );
    check(
      'Rejected target preserves outputs: $options',
      File(p.join(out, 'existing-output')).readAsStringSync() == 'keep' &&
          File(p.join(out, 'existing-bundle/sentinel')).readAsStringSync() ==
              'keep',
    );
  }
  final executable = p.join(out, 'host-exe');
  await run([
    dm,
    'dart',
    'compile',
    'exe',
    '--target-arch=arm64',
    '--target-os=linux',
    '--target-os=macos',
    '--target-sanitizer=none',
    '-o',
    executable,
    source,
  ]);
  check(
    'Repeated target options use last value',
    '${(await run([executable])).stdout}'.contains('R12_OS=macos PTR=8'),
  );
  for (final os in ['macos', 'android']) {
    final bundle = p.join(out, '$os-bundle');
    await run([
      dm,
      'dart',
      'build',
      'cli',
      '--target-os=$os',
      '--target-arch=arm64',
      '--target-sanitizer=none',
      '-o',
      bundle,
    ], cwd: package);
    final binary = p.join(bundle, 'bundle/bin/main');
    if (os == 'macos') {
      check(
        'Host bundle executes',
        '${(await run([binary])).stdout}'.contains('R12_OS=macos PTR=8'),
      );
    } else {
      final header = File(binary).readAsBytesSync();
      check(
        'Android bundle is ELF64 AArch64',
        header.take(5).join(',') == '127,69,76,70,2' &&
            ByteData.sublistView(header).getUint16(18, Endian.little) == 183,
      );
    }
  }
  await run([dm, 'dart', 'install', package]);
  check(
    'Install uses host runtime and executable',
    '${(await run([p.join(environment['DART_DATA_HOME']!, 'install/bin/r12-main')])).stdout}'
        .contains('R12_OS=macos PTR=8'),
  );

  // Corrupted/missing inventories must not manufacture platform support.
  final inventoryRoot = p.join(out, 'inventory');
  Directory(inventoryRoot).createSync();
  final inventory = readJson(resources.path('sdk.json'));
  final fake = Resources.directory;

  void inventoryCheck(
    String name,
    void Function(Map<String, dynamic>) alter,
    Target target,
    String expected, {
    bool snapshot = false,
  }) {
    final copy = jsonDecode(jsonEncode(inventory)) as Map<String, dynamic>;
    alter(copy);
    saveJson(p.join(inventoryRoot, 'sdk.json'), copy);
    check(
      name,
      originalTargetError(
            fake(inventoryRoot),
            target,
            Sanitizer.none,
            snapshot: snapshot,
          )?.contains(expected) ==
          true,
    );
  }

  inventoryCheck(
    'Missing linked backend is detected',
    (s) =>
        (s['native_commands'] as Map).remove('dm_gen_snapshot_linux_release'),
    Target.linuxArm64,
    'no linked Release gen_snapshot',
    snapshot: true,
  );
  inventoryCheck(
    'Missing Release runtime is detected',
    (s) => (s['runtimes']['macos-arm64'] as Map).remove('release'),
    Target.macOSArm64,
    'no matching libdm_runtime.a',
  );
  inventoryCheck(
    'Missing runtime file is detected',
    (s) {},
    Target.macOSArm64,
    'Missing Release runtime archive',
  );
  check(
    'Snapshot does not need target runtime file',
    originalTargetError(
          Resources.directory(inventoryRoot),
          Target.macOSArm64,
          Sanitizer.none,
          snapshot: true,
        ) ==
        null,
  );
  save(true);
  print('DM_NATIVE_TARGETS_PASS ${checks.length}');
}
