// R07: runner options precede SDK snapshots and reach the VM running the service.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dm/src/tool_wrappers.dart';
import 'package:dm/src/util.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final sdk = p.dirname(p.dirname(dm));
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new directory in build/');
  }
  Directory(out).createSync(recursive: true);
  final work = Directory(p.join(out, '工作 目录'))..createSync();
  final checks = <Map<String, dynamic>>[];
  final hash = hashFile(dm);

  void save(bool complete) => saveJson(p.join(out, 'verification.json'), {
    'complete': complete,
    'dm_sha256': hash,
    'baseline': 'Locked upstream AOT CLI linked in dm, executing a real user AOT snapshot; no independent SDK binary',
    'sandbox': 'network denied and independent SDK helper basenames denied',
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
    'ANALYZER_STATE_LOCATION_OVERRIDE': p.join(out, 'analyzer-state'),
    'TMPDIR': p.join(out, 'tmp/'),
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_VM_OPTIONS': '',
  };
  Directory(environment['HOME']!).createSync();
  Directory(environment['TMPDIR']!).createSync();

  Future<({int code, String stdout, String stderr, int pid})> run(
    String name,
    List<String> argv, {
    int expected = 0,
    String? contains,
    String? input,
    bool rejectLoadingError = false,
  }) async {
    final child = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox.path, ...argv],
      workingDirectory: work.path,
      environment: environment,
    );
    final output = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    if (input != null) child.stdin.write(input);
    await child.stdin.close();
    final code = await child.exitCode.timeout(
      const Duration(minutes: 2),
      onTimeout: () {
        child.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final stdout = await output, stderr = await errors;
    final text = '$stdout$stderr';
    final passed =
        code == expected &&
        (contains == null || text.contains(contains)) &&
        (!rejectLoadingError ||
            !text.contains('Loading dynamic library failed'));
    File(p.join(out, '$name.stdout.log')).writeAsStringSync(stdout);
    File(p.join(out, '$name.stderr.log')).writeAsStringSync(stderr);
    checks.add({
      'name': name,
      'command': argv,
      'exit_code': code,
      'expected': expected,
      'passed': passed,
      'pid': child.pid,
    });
    save(false);
    if (!passed) fail('$name: exit $code, expected $expected\n$text');
    return (code: code, stdout: stdout, stderr: stderr, pid: child.pid);
  }

  // Use a genuine user snapshot for the unmodified upstream runner baseline.
  // All source, binaries and caches stay under this test's output directory.
  File(p.join(work.path, 'probe.dart')).writeAsStringSync(r'''
import 'dart:convert';
import 'dart:io';
void main(List<String> arguments) {
  print(jsonEncode({'pid': pid, 'vm': Platform.executableArguments,
    'argv': arguments, 'script': Platform.script.toString()}));
}
''');
  await run('compile-baseline', [
    dm,
    'dart',
    'compile',
    'aot-snapshot',
    '-o',
    'user.aot',
    'probe.dart',
  ]);
  final baseline = await run('runner-baseline', [
    dm,
    'dartaotruntime',
    '--old_gen_heap_size=128',
    '--old-gen-heap-size=160',
    'user.aot',
    '--old_gen_heap_size=7',
    'argument with spaces',
  ]);
  final observed = jsonDecode(baseline.stdout.trim()) as Map;
  if (observed['pid'] != baseline.pid ||
      jsonEncode(observed['vm']) !=
          jsonEncode(['--old_gen_heap_size=128', '--old-gen-heap-size=160']) ||
      jsonEncode(observed['argv']) !=
          jsonEncode(['--old_gen_heap_size=7', 'argument with spaces'])) {
    fail('Bad original runner baseline: $observed');
  }
  record('baseline PID, VM arguments and application boundary', observed);

  final snapshot = p.join(sdk, 'bin/snapshots/mcp_server.dart.snapshot');
  final frontend = p.join(
    sdk,
    'bin/snapshots/frontend_server_aot.dart.snapshot',
  );
  final relative = p.relative(snapshot, from: work.path);
  final alias = Directory(p.join(work.path, 'SDK path with spaces'));
  Link(alias.path).createSync(sdk);
  final spacedSnapshot = p.join(
    alias.path,
    'bin/snapshots/mcp_server.dart.snapshot',
  );
  // Regenerate wrappers from maintained source as well as checking the target
  // SDK wrappers. Their only task is forwarding argv to the adjacent dm.
  final wrappers = p.join(work.path, 'generated bin');
  Directory(wrappers).createSync();
  Link(p.join(wrappers, 'dm')).createSync(dm);
  await writeToolWrappers(wrappers);
  final routes = <String, List<String>>{
    'native': [dm, 'dartaotruntime'],
    'dart': [dm, 'dart'],
    'sdk-aot-wrapper': ['/bin/sh', p.join(sdk, 'bin/dartaotruntime')],
    'sdk-dart-wrapper': ['/bin/sh', p.join(sdk, 'bin/dart')],
    'generated-wrapper': ['/bin/sh', p.join(wrappers, 'dartaotruntime')],
  };
  for (final entry in routes.entries) {
    await run(
      '${entry.key}-heap-flag',
      [
        ...entry.value,
        '--old_gen_heap_size=128',
        '--old-gen-heap-size=160',
        relative,
        '--version',
      ],
      contains: '1.2.2',
      rejectLoadingError: true,
    );
  }
  await run('space-path', [
    dm,
    'dartaotruntime',
    '--old_gen_heap_size=128',
    spacedSnapshot,
    '--version',
  ], contains: '1.2.2');
  await run('no-flags', [
    dm,
    'dartaotruntime',
    snapshot,
    '--version',
  ], contains: '1.2.2');

  // Negative VM option must fail before the service, with the same diagnostic
  // as a real AOT snapshot. This catches the dart route silently dropping flags.
  final invalid = await run(
    'upstream-invalid-vm',
    [dm, 'dartaotruntime', '--r07_invalid_vm_flag', 'user.aot'],
    expected: 255,
    contains: 'Unrecognized flags: r07_invalid_vm_flag',
  );
  for (final entry in routes.entries) {
    await run(
      '${entry.key}-invalid-vm',
      [...entry.value, '--r07_invalid_vm_flag', snapshot, '--version'],
      expected: invalid.code,
      contains: 'Unrecognized flags: r07_invalid_vm_flag',
      rejectLoadingError: true,
    );
  }

  // Runner options with visible side effects must act on the actual service
  // process, not a validation-only VM or a discarded list of parsed strings.
  for (final entry in routes.entries) {
    final removed = Directory(
      p.join(work.path, '${entry.key} cleanup with spaces'),
    )..createSync();
    File(p.join(removed.path, 'sentinel'))
        .writeAsStringSync('remove on VM shutdown');
    final depfile = '${entry.key} runner.d';
    await run('${entry.key}-runtime-effects', [
      ...entry.value,
      '--delete_temp_dir_on_shutdown=${removed.path}',
      '--depfile=$depfile',
      '--depfile-output-filename=service-target',
      snapshot,
      '--version',
    ], contains: '1.2.2');
    if (removed.existsSync() ||
        File(p.join(work.path, depfile)).readAsStringSync() !=
            'service-target: \n') {
      fail('${entry.key}: runner shutdown options were not applied to service');
    }
    record('${entry.key} runner effects observed', {
      'cleanup': true,
      'depfile': 'service-target: \n',
    });
  }
  // Preserve the same error behavior on runner-owned flags as the original.
  for (final (label, flags) in <(String, List<String>)>[
    ('missing-depfile-target', ['--depfile=invalid.d']),
    (
      'conflicting-depfiles',
      [
        '--depfile=invalid.d',
        '--snapshot_depfile=invalid2.d',
        '--depfile-output-filename=t',
      ],
    ),
  ]) {
    final original = await run('upstream-$label', [
      dm,
      'dartaotruntime',
      ...flags,
      'user.aot',
    ], expected: 255);
    for (final route in ['dartaotruntime', 'dart']) {
      final actual = await run('$route-$label', [
        dm,
        route,
        ...flags,
        snapshot,
        '--version',
      ], expected: original.code);
      // Usage embeds argv[0], which is the same dm in both cases.
      if (actual.stderr != original.stderr ||
          actual.stdout != original.stdout) {
        fail('$route $label differs from upstream runner');
      }
      record('$route $label matches upstream diagnostics', true);
    }
  }

  // The locked runner prints this enum diagnostic but continues successfully.
  // Preserve that surprising behavior rather than adding stricter validation.
  final verbosity = await run('upstream-bad-verbosity', [
    dm,
    'dartaotruntime',
    '--verbosity=invalid',
    'user.aot',
  ], contains: 'Unrecognized value for verbosity');
  for (final route in ['dartaotruntime', 'dart']) {
    final actual = await run('$route-bad-verbosity', [
      dm,
      route,
      '--verbosity=invalid',
      snapshot,
      '--version',
    ], contains: '1.2.2');
    if (actual.stderr != verbosity.stderr) fail('Verbosity diagnostic changed');
    record('$route preserves upstream verbosity diagnostic', true);
  }

  // Every declared service entry is exercised with a valid prefix; frontend
  // deliberately has no --help. Its parser error is the expected baseline.
  for (final entry in sdkServiceSnapshots.entries) {
    final path = p.join(sdk, 'bin/snapshots', entry.key);
    final isFrontend = entry.value == 'frontend-server';
    final isMcp = entry.value == 'mcp-server';
    final isDtd = entry.value == 'tooling-daemon';
    // The existing analysis dispatcher keeps its process alive after --help.
    // An invalid argument terminates in the upstream async driver instead.
    final isAnalysis = entry.value == 'analysis-server';
    final serviceArg = isAnalysis
        ? '--r07-invalid-service-option'
        : isMcp
        ? '--version'
        : '--help';
    final direct = await run(
      'internal-${entry.key}',
      [dm, 'internal', entry.value, serviceArg],
      expected: isAnalysis
          ? 255
          : isFrontend || isDtd
          ? 1
          : 0,
    );
    for (final route in ['dartaotruntime', 'dart']) {
      final actual = await run(
        '$route-${entry.key}',
        [dm, route, '--old_gen_heap_size=128', path, serviceArg],
        expected: isDtd && route == 'dart' ? 64 : direct.code,
        rejectLoadingError: true,
      );
      // Unhandled async driver errors carry route-dependent stack frames;
      // compare the parser's diagnostic separately from the stack trace.
      final actualError = isAnalysis
          ? actual.stderr.split('\n').take(2).join('\n')
          : isDtd
          ? actual.stderr
                .replaceFirst('dart: ', '')
                .replaceFirst('dm: FormatException: ', '')
          : actual.stderr;
      final directError = isAnalysis
          ? direct.stderr.split('\n').take(2).join('\n')
          : isDtd
          ? direct.stderr.replaceFirst('dm: FormatException: ', '')
          : direct.stderr;
      if (actual.stdout != direct.stdout || actualError != directError) {
        fail('$route ${entry.key}: service arguments or output changed');
      }
      record('$route ${entry.key} preserves service diagnostics', true);
    }
  }

  // The canonical identity check must never hijack a user's same-named file.
  File(p.join(work.path, 'user.aot'))
      .copySync(p.join(work.path, 'mcp_server.dart.snapshot'));
  final external = await run('external-same-basename', [
    dm,
    'dartaotruntime',
    '--old_gen_heap_size=128',
    'mcp_server.dart.snapshot',
    '--version',
  ]);
  final externalData = jsonDecode(external.stdout.trim()) as Map;
  if (externalData['pid'] != external.pid ||
      jsonEncode(externalData['argv']) != '["--version"]') {
    fail('External snapshot was redirected or lost argv');
  }
  record('external snapshot still runs original program', externalData);
  File(p.join(work.path, 'invalid.snapshot'))
      .writeAsStringSync('not an AOT snapshot');
  await run(
    'external-invalid',
    [dm, 'dartaotruntime', '--old_gen_heap_size=128', 'invalid.snapshot'],
    expected: 255,
    contains: 'not an AOT snapshot',
  );
  await run(
    'stop-at-first-script',
    [dm, 'dartaotruntime', 'invalid.snapshot', snapshot, '--version'],
    expected: 255,
    contains: 'not an AOT snapshot',
  );
  // Upstream AOT runner does not accept '--' as a separator or split VM values.
  for (final (label, prefix) in <(String, List<String>)>[
    ('double-dash', ['--']),
    ('split-heap', ['--old_gen_heap_size', '128']),
  ]) {
    final original = await run('upstream-$label', [
      dm,
      'dartaotruntime',
      ...prefix,
      'user.aot',
    ], expected: 255);
    await run(
      label,
      [dm, 'dartaotruntime', ...prefix, snapshot, '--version'],
      expected: original.code,
      contains: 'not an AOT snapshot',
    );
  }
  await run(
    'flag-after-snapshot',
    [dm, 'dartaotruntime', snapshot, '--r07_invalid_vm_flag'],
    expected: 1,
    contains: 'Could not find an option',
  );
  for (final prefix in <List<String>>[
    ['dart', snapshot],
    ['dart', '--old_gen_heap_size=128', snapshot],
    ['dart', 'mcp-server'],
  ]) {
    await run(
      'dart-service-error-${prefix.length}-${prefix.last == snapshot}',
      [dm, ...prefix, '--r07_invalid_vm_flag'],
      expected: 64,
      contains: 'dart: Could not find an option',
    );
  }

  // A real compiler workload with a tiny nursery must emit VM GC events while
  // producing a valid Kernel. The following invocation disables the same flag
  // with a later spelling, proving upstream last-value precedence at VM level.
  const packages = 'packages.json';
  File(p.join(work.path, packages))
      .writeAsStringSync('{"configVersion":2,"packages":[]}');
  final compileArgs = [
    '--sdk-root=$sdk/',
    '--platform=${p.join(sdk, 'lib/_internal/vm_platform_product.dill')}',
    '--packages=$packages',
    '--target=vm',
    '--no-aot',
    '--output-dill=frontend.dill',
    'probe.dart',
  ];
  final gc = await run('frontend-vm-gc', [
    dm,
    'dartaotruntime',
    '--new_gen_semi_max_size=1',
    '--verbose_gc',
    frontend,
    ...compileArgs,
  ], contains: 'Scavenge');
  final bytes = File(p.join(work.path, 'frontend.dill')).readAsBytesSync();
  if (bytes.take(4).join(',') != '144,171,205,239' || gc.stderr.isEmpty)
    fail('Missing Kernel or VM GC trace');
  record('VM GC option applied during real frontend compilation', {
    'kernel_bytes': bytes.length,
  });
  final silent = await run('frontend-vm-gc-last-wins', [
    dm,
    'dart',
    '--new_gen_semi_max_size=1',
    '--verbose_gc',
    '--no-verbose-gc',
    frontend,
    ...compileArgs,
  ]);
  if ('${silent.stdout}${silent.stderr}'.contains('Scavenge'))
    fail('Later VM flag failed to disable GC tracing');
  record('VM flag last-value precedence', true);
  save(true);
  print('DM_SNAPSHOT_VM_OPTIONS_PASS ${checks.length}');
}
