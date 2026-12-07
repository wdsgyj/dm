// R01: exercise the public SDK service, inspecting actual compiler output.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:kernel/kernel.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true)
            ..addOption(
              'flutter-sdk',
              help: 'Optional local Flutter patched SDK.',
            ))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final sdk = p.dirname(p.dirname(dm));
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new directory in build/');
  }
  Directory(out).createSync(recursive: true);
  final checks = <Map<String, dynamic>>[];
  final environment = {
    'HOME': p.join(out, 'home'),
    'DART_DATA_HOME': p.join(out, 'data'),
    'PUB_CACHE': p.join(out, 'pub-cache'),
    'TMPDIR': p.join(buildRoot, 'tmp/'),
    'DART_SUPPRESS_ANALYTICS': 'true',
  };
  Directory(environment['HOME']!).createSync();
  final sandbox = File(p.join(out, 'offline.sb'))
    ..writeAsStringSync(
      '(version 1)\n(allow default)\n'
      '(deny network-outbound)\n',
    );

  void record(String name, Object evidence) {
    checks.add({'name': name, 'passed': true, 'evidence': evidence});
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': hashFile(dm),
      'checks': checks,
    });
  }

  Future<Process> start(List<String> argv) => Process.start(
    '/usr/bin/sandbox-exec',
    ['-f', sandbox.path, dm, ...argv],
    workingDirectory: out,
    environment: environment,
  );

  Future<ProcessResult> run(List<String> argv, {bool success = true}) async {
    final process = await start(argv);
    final output = process.stdout.transform(utf8.decoder).join();
    final errors = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(seconds: 90),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final result = ProcessResult(process.pid, code, await output, await errors);
    if (code != (success ? 0 : 254)) {
      fail('$argv: exit $code\n${result.stdout}${result.stderr}');
    }
    record(argv.join(' '), {
      'exit_code': code,
      'stdout': result.stdout,
      'stderr': result.stderr,
    });
    return result;
  }

  final source = File(p.join(out, 'main.dart'))
    ..writeAsStringSync('''
const productProbe = bool.fromEnvironment('dart.vm.product');
const defineProbe = String.fromEnvironment('R01_VALUE');
void main() { print(productProbe); print(defineProbe); }
''');
  final packages = File(p.join(out, 'package_config.json'))
    ..writeAsStringSync('{"configVersion":2,"packages":[]}');
  final callerSdk = Directory(p.join(out, 'caller SDK with spaces'))
    ..createSync();
  final platform = p.join(callerSdk.path, 'caller platform.dill');
  Link(platform).createSync(p.join(sdk, 'lib/_internal/vm_platform.dill'));
  final snapshot = p.join(
    sdk,
    'bin/snapshots/frontend_server_aot.dart.snapshot',
  );

  Map<String, Object> constants(String kernel) {
    final component = loadComponentFromBytes(File(kernel).readAsBytesSync());
    final library = component.libraries.singleWhere(
      (l) => l.importUri == source.uri,
    );
    return {
      for (final field in library.fields)
        if (field.name.text == 'productProbe' ||
            field.name.text == 'defineProbe')
          field.name.text:
              switch ((field.initializer as ConstantExpression).constant) {
                BoolConstant(:final value) => value,
                StringConstant(:final value) => value,
                final value => throw StateError('Unexpected constant: $value'),
              },
    };
  }

  void expectConstants(String kernel, bool product, String value) {
    final found = constants(kernel);
    if (found['productProbe'] != product || found['defineProbe'] != value) {
      fail('Compiler ignored caller options: $found, expected $product/$value');
    }
    record('Kernel constants', {'kernel': kernel, ...found});
  }

  // Both SDK dispatchers must preserve relative/absolute platforms, separate
  // option values, paths with spaces, repeated options and the final define.
  for (final entry in ['internal', 'dart', 'dartaotruntime']) {
    final output = p.join(out, '$entry.dill');
    final prefix = entry == 'internal'
        ? ['internal', 'frontend-server']
        : [entry, snapshot];
    await run([
      ...prefix,
      '--sdk-root',
      callerSdk.path,
      '--platform=missing-first.dill',
      '--platform',
      p.basename(platform),
      '--target=vm',
      '--packages=${packages.path}',
      '--output-dill=$output',
      '-Ddart.vm.product=true',
      '-Ddart.vm.product=false',
      '-DR01_VALUE=first',
      '-DR01_VALUE=$entry',
      source.path,
    ]);
    expectConstants(output, false, entry);
    final missing = p.join(out, '$entry-missing.dill');
    final result = await run([
      ...prefix,
      '--sdk-root=${callerSdk.path}',
      '--platform=caller-missing.dill',
      '--target=vm',
      '--packages=${packages.path}',
      '--output-dill=$missing',
      source.path,
    ], success: false);
    if (!'${result.stdout}${result.stderr}'.contains('caller-missing.dill')) {
      fail('Missing caller platform was substituted: $result');
    }
  }
  final absoluteOutput = p.join(out, 'absolute.dill');
  await run([
    'internal',
    'frontend-server',
    '--sdk-root=${callerSdk.path}',
    '--platform=$platform',
    '--target=vm',
    '--packages=${packages.path}',
    '--output-dill=$absoluteOutput',
    '-Ddart.vm.product=true',
    '-DR01_VALUE=absolute',
    source.path,
  ]);
  expectConstants(absoluteOutput, true, 'absolute');

  // SDK defaults are relocation only: absolute platform works without a root;
  // a caller's invalid root with relative platform must remain an error.
  final defaultOutput = p.join(out, 'default-root.dill');
  await run([
    'internal',
    'frontend-server',
    '--platform=$platform',
    '--target=vm',
    '--packages=${packages.path}',
    '--output-dill=$defaultOutput',
    '-DR01_VALUE=default-root',
    source.path,
  ]);
  expectConstants(defaultOutput, false, 'default-root');
  final badRoot = p.join(out, 'missing caller SDK');
  final badRootResult = await run([
    'internal',
    'frontend-server',
    '--sdk-root',
    badRoot,
    '--platform=vm_platform_product.dill',
    '--target=vm',
    '--packages=${packages.path}',
    '--output-dill=${p.join(out, 'bad-root.dill')}',
    source.path,
  ], success: false);
  if (!'${badRootResult.stdout}${badRootResult.stderr}'.contains(
    'missing%20caller%20SDK',
  )) {
    fail('Caller SDK root was substituted');
  }

  final mirrors = File(p.join(out, 'mirrors.dart'))
    ..writeAsStringSync(
      "import 'dart:mirrors';\nvoid main() { print(currentMirrorSystem()); }\n",
    );
  await run([
    'internal',
    'frontend-server',
    '--sdk-root=${callerSdk.path}',
    '--platform=$platform',
    '--target=vm',
    '--support-mirrors',
    '--packages=${packages.path}',
    '--output-dill=${p.join(out, 'mirrors.dill')}',
    mirrors.path,
  ]);
  await run([
    'internal',
    'frontend-server',
    '--sdk-root=${callerSdk.path}',
    '--platform=$platform',
    '--target=vm',
    '--no-support-mirrors',
    '--packages=${packages.path}',
    '--output-dill=${p.join(out, 'no-mirrors.dill')}',
    mirrors.path,
  ], success: false);

  // Resident protocol uses upstream per-request options. Inspect the kernel
  // without requiring capabilities absent from the host Product JIT.
  final info = p.join(out, 'resident-info');
  try {
    await run([
      'dart',
      'compilation-server',
      'start',
      '--resident-compiler-info-file=$info',
    ]);
    final identity = File(info).readAsStringSync();
    final fields = {
      for (final match in RegExp(r'(\w+):([^ ]+)').allMatches(identity))
        match[1]!: match[2]!,
    };

    Future<void> compileResident(
      String name,
      List<String> defines,
      bool product,
      String value,
    ) async {
      final socket = await Socket.connect(
        fields['address']!,
        int.parse(fields['port']!),
      );
      try {
        final kernel = p.join(out, '$name.dill');
        socket.write(
          jsonEncode({
            'command': 'compile',
            'executable': source.path,
            'output-dill': kernel,
            'packages': packages.path,
            'define': defines,
          }),
        );
        final response = await (() async {
          final buffer = StringBuffer();
          await for (final text in socket.cast<List<int>>().transform(
            utf8.decoder,
          )) {
            buffer.write(text);
            try {
              return jsonDecode(buffer.toString()) as Map;
            } on FormatException {
              /* A JSON response can span TCP packets. */
            }
          }
          throw StateError('Resident closed without a JSON response: $buffer');
        })().timeout(const Duration(seconds: 60));
        if (response['success'] != true)
          fail('Resident compilation failed: $response');
        expectConstants(kernel, product, value);
        record(name, response);
      } finally {
        socket.destroy();
      }
    }

    await compileResident(
      'resident-false',
      [
        '--define=dart.vm.product=true',
        '--define=dart.vm.product=false',
        '--define=R01_VALUE=resident-false',
      ],
      false,
      'resident-false',
    );
    await compileResident(
      'resident-true',
      ['--define=dart.vm.product=true', '--define=R01_VALUE=resident-true'],
      true,
      'resident-true',
    );
    if (File(info).readAsStringSync() != identity)
      fail('Resident was replaced');
  } finally {
    if (File(info).existsSync()) {
      await run([
        'dart',
        'compilation-server',
        'shutdown',
        '--resident-compiler-info-file=$info',
      ]);
    }
  }
  if (args['flutter-sdk'] != null) {
    final flutterSource = File(p.join(out, 'flutter.dart'))
      ..writeAsStringSync(
        "import 'dart:ui' as ui;\nvoid main() { print(ui.Color(0xff112233)); }\n",
      );
    await run([
      'dartaotruntime',
      snapshot,
      '--sdk-root=${Directory(args['flutter-sdk']).absolute.path}',
      '--platform=platform_strong.dill',
      '--target=flutter',
      '--target-os=android',
      '--aot',
      '--tfa',
      '-Ddart.vm.product=true',
      '--packages=${packages.path}',
      '--output-dill=${p.join(out, 'flutter.dill')}',
      flutterSource.path,
    ]);
  }
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'checks': checks,
    'flutter_checked': args['flutter-sdk'] != null,
  });
  print('DM_FRONTEND_PASS ${checks.length} checks');
}
