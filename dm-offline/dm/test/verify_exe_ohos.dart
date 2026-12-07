import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

import 'support.dart';

Future<Map<String, dynamic>> verifyOhosExecutables({
  required String dm,
  required String output,
  required String native,
  required String hdc,
  String? device,
}) async {
  Directory(output).createSync(recursive: true);
  final project = p.join(output, 'project');
  Directory(p.join(project, 'bin')).createSync(recursive: true);
  File(p.join(projectRoot, 'test/fixtures/exe/main.dart'))
      .copySync(p.join(project, 'bin/main.dart'));
  File(p.join(project, 'bin/secondary.dart'))
      .writeAsStringSync("void main() => print('SECONDARY_OK');\n");
  saveJson(p.join(project, 'pubspec.yaml'), {
    'name': 'dm_ohos_exe_test',
    'environment': {'sdk': '^3.14.0'},
    'executables': {'app': 'main', 'secondary': 'secondary'},
  });
  final checks = <Map<String, dynamic>>[];
  final runner = Runner(p.join(output, 'logs'));

  Future<String> run(
    List<String> command, {
    String? cwd,
    String? contains,
  }) async {
    final text = await runner.run(
      [
        if (command.first == dm) ...[
          '/usr/bin/env',
          'OHOS_NATIVE_HOME=$native',
        ],
        ...command,
      ],
      '${checks.length}.log',
      cwd: cwd,
    );
    if (contains != null && !text.contains(contains))
      fail('OHOS exe missing $contains: $text');
    checks.add({'command': command, 'passed': true});
    return text;
  }

  final report = <String, dynamic>{
    'complete': false,
    'dm_sha256': hashFile(dm),
    'target': 'ohos-arm64',
    'device': device,
    'device_execution': false,
    'execution_context': device == null ? null : 'hdc-shell',
    'checks': checks,
  };
  final reportPath = p.join(output, 'verification.json');
  saveJson(reportPath, report);
  await run([dm, 'dart', 'pub', 'get', '--offline'], cwd: project);
  final llvm = p.join(native, 'llvm/bin');
  final remote = '/data/local/tmp/dm-ohos-exe-$pid';

  String shellQuote(String value) => "'${value.replaceAll("'", "'\\''")}'";

  Future<String> execute(
    String app,
    List<String> arguments, {
    int expected = 0,
    String? contains,
    String? vmOptions,
  }) async {
    // hdc's own exit status does not propagate the remote process status.
    final command = [
      'env',
      'TMPDIR=$remote',
      if (vmOptions != null) 'DART_VM_OPTIONS=$vmOptions',
      app,
      ...arguments,
    ];
    final script =
        '${command.map(shellQuote).join(' ')}; dm_code=\$?; printf "\\nDM_EXE_EXIT=%s\\n" "\$dm_code"';
    final text = await run([hdc, '-t', device!, 'shell', script]);
    final code = RegExp(
      r'^DM_EXE_EXIT=(\d+)$',
      multiLine: true,
    ).firstMatch(text.replaceAll('\r', ''))?.group(1);
    if (code != '$expected' || (contains != null && !text.contains(contains))) {
      fail('OHOS exe failed: expected $expected/$contains, got $text');
    }
    return text;
  }

  var remoteCreated = false;
  try {
    if (device != null) {
      await run([
        hdc,
        '-t',
        device,
        'shell',
        'uname',
        '-m',
      ], contains: 'aarch64');
      await run([hdc, '-t', device, 'shell', 'mkdir', '-p', remote]);
      remoteCreated = true;
    }
    for (final mode in ['release', 'profile']) {
      final out = p.join(output, mode);
      final log = await run([
        dm, 'run', 'build', '-C', project, '-target', 'ohos-arm64',
        if (mode == 'profile') ...[
          '-buildmode',
          'exe',
        ], // also prove exe is the default
        '-mode', mode, '-o', out, '-v',
        '-ldflags',
        '-Wl,-z,now',
        '-sflags',
        '--deterministic',
        '-kflags',
        '-DVALUE=OHOS_EXE',
        if (mode == 'profile') ...[
          '-obfuscate',
          '-debug-info',
          p.join(out, 'dart-symbols'),
        ],
      ]);
      if (!log.contains('[link] ldflags = ["-Wl,-z,now"]') ||
          !log.contains('sflags') ||
          !log.contains('kflags')) {
        fail('OHOS exe verbose logs lost forwarded flags');
      }
      for (final name in ['app', 'secondary']) {
        final binary = p.join(out, name),
            symbols = p.join(out, 'symbols/native/$name.sym');
        final info = readJson(p.join(out, '$name.manifest.json'));
        if (info['kind'] != 'executable' ||
            info['target'] != 'ohos-arm64' ||
            info['runtime_mode'] != mode ||
            info['sha256'] != hashFile(binary) ||
            info['native_debug_files']['symbols/native/$name.sym'] !=
                hashFile(symbols) ||
            info['gen_snapshot_backend'] != 'dm_gen_snapshot_linux_$mode')
          fail('Invalid OHOS executable manifest');
        final elf = await run([
          p.join(llvm, 'llvm-readelf'),
          '-h',
          '-l',
          '-d',
          '-S',
          binary,
        ]);
        final debug = await run([p.join(llvm, 'llvm-readelf'), '-S', symbols]);
        if (!elf.contains('AArch64') ||
            !elf.contains('ld-musl-aarch64.so.1') ||
            !elf.contains('.gnu_debuglink') ||
            elf.contains('.debug_info') ||
            elf.contains('GLIBC_') ||
            elf.contains('liblog.so') ||
            elf.contains('libc++_shared.so') ||
            !debug.contains('.debug_info'))
          fail('Invalid OHOS executable ABI/symbols');
        if (Directory(p.join(out, 'work')).existsSync())
          fail('OHOS exe left intermediate compilation data');
        if (device == null) continue;
        final app = '$remote/$mode-$name';
        await run([hdc, '-t', device, 'file', 'send', binary, app]);
        await run([hdc, '-t', device, 'shell', 'chmod', '700', app]);
        if (name == 'secondary') {
          await execute(app, [], contains: 'SECONDARY_OK');
          continue;
        }
        for (final item in {
          'normal': 'MAIN_OK:OHOS_EXE',
          'platform': 'OS=linux',
          'timer': 'TIMER',
          'worker': '42',
          'file': 'FILE_OK',
          'watch': 'WATCH_OK',
          'signal': 'SIGNAL_OK',
        }.entries) {
          await execute(app, [item.key], contains: item.value);
        }
        await execute(app, [
          'argv',
          'two words',
          '中文',
        ], contains: '["two words","中文"]');
        await execute(app, ['exit'], expected: 23);
        await execute(app, ['error'], expected: 255, contains: 'EXE_ERROR');
        await execute(
          app,
          ['disable-exit'],
          vmOptions: '--disable-exit',
          contains: 'EXIT_DISABLED',
        );
        await execute(
          app,
          ['context'],
          vmOptions: '--old_gen_heap_size=128',
          contains: 'VM_ARGS=["--old_gen_heap_size=128"]',
        );
        await execute(
          app,
          [],
          vmOptions: '--version',
          contains: 'Dart SDK version: 3.14.2',
        );
      }
    }
    // Run the public API with the same environment as CLI builds, including a
    // custom SDK selected by this maintainer test. BuildRequest has no path override.
    final probe = File(p.join(output, 'build_api.dart'))
      ..writeAsStringSync("""
import 'package:dm/build.dart';
Future<void> main(List<String> args) async {
  final resources = Resources.open(executablePath: args[0]);
  try {
    await build(BuildRequest(inputFile: args[1], outputName: 'api-app',
      outputDirectory: args[2], target: 'ohos-arm64'), behavior: MainBehavior(),
      emitter: ExecutableEmitter(), resources: resources);
  } finally { resources.close(); }
}
""");
    await run([
      dm,
      'dart',
      'run',
      '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}',
      probe.path,
      dm,
      p.join(project, 'bin/main.dart'),
      p.join(output, 'api'),
    ]);
    final apiApp = p.join(output, 'api/api-app');
    if (readJson('$apiApp.manifest.json')['kind'] != 'executable')
      fail('Public API did not emit an OHOS executable');
    if (device != null) {
      await run([hdc, '-t', device, 'file', 'send', apiApp, '$remote/api-app']);
      await run([
        hdc,
        '-t',
        device,
        'shell',
        'chmod',
        '700',
        '$remote/api-app',
      ]);
      await execute('$remote/api-app', ['timer'], contains: 'TIMER');
    }
    report['complete'] = true;
    report['device_execution'] = device != null;
    print(
      'DM_OHOS_EXE_PASS ${checks.length} checks; device_execution=${device != null}',
    );
  } finally {
    if (remoteCreated)
      await run([hdc, '-t', device!, 'shell', 'rm', '-rf', remote]);
    saveJson(reportPath, report);
  }
  return report;
}

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true)
            ..addOption('ohos-sdk', mandatory: true)
            ..addOption('ohos-device')
            ..addOption('hdc'))
          .parse(arguments);
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new output directory under build/');
  await verifyOhosExecutables(
    dm: File(args['dm']).absolute.path,
    output: out,
    native: args['ohos-sdk'],
    hdc: args['hdc'] ?? p.join(p.dirname(args['ohos-sdk']), 'toolchains/hdc'),
    device: args['ohos-device'],
  );
}
