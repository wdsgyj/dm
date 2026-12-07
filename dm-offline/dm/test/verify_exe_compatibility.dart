import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/build.dart';
import 'package:dm/src/util.dart';

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).absolute.path,
      out = Directory(args['out']).absolute.path;
  Directory(out).createSync(recursive: true);
  final resources = Resources.open(executablePath: dm);
  final bootstrap = p.join(buildRoot, 'resources/rebuilt');
  final checks = <Map<String, dynamic>>[];

  Future<ProcessResult> run(
    List<String> command, {
    Map<String, String> environment = const {},
    int? expected = 0,
  }) async {
    final process = await Process.start(
      command.first,
      command.skip(1).toList(),
      environment: {'DART_VM_OPTIONS': '', ...environment},
    );
    final stdout = process.stdout.transform(utf8.decoder).join(),
        stderr = process.stderr.transform(utf8.decoder).join();
    final code = await process.exitCode.timeout(
      const Duration(seconds: 45),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final result = ProcessResult(process.pid, code, await stdout, await stderr);
    final record = {
      'command': command,
      'environment': environment,
      'exit_code': code,
      'passed': expected == null || code == expected,
    };
    checks.add(record);
    File(p.join(out, '${checks.length}.log'))
        .writeAsStringSync('${result.stdout}${result.stderr}');
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'checks': checks,
    });
    if (expected != null && code != expected)
      fail(
        'Compatibility check failed ($code): $command\n${result.stdout}${result.stderr}',
      );
    return result;
  }

  final source = File(p.join(out, 'entry with spaces 中文.dart'));
  File(p.join(projectRoot, 'test/fixtures/exe/main.dart'))
      .copySync(source.path);
  final executable = p.join(out, 'app with spaces 中文');
  await run([dm, 'dart', 'compile', 'exe', '--help']);
  await run([dm, 'dart', 'compile', 'exe'], expected: 64);
  await run([
    dm,
    'dart',
    'compile',
    'exe',
    '--unknown',
    source.path,
  ], expected: 64);
  await run([
    dm,
    'dart',
    'compile',
    'exe',
    '--enable-asserts',
    '-o',
    p.join(out, 'assertions-enabled'),
    source.path,
  ]);
  await run([
    dm,
    'dart',
    'compile',
    'exe',
    '--no-sound-null-safety',
    source.path,
  ], expected: 254);
  await run([
    dm,
    'dart',
    'compile',
    'exe',
    '--target-os=windows',
    source.path,
  ], expected: 128);
  await run([
    dm,
    'dart',
    'compile',
    'exe',
    p.join(out, 'missing.dart'),
  ], expected: 255);
  final debug = p.join(out, 'app.debug'), depfile = p.join(out, 'app.d');
  await run([
    dm,
    'dart',
    '-v',
    'compile',
    'exe',
    '-DVALUE=defined',
    '--verbosity=error',
    '--extra-gen-kernel-options=--verbosity=error',
    '--extra-gen-snapshot-options=--deterministic',
    '-S',
    debug,
    '--depfile=$depfile',
    '--recorded-uses=${p.join(out, 'uses.json')}',
    '-o',
    executable,
    source.path,
  ]);
  if (!File(debug).existsSync() ||
      !File(depfile)
          .readAsStringSync()
          .startsWith(executable.replaceAll(' ', r'\ ') + ':'))
    fail('CLI exact debug/depfile paths were lost');
  final normal = await run([executable]);
  if (normal.stdout != 'MAIN_OK:defined\n')
    fail('CLI defines did not reach AOT');

  // Build the reference with official main/options/io initialization, not the
  // dm standalone host. Only its C main symbol was renamed in the locked input.
  await run([
    'python3',
    '-B',
    p.join(projectRoot, 'test/prepare_exe_reference.py'),
    sourceLayout.root.path,
    out,
  ]);
  final classification = readJson(
    p.join(projectRoot, 'test/exe_runtime_options.json'),
  );
  final classified = (classification['groups'] as Map).values
      .expand((e) => e as List)
      .cast<String>()
      .toSet();
  final upstream = RegExp(r'^\s+V\((\w+),', multiLine: true)
      .allMatches(File(p.join(out, 'main_options.h')).readAsStringSync())
      .map((m) => m[1]!)
      .toSet();
  if (upstream.difference(classified).isNotEmpty ||
      classified.difference(upstream).isNotEmpty)
    fail('Official runtime option audit is stale');
  final runtime = p.join(out, 'official-runtime'),
      reference = p.join(out, 'official.exe');
  await run([
    'xcrun',
    'clang++',
    '-x',
    'c',
    p.join(out, 'reference.c'),
    '-x',
    'none',
    p.join(bootstrap, 'native/libdartaotruntime-driver.a'),
    p.join(bootstrap, 'runtimes/macos-arm64/release/libdm_runtime.a'),
    '-Wl,-dead_strip',
    '-Wl,-add_empty_section,__CUSTOM,__space_for_note',
    '-framework',
    'CoreFoundation',
    '-framework',
    'Foundation',
    '-framework',
    'Security',
    '-framework',
    'CoreServices',
    '-lc++',
    '-o',
    runtime,
  ]);
  final kernel = p.join(out, 'reference.dill'),
      snapshot = p.join(out, 'reference.aot');
  await run([
    dm,
    'gen_kernel',
    '--platform',
    resources.path('platform/vm_platform_product.dill'),
    '--aot',
    '--no-support-mirrors',
    '-Ddart.vm.product=true',
    '-DVALUE=defined',
    '-o',
    kernel,
    source.path,
  ]);
  await run([
    dm,
    'gen_snapshot',
    '--snapshot_kind=app-aot-elf',
    '--elf=$snapshot',
    kernel,
  ]);
  final fromKernel = p.join(out, 'from-kernel.exe');
  await run([dm, 'dart', 'compile', 'exe', '-o', fromKernel, kernel]);
  await run([fromKernel]);
  final defaultError = await run([fromKernel, 'error'], expected: 255);
  if (!'${defaultError.stderr}'.contains('main (') ||
      '${defaultError.stderr}'.contains('isolate_instructions:'))
    fail('Official dart compile exe default must retain symbolic Dart stacks');
  final map = p.join(out, 'obfuscation.json'),
      obfuscated = p.join(out, 'obfuscated.exe');
  await run([
    dm,
    'dart',
    'compile',
    'exe',
    '--extra-gen-snapshot-options=--obfuscate,--save-obfuscation-map=$map',
    '-S',
    p.join(out, 'obfuscated.debug'),
    '-o',
    obfuscated,
    source.path,
  ]);
  await run([obfuscated]);
  if (jsonDecode(File(map).readAsStringSync()) is! List)
    fail('CLI obfuscation map missing');
  if (File(p.join(out, 'obfuscated.debug'))
          .readAsBytesSync()
          .take(4)
          .join(',') !=
      '127,69,76,70')
    fail(
      'Official -S must retain standalone ELF DWARF, not a dm symbol bundle',
    );
  await run([dm, 'dart', 'compile', 'exe', '--verbosity=error', source.path]);
  await run([source.path.replaceFirst(RegExp(r'\.dart$'), '.exe')]);
  // Original gen_snapshot accepts this VM option; only dmr's product validator
  // restricts it. Compare the raw backend and execute both resulting artifacts.
  final tunedSnapshot = p.join(out, 'tuned.aot');
  await run([
    dm,
    'gen_snapshot',
    '--optimization_counter_threshold=50',
    '--snapshot_kind=app-aot-elf',
    '--elf=$tunedSnapshot',
    kernel,
  ]);
  final tunedReference = await run([dm, 'dartaotruntime', tunedSnapshot]);
  final tunedExecutable = p.join(out, 'tuned.exe');
  await run([
    dm,
    'dart',
    'compile',
    'exe',
    '-DVALUE=defined',
    '-o',
    tunedExecutable,
    '--extra-gen-snapshot-options=--optimization_counter_threshold=50',
    source.path,
  ]);
  final tunedActual = await run([tunedExecutable]);
  if (tunedActual.stdout != tunedReference.stdout ||
      tunedActual.stdout != 'MAIN_OK:defined\n')
    fail('Original backend option changed executable behavior');
  await run([
    dm,
    'dart',
    'compile',
    'exe',
    '--extra-gen-snapshot-options=--dm-invalid-backend-option',
    '-o',
    p.join(out, 'invalid-backend.exe'),
    source.path,
  ], expected: 254);
  await run([
    dm,
    'dart',
    'run',
    p.join(out, 'package-reference.dart'),
    runtime,
    snapshot,
    reference,
  ]);
  await run(['/bin/chmod', '755', reference]);

  Future<void> compare(
    List<String> appArgs,
    List<String> flags, {
    int exit = 0,
  }) async {
    final env = {'DART_VM_OPTIONS': flags.join(',')};
    final official = await run(
      [reference, ...appArgs],
      environment: env,
      expected: exit,
    );
    final current = await run(
      [executable, ...appArgs],
      environment: env,
      expected: exit,
    );

    // Runtime diagnostics contain different addresses and build paths. stdout
    // is an exact comparison; exception details are checked separately below.
    String normalized(Object? value) => '$value'.replaceAll(
      RegExp(r'^\* [0-9a-f]+ ', multiLine: true),
      '* isolate ',
    );

    if (normalized(official.stdout) != normalized(current.stdout))
      fail(
        'Behavior differs for $flags / $appArgs:\nOFFICIAL=${official.stdout}\nDM=${current.stdout}',
      );
    if (exit == 255 &&
        (!'${official.stderr}'.contains('EXE_ERROR') ||
            !'${current.stderr}'.contains('EXE_ERROR')))
      fail('Unhandled error detail missing');
  }

  await compare([], []);
  await compare(['argv', '', 'two words', '中文', '--looks-like-vm-option'], []);
  for (final mode in [
    'future',
    'timer',
    'worker',
    'signal',
    'process',
    'socket',
    'watch',
  ]) {
    await compare([mode], []);
  }
  await compare(['exit'], [], exit: 23);
  await compare(['error'], [], exit: 255);
  await compare(['disable-exit'], ['--disable-exit']);
  final packages = p.join(out, 'package_config.json');
  saveJson(packages, {'configVersion': 2, 'packages': []});
  await compare(['packages'], ['--packages=$packages']);
  // Namespace is an Android/Linux feature; upstream aborts on macOS.
  await compare(['socket'], ['--short-socket-read', '--short-socket-write']);
  await compare(['watch'], ['--delayed-filewatch-callback']);
  for (final option in [
    '--deterministic',
    '--suppress-core-dump',
    '--trace-loading',
    '--mark-main-isolate-as-system-isolate',
    '--long-ssl-cert-evaluation',
    '--bypass-trusting-system-roots',
    '--old_gen_heap_size=128',
    '--no-dds',
    '--no-serve-devtools',
    '--no-serve-observatory',
    '--disable-experimental-vm-service',
    '--serve-devtools',
    '--serve-observatory',
    '--print-dtd',
    '--dds',
    '--resident-server-info-file=unused',
    '--resident-compiler-info-file=unused',
    '--compile-all',
    '--define=VALUE=ignored',
    '-DVALUE=ignored',
  ]) {
    await compare([], [option]);
  }
  for (final flags in [
    ['--old_gen_heap_size=128'],
    ['--script-uri-override=data:text/plain,entry'],
    ['--executable-name=ignored', '--resolved-executable-name=ignored'],
    ['--deterministic', '--disable-exit'],
    ['--short_socket_read', '--short_socket_write'],
    ['--no-dds', 'not-an-option', '--invalid-after-stop'],
  ]) {
    // Commas delimit the env var; use a script URI without commas here.
    final fixed = flags
        .map(
          (s) => s.replaceAll(
            'data:text/plain,entry',
            'https://example.invalid/entry',
          ),
        )
        .toList();
    // Both binaries must see the same explicit script URI for exact comparison.
    await compare(
      ['context'],
      ['--script-uri-override=https://example.invalid/app', ...fixed],
    );
  }
  // Exercise actual certificate trust, including a rejected default connection.
  final cert = p.join(out, 'root.pem'), key = p.join(out, 'key.pem');
  await run([
    '/usr/bin/openssl',
    'req',
    '-x509',
    '-newkey',
    'rsa:2048',
    '-nodes',
    '-days',
    '1',
    '-subj',
    '/CN=localhost',
    '-addext',
    'subjectAltName=DNS:localhost',
    '-addext',
    'basicConstraints=critical,CA:TRUE',
    '-addext',
    'keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign',
    '-addext',
    'extendedKeyUsage=serverAuth',
    '-keyout',
    key,
    '-out',
    cert,
  ]);
  await compare(['tls', cert, key], []);
  await compare(['tls', cert, key], ['--root-certs-file=$cert']);
  await compare(
    ['tls', cert, key],
    [
      '--root-certs-file=$cert',
      '--long-ssl-cert-evaluation',
      '--bypass-trusting-system-roots',
    ],
  );
  await compare(['tls', cert, key], ['--root-certs-cache=$out']);
  for (final option in ['--help', '--version']) {
    for (final binary in [reference, executable]) {
      final result = await run(
        [binary],
        environment: {'DART_VM_OPTIONS': option},
      );
      if ('${result.stdout}'.contains('MAIN_OK'))
        fail('Runtime tool action executed main');
    }
  }
  final cleanup = Directory(p.join(out, 'cleanup'))..createSync();
  final runtimeDepfile = p.join(out, 'runtime.d');
  for (final binary in [reference, executable]) {
    cleanup.createSync();
    File(p.join(cleanup.path, 'temp')).writeAsStringSync('temporary');
    await run(
      [binary, 'exit-zero'],
      environment: {
        'DART_VM_OPTIONS':
            '--delete-temp-dir-on-shutdown=${cleanup.path},--depfile=$runtimeDepfile,--depfile-output-filename=target',
      },
    );
    if (cleanup.existsSync() ||
        File(runtimeDepfile).readAsStringSync() != 'target: \n')
      fail('Runtime exit actions differ');
  }
  final custom = (await build(
    BuildRequest(
      inputFile: source.path,
      outputDirectory: p.join(out, 'custom-host'),
      outputName: 'custom-app',
    ),
    behavior: MainBehavior(),
    emitter: ExecutableEmitter(
      hostSource: p.join(projectRoot, 'native/test/main_host.c'),
    ),
    resources: resources,
  )).artifacts.single.path;
  for (final mode in ['socket', 'watch', 'disable-exit', 'context']) {
    final result = await run([custom, mode]);
    if (!'${result.stdout}'.contains('PUBLIC_C_API_MAIN_PASS'))
      fail('Custom C host failed');
  }
  final trusted = await run(
    [custom, 'tls', cert, key],
    environment: {'DM_TEST_ROOT_CERT': cert},
  );
  if (!'${trusted.stdout}'.contains('TLS_OK'))
    fail('Typed public certificate API failed');

  // Public API-only Profile build and the port-occupied fallback behavior.
  final profile = (await build(
    BuildRequest(
      inputFile: source.path,
      outputDirectory: p.join(out, 'profile'),
      outputName: 'profile-app',
      runtimeMode: RuntimeMode.profile,
    ),
    behavior: MainBehavior(),
    emitter: ExecutableEmitter(),
    resources: resources,
  )).artifacts.single.path;
  final occupied = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final occupiedPort = occupied.port;
  final serviceInfo = p.join(out, 'fallback.json');
  final service = await run(
    [profile, 'service'],
    environment: {
      'DART_VM_OPTIONS':
          '--enable-vm-service=${occupiedPort}/127.0.0.1,--enable-service-port-fallback,--disable-service-auth-codes,--disable-service-origin-check,--profile-microtasks,--write-service-info=$serviceInfo',
    },
  );
  await occupied.close();
  if (!File(serviceInfo).existsSync() ||
      !'${service.stdout}'.contains('The Dart VM service is listening'))
    fail('Profile service fallback failed');
  final uri = Uri.parse(
    (jsonDecode(File(serviceInfo).readAsStringSync()) as Map)['uri'] as String,
  );
  if (uri.port == occupiedPort)
    fail('VM service did not fall back to another port');
  resources.close();
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'reference': 'locked official standalone main + official Mach-O packaging',
    'upstream_options_classified': upstream.length,
    'dm_sha256': hashFile(dm),
    'checks': checks,
  });
  print('DM_EXE_COMPATIBILITY_PASS ${checks.length} checks');
}
