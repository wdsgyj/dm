// OHOS archive/executable acceptance; application and shell execution differ.
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/ohos_toolchain.dart';
import 'package:dm/src/util.dart';

import 'support.dart';
import 'verify_ohos_app.dart' as app;
import 'verify_exe_ohos.dart' as exe;
import 'verify_ohos_toolchain.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true)
            ..addOption('ohos-sdk')
            ..addOption('ohos-device')
            ..addOption('hdc')
            ..addOption('deveco-home'))
          .parse(arguments);
  final dm = File(args['dm']).absolute.path;
  final output = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, output) || Directory(output).existsSync())
    fail('Use a new test output directory under build/');
  Directory(output).createSync(recursive: true);
  final native = findOhosNativeSdk(args['ohos-sdk']);
  final llvm = p.join(native, 'llvm/bin');
  final cc = p.join(llvm, 'clang'), cxx = p.join(llvm, 'clang++');
  final flags = [
    '--target=aarch64-linux-ohos',
    '--sysroot=${p.join(native, 'sysroot')}',
    '-fPIC',
  ];
  final runner = Runner(p.join(output, 'logs'));
  final checks = <String>[];
  var sequence = 0;

  Future<String> run(List<String> command, {String? contains}) async {
    final text = await runner.run([
      if (command.first == dm && args['ohos-sdk'] != null) ...[
        '/usr/bin/env',
        'OHOS_NATIVE_HOME=$native',
      ],
      ...command,
    ], '${sequence++}.log');
    if (contains != null && !text.contains(contains))
      fail('Missing $contains in ${command.first} output');
    return text;
  }

  Future<void> reject(List<String> options, String message) async {
    final result = await Process.run(dm, ['run', 'build', ...options]);
    if (result.exitCode == 0 ||
        !'${result.stdout}${result.stderr}'.contains(message))
      fail('Expected rejection: $message');
    checks.add('reject:$message');
  }

  final fixtures = await prepareFixtures(dm, output);
  final project = p.join(fixtures, 'app');
  final discovery = await verifyOhosToolchain(
    dm,
    p.join(output, 'toolchain'),
    project,
  );
  await reject(['-C', project, '-target', 'ios-arm64'], 'c-archive');
  await reject([
    '-C',
    project,
    '-target',
    'ohos-arm64',
    '-buildmode',
    'c-archive',
    '-ldflags',
    '-lm',
  ], '-ldflags requires');
  for (final option in ['ndk', 'ohos-sdk']) {
    await reject([
      '-$option',
      p.join(output, 'missing'),
    ], 'no longer supported');
  }
  final ffiObject = p.join(output, 'ffi.o'),
      ffiArchive = p.join(output, 'libffi.a');
  await run([
    cc,
    ...flags,
    '-c',
    p.join(projectRoot, 'native/test/ffi.c'),
    '-o',
    ffiObject,
  ]);
  await run([p.join(llvm, 'llvm-ar'), 'rcs', ffiArchive, ffiObject]);
  final device = args['ohos-device'] as String?;
  final hdc = args['hdc'] ?? p.join(p.dirname(native), 'toolchains/hdc');
  for (final mode in ['release', 'profile']) {
    await run([
      dm,
      'run',
      'gen_snapshot',
      '--target=ohos-arm64',
      '--runtime-mode=$mode',
      '--version',
    ], contains: 'Dart SDK version');
    for (final ffi in [false, true]) {
      final name = ffi ? 'dm_ffi_fixture' : 'dm_fixture';
      final out = p.join(output, '$mode-${ffi ? 'ffi' : 'api'}');
      await run([
        dm,
        'run',
        'build',
        '-C',
        ffi ? p.join(fixtures, 'ffi') : project,
        '-target',
        'ohos-arm64',
        '-buildmode',
        'c-archive',
        '-mode',
        mode,
        '-o',
        out,
        if (mode == 'profile') ...[
          '-obfuscate',
          '-debug-info',
          p.join(out, 'dart-symbols'),
        ],
        if (ffi) ...[
          '-native-library',
          ffiArchive,
          '-export-symbol',
          'dm_test_add',
          '-export-symbol',
          'dm_test_callback',
        ],
      ]);
      final info = readJson(p.join(out, '$name.manifest.json'));
      final archive = p.join(out, 'lib$name.a');
      if (info['target'] != 'ohos-arm64' ||
          info['native_debug_info'] != 'embedded-dwarf' ||
          hashFile(archive) != info['sha256'])
        fail('Invalid OHOS archive manifest');
      final host = p.join(out, 'host.o'),
          executable = p.join(out, 'host'),
          shared = p.join(out, 'libhost.so');
      await run([
        cc,
        ...flags,
        '-std=c11',
        '-Wall',
        '-Wextra',
        '-Werror',
        '-I$out',
        '-c',
        p.join(
          projectRoot,
          'native/test',
          ffi ? 'ffi_multilib.c' : 'multilib.c',
        ),
        '-o',
        host,
      ]);
      final linkFlags = [
        ...(info['system_link_flags'] as List).cast<String>(),
        ...(info['ffi_link_flags'] as List).cast<String>(),
      ];
      for (final sharedLibrary in [false, true]) {
        final image = sharedLibrary ? shared : executable;
        await run([
          cxx,
          ...flags,
          host,
          archive,
          ...linkFlags,
          if (sharedLibrary) ...['-shared', '-Wl,--no-undefined'],
          '-o',
          image,
        ]);
        final elf = await run([
          p.join(llvm, 'llvm-readelf'),
          '-h',
          '-l',
          '-d',
          '-S',
          '--version-info',
          image,
        ]);
        if (!elf.contains('AArch64') ||
            !elf.contains('.debug_info') ||
            elf.contains('liblog.so') ||
            elf.contains('GLIBC_') ||
            elf.contains('libc++_shared.so'))
          fail('Unexpected OHOS ELF ABI/debug dependencies');
        if (!sharedLibrary && !elf.contains('ld-musl-aarch64.so.1'))
          fail('Unexpected OHOS interpreter');
        checks.add(
          '$mode/${ffi ? 'ffi' : 'api'}/${sharedLibrary ? 'shared-link' : 'exe-link'}',
        );
      }
    }
  }
  Map<String, dynamic>? execution;
  final executableReport = await exe.verifyOhosExecutables(
    dm: dm,
    output: p.join(output, 'executables'),
    native: native,
    hdc: hdc,
    device: device,
  );
  checks.add('exe:profile/release-cli-and-public-api');
  if (device != null) {
    execution = await app.verifyOhosApp(
      artifacts: output,
      output: p.join(output, 'device'),
      native: native,
      hdc: hdc,
      device: device,
      studio: args['deveco-home'],
    );
    for (final item in execution['cases'] as List) {
      checks.add('app:${item['case']}');
    }
  }
  saveJson(p.join(output, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'target': 'ohos-arm64',
    'codegen': 'linux-arm64',
    'checks': checks,
    'device_execution': execution?['complete'] == true,
    'device': device,
    'application': execution,
    'executables': executableReport,
    'toolchain_discovery': discovery,
    'ohos_sdk': readJson(p.join(native, 'oh-uni-package.json')),
  });
  print(
    'DM_OHOS_PASS ${checks.length} checks; device_execution=${device != null}',
  );
}
