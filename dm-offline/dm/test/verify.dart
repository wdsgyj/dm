// Exercise the distributed dm. Optional data reuse follows a standalone proof.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/dart_symbols.dart';
import 'package:dm/src/util.dart';
import 'package:dm/src/resources.dart';

import 'support.dart';

Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('dm', mandatory: true)
    ..addOption('out', mandatory: true)
    ..addOption(
      'ios-simulator',
      help: 'Booted simulator UUID (or booted) for execution checks.',
    )
    ..addOption(
      'android-device',
      help: 'adb serial for Android emulator/device execution checks.',
    )
    ..addFlag(
      'reuse-resources',
      defaultsTo: false,
      help: 'After a standalone compile, reuse data unpacked from this same dm for the remaining checks.',
    )
    ..addFlag('cross', defaultsTo: true);
  final options = parser.parse(args);
  final root = Directory.fromUri(Platform.script.resolve('../')).path;
  final output = Directory(options['out']).absolute.path;
  if (Directory(output).existsSync()) fail('Output already exists: $output');
  Directory(output).createSync(recursive: true);
  final isolated = Directory(p.join(output, 'isolated'))..createSync();
  final originalDm = File(options['dm']).absolute.path;
  final dm = p.join(isolated.path, 'dm');
  Link(dm).createSync(originalDm);
  final dmHash = hashFile(dm);
  // This is a symlink to the SDK under test; do not change its permissions.
  final fixtures = await prepareFixtures(dm, output);
  final app = p.join(fixtures, 'app');
  final records = <Map<String, dynamic>>[];
  var serial = 0;
  Resources? cachedResources;

  Future<String> run(
    List<String> command, {
    int expected = 0,
    String? contains,
    String? cwd,
  }) async {
    if (cachedResources != null &&
        command.length > 2 &&
        command.first == dm &&
        command[1] == 'run' &&
        command[2] == 'build') {
      command = [...command, '-sdk', cachedResources.root];
    }
    final process = await Process.start(
      command.first,
      command.skip(1).toList(),
      workingDirectory: cwd ?? isolated.path,
    );
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(minutes: 5),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final text = '${await stdoutFuture}${await stderrFuture}';
    final log =
        '${(serial++).toString().padLeft(3, '0')}-${p.basename(command.first)}.log';
    File(p.join(output, log)).writeAsStringSync(text);
    final passed =
        (expected == -1 ? code != 0 && code != -999 : code == expected) &&
        (contains == null || text.contains(contains));
    records.add({
      'command': command,
      'exit_code': code,
      'expected_exit': expected,
      'contains': contains,
      'passed': passed,
      'log': log,
    });
    saveJson(p.join(output, 'verification.json'), {
      'dm_sha256': dmHash,
      'complete': false,
      'resource_reuse': options['reuse-resources'],
      'checks': records,
    });
    if (!passed)
      fail('Verification failed: ${command.join(' ')} (exit $code)\n$text');
    return text;
  }

  Future<void> compile(
    String target,
    String mode,
    String out, {
    bool executable = false,
    List<String> extra = const [],
  }) async {
    await run([
      dm,
      'run',
      'build',
      '-C',
      app,
      '-target',
      target,
      '-mode',
      mode,
      '-o',
      out,
      '-buildmode',
      executable ? 'exe' : 'c-archive',
      ...extra,
    ]);
  }

  void checkDartSymbolFiles(String directory, Map<String, dynamic> manifest) {
    final symbols = manifest['symbol_files']['dart'] as Map;
    if (symbols.length != 1)
      fail('Expected one Dart symbol bundle: $directory');
    final relative = symbols.keys.single as String;
    final file = File(p.join(directory, relative));
    if (!relative.endsWith('.dmsym') ||
        manifest['dart_symbol_bundle'] != relative ||
        !file.existsSync() ||
        hashFile(file.path) != symbols[relative]) {
      fail('Missing or mismatched Dart symbol bundle: ${file.path}');
    }
    // Opening the bundle validates its DWARF, optional map and internal hashes.
    final bundle = DartSymbolBundle.fromFile(file.path);
    final identity = {
      for (final field in [
        'target',
        'runtime_mode',
        'dart_revision',
        'program_id',
        'runtime_build_id',
        'obfuscate',
      ])
        field: manifest[field],
      'artifact_sha256': manifest['sha256'],
    };
    if (identity.entries.any(
          (entry) => bundle.manifest[entry.key] != entry.value,
        ) ||
        (bundle.obfuscationBytes != null) != manifest['obfuscate']) {
      fail('Dart symbol bundle does not match its artifact: ${file.path}');
    }
  }

  void checkNativeSymbolFiles(String directory) {
    final manifest = readJson(p.join(directory, 'hello.manifest.json'));
    checkDartSymbolFiles(directory, manifest);
    final symbols = manifest['native_debug_files'] as Map;
    if (manifest['native_debug_info'] != 'embedded-dwarf' ||
        symbols.isEmpty ||
        !symbols.entries.every(
          (e) => hashFile(p.join(directory, e.key as String)) == e.value,
        )) {
      fail('Missing or mismatched optimized native symbols: $directory');
    }
  }

  final libraries = <String, String>{};
  final androidDevice = options['android-device'] as String?;
  final androidSdk =
      Platform.environment['ANDROID_HOME'] ??
      Platform.environment['ANDROID_SDK_ROOT'] ??
      p.join(Platform.environment['HOME']!, 'Library/Android/sdk');
  final adb = [
    p.join(androidSdk, 'platform-tools/adb'),
    if (androidDevice != null) ...['-s', androidDevice],
  ];
  const remote = '/data/local/tmp/dm-acceptance';

  Future<String> androidRun(
    String file,
    List<String> arguments, {
    int expected = 0,
    String? contains,
  }) async {
    await run([...adb, 'shell', 'mkdir', '-p', remote]);
    final destination =
        '$remote/${p.basename(p.dirname(file))}-${p.basename(file)}';
    await run([...adb, 'push', file, destination]);
    await run([...adb, 'shell', 'chmod', '700', destination]);
    return run(
      [...adb, 'shell', destination, ...arguments],
      expected: expected,
      contains: contains,
    );
  }

  final targets = options['cross']
      ? ['macos-arm64', 'android-arm64', 'ios-arm64', 'ios-simulator-arm64']
      : ['macos-arm64'];
  for (final target in targets) {
    for (final mode in ['release', 'profile']) {
      final out = p.join(output, '$target-$mode');
      await compile(
        target,
        mode,
        out,
        extra: mode == 'profile'
            ? ['-obfuscate', '-debug-info', p.join(out, 'symbols')]
            : [],
      );
      libraries['$target-$mode'] = out;
      final manifest = readJson(p.join(out, 'dm_fixture.manifest.json'));
      if (hashFile(p.join(out, manifest['artifact'])) != manifest['sha256'] ||
          manifest['abi'] != 8 ||
          manifest['asserts'] != false ||
          manifest['native_debug_info'] != 'embedded-dwarf')
        fail('Invalid manifest or missing native DWARF: $out');
      checkDartSymbolFiles(out, manifest);
      print('PASS library $target/$mode');
      if (cachedResources == null && options['reuse-resources']) {
        cachedResources = Resources.open(executablePath: dm);
        ProcessSignal.sigint.watch().listen((_) {
          cachedResources?.close();
          exit(130);
        });
        ProcessSignal.sigterm.watch().listen((_) {
          cachedResources?.close();
          exit(143);
        });
      }
    }
  }
  final sysroot = (await run([
    '/usr/bin/xcrun',
    '--sdk',
    'macosx',
    '--show-sdk-path',
  ])).trim();
  final cc = (await run([
    '/usr/bin/xcrun',
    '--sdk',
    'macosx',
    '--find',
    'clang',
  ])).trim();
  final cxx = (await run([
    '/usr/bin/xcrun',
    '--sdk',
    'macosx',
    '--find',
    'clang++',
  ])).trim();
  final flags = ['-target', 'arm64-apple-macos14.0', '-isysroot', sysroot];
  final frameworks = [
    '-framework',
    'CoreFoundation',
    '-framework',
    'Foundation',
    '-framework',
    'Security',
    '-framework',
    'CoreServices',
  ];
  for (final mode in ['release', 'profile']) {
    final out = libraries['macos-arm64-$mode']!;
    final obj = p.join(out, 'multilib.o'), native = p.join(out, 'multilib');
    await run([
      cc,
      ...flags,
      '-std=c11',
      '-Wall',
      '-Wextra',
      '-Werror',
      '-I$out',
      '-c',
      p.join(root, 'native/test/multilib.c'),
      '-o',
      obj,
    ]);
    await run([
      cxx,
      ...flags,
      obj,
      p.join(out, 'libdm_fixture.a'),
      ...frameworks,
      '-o',
      native,
    ]);
    await run([native], contains: 'MULTILIB_PASS');
    await run(
      [native, '--service'],
      expected: mode == 'profile' ? 0 : 10,
      contains: mode == 'profile' ? 'VM_SERVICE_RPC_PASS' : null,
    );
  }
  if (options['cross']) {
    for (final target in [
      'ios-arm64',
      'ios-simulator-arm64',
      'android-arm64',
    ]) {
      final android = target == 'android-arm64';
      final sdk = target == 'ios-arm64' ? 'iphoneos' : 'iphonesimulator';
      final triple = android
          ? 'aarch64-linux-android24'
          : target == 'ios-arm64'
          ? 'arm64-apple-ios15.0'
          : 'arm64-apple-ios15.0-simulator';
      final ndk =
          Platform.environment['ANDROID_NDK_HOME'] ??
          Platform.environment['ANDROID_NDK_ROOT'] ??
          p.join(
            Platform.environment['HOME']!,
            'Library/Android/sdk/ndk/29.0.14206865',
          );
      final targetCc = android
          ? p.join(ndk, 'toolchains/llvm/prebuilt/darwin-x86_64/bin/clang')
          : cc;
      final targetCxx = android ? '$targetCc++' : cxx;
      final targetFlags = android
          ? ['--target=$triple', '-fPIC']
          : [
              '-target',
              triple,
              '-isysroot',
              (await run(['/usr/bin/xcrun', '--sdk', sdk, '--show-sdk-path']))
                  .trim(),
            ];
      for (final mode in ['release', 'profile']) {
        final out = libraries['$target-$mode']!;
        final obj = p.join(out, 'multilib.o'), native = p.join(out, 'multilib');
        await run([
          targetCc,
          ...targetFlags,
          '-std=c11',
          '-Wall',
          '-Wextra',
          '-Werror',
          '-I$out',
          '-c',
          p.join(root, 'native/test/multilib.c'),
          '-o',
          obj,
        ]);
        final manifest = readJson(p.join(out, 'dm_fixture.manifest.json'));
        await run([
          targetCxx,
          ...targetFlags,
          obj,
          p.join(out, 'libdm_fixture.a'),
          ...(manifest['system_link_flags'] as List).cast<String>(),
          '-o',
          native,
        ]);
        if (target == 'ios-simulator-arm64' &&
            options['ios-simulator'] != null) {
          await run([
            '/usr/bin/xcrun',
            'simctl',
            'spawn',
            '--arch=arm64',
            options['ios-simulator'],
            native,
          ], contains: 'MULTILIB_PASS');
          if (mode == 'profile')
            await run([
              '/usr/bin/xcrun',
              'simctl',
              'spawn',
              '--arch=arm64',
              options['ios-simulator'],
              native,
              '--service',
            ], contains: 'VM_SERVICE_RPC_PASS');
        }
        if (android && androidDevice != null) {
          await androidRun(native, [], contains: 'MULTILIB_PASS');
          await androidRun(
            native,
            ['--service'],
            expected: mode == 'profile' ? 0 : 10,
            contains: mode == 'profile' ? 'VM_SERVICE_RPC_PASS' : null,
          );
        }
        print('PASS final link $target/$mode');
      }
    }
    for (final mode in ['release', 'profile']) {
      await compile(
        'android-arm64',
        mode,
        p.join(output, 'android-bin-$mode'),
        executable: true,
      );
      print('PASS Android executables $mode (cross-linked)');
    }
    if (options['ios-simulator'] != null) {
      final simulatorFlags = [
        '-target',
        'arm64-apple-ios15.0-simulator',
        '-isysroot',
        (await run([
          '/usr/bin/xcrun',
          '--sdk',
          'iphonesimulator',
          '--show-sdk-path',
        ])).trim(),
      ];
      final ffiObject = p.join(output, 'ios-simulator-ffi.o'),
          ffiArchive = p.join(output, 'libios-simulator-ffi.a');
      await run([
        cc,
        ...simulatorFlags,
        '-c',
        p.join(root, 'native/test/ffi.c'),
        '-o',
        ffiObject,
      ]);
      await run([
        '/usr/bin/xcrun',
        'libtool',
        '-static',
        '-o',
        ffiArchive,
        ffiObject,
      ]);
      for (final mode in ['release', 'profile']) {
        final out = p.join(output, 'ios-simulator-ffi-$mode');
        await run([
          dm,
          'run',
          'build',
          '-buildmode',
          'c-archive',
          '-C',
          p.join(fixtures, 'ffi'),
          '-target',
          'ios-simulator-arm64',
          '-mode',
          mode,
          '-o',
          out,
          '-native-library',
          ffiArchive,
          '-export-symbol',
          'dm_test_add',
          '-export-symbol',
          'dm_test_callback',
        ]);
        final host = p.join(out, 'ffi_multilib.o'),
            executable = p.join(out, 'ffi_multilib');
        await run([
          cc,
          ...simulatorFlags,
          '-std=c11',
          '-Wall',
          '-Wextra',
          '-Werror',
          '-I$out',
          '-c',
          p.join(root, 'native/test/ffi_multilib.c'),
          '-o',
          host,
        ]);
        final manifest = readJson(p.join(out, 'dm_ffi_fixture.manifest.json'));
        await run([
          cxx,
          ...simulatorFlags,
          host,
          p.join(out, 'libdm_ffi_fixture.a'),
          ...(manifest['system_link_flags'] as List).cast<String>(),
          ...(manifest['ffi_link_flags'] as List).cast<String>(),
          '-o',
          executable,
        ]);
        await run([
          '/usr/bin/xcrun',
          'simctl',
          'spawn',
          '--arch=arm64',
          options['ios-simulator'],
          executable,
        ], contains: 'IOS_FFI_PASS');
      }
    }
    if (androidDevice != null) {
      final ndk =
          Platform.environment['ANDROID_NDK_HOME'] ??
          Platform.environment['ANDROID_NDK_ROOT'] ??
          p.join(androidSdk, 'ndk/29.0.14206865');
      final llvm = p.join(ndk, 'toolchains/llvm/prebuilt/darwin-x86_64/bin');
      final object = p.join(output, 'android-ffi.o'),
          archive = p.join(output, 'libandroid-ffi.a');
      await run([
        p.join(llvm, 'clang'),
        '--target=aarch64-linux-android24',
        '-fPIC',
        '-c',
        p.join(root, 'native/test/ffi.c'),
        '-o',
        object,
      ]);
      await run([p.join(llvm, 'llvm-ar'), 'rcs', archive, object]);
      for (final mode in ['release', 'profile']) {
        final out = p.join(output, 'android-ffi-$mode');
        await compile(
          'android-arm64',
          mode,
          out,
          executable: true,
          extra: [
            '-native-library',
            archive,
            '-export-symbol',
            'dm_test_add',
            '-export-symbol',
            'dm_test_callback',
            '-obfuscate',
            '-debug-info',
            p.join(out, 'symbols'),
          ],
        );
        final hello = p.join(out, 'hello');
        checkNativeSymbolFiles(out);
        final imageNotes = await run([
          p.join(llvm, 'llvm-readelf'),
          '-n',
          hello,
        ]);
        final nativeSymbols = p.join(out, 'symbols/native/hello.sym');
        final debugNotes = await run([
          p.join(llvm, 'llvm-readelf'),
          '-n',
          nativeSymbols,
        ]);
        final buildId = RegExp(r'Build ID: ([a-f0-9]+)');
        final imageId = buildId.firstMatch(imageNotes)?.group(1);
        if (imageId == null ||
            imageId != buildId.firstMatch(debugNotes)?.group(1))
          fail('ELF native symbol build ID mismatch');
        final names = await run([
          p.join(llvm, 'llvm-nm'),
          '--defined-only',
          '-n',
          nativeSymbols,
        ]);
        final address = RegExp(
          r'^([a-fA-F0-9]+)\s+[tT]\s+Dart_Initialize$',
          multiLine: true,
        ).firstMatch(names)?.group(1);
        if (address == null)
          fail('Missing Dart_Initialize native debug symbol');
        await run([
          p.join(llvm, 'llvm-symbolizer'),
          '--obj=$nativeSymbols',
          '0x$address',
        ], contains: 'dart_api_impl.cc');
        await androidRun(hello, ['--ffi'], contains: 'FFI_PASS');
        await androidRun(hello, ['alpha', '中文'], contains: 'LAST_TIMER');
        await androidRun(hello, ['--exit', '27'], expected: 27);
        await androidRun(
          hello,
          ['--exit-code', '23'],
          expected: 23,
          contains: 'LAST_TIMER',
        );
        await androidRun(
          hello,
          ['--fail'],
          expected: -1,
          contains: 'DM_EXPECTED_MAIN_ERROR',
        );
        await androidRun(
          hello,
          ['--unhandled'],
          expected: -1,
          contains: 'DM_EXPECTED_GLOBAL_ERROR',
        );
        await androidRun(
          p.join(out, 'maintenance'),
          [],
          contains: 'MAINTENANCE_PASS',
        );
      }
    }
  }
  final ffiObj = p.join(output, 'ffi.o'), ffiLib = p.join(output, 'libffi.a');
  await run([
    cc,
    ...flags,
    '-c',
    p.join(root, 'native/test/ffi.c'),
    '-o',
    ffiObj,
  ]);
  await run(['/usr/bin/xcrun', 'libtool', '-static', '-o', ffiLib, ffiObj]);
  for (final mode in ['release', 'profile']) {
    final out = p.join(output, 'bin-$mode');
    await compile(
      'macos-arm64',
      mode,
      out,
      executable: true,
      extra: [
        '-native-library',
        ffiLib,
        '-export-symbol',
        'dm_test_add',
        '-export-symbol',
        'dm_test_callback',
        '-obfuscate',
        '-debug-info',
        p.join(out, 'symbols'),
      ],
    );
    final hello = p.join(out, 'hello');
    checkNativeSymbolFiles(out);
    final imageUuid = await run([
      '/usr/bin/xcrun',
      'dwarfdump',
      '--uuid',
      hello,
    ]);
    final nativeSymbols = p.join(out, 'symbols/native/hello.dSYM');
    final debugUuid = await run([
      '/usr/bin/xcrun',
      'dwarfdump',
      '--uuid',
      nativeSymbols,
    ]);
    final uuid = RegExp(r'UUID: ([A-Fa-f0-9-]+)');
    final imageId = uuid.firstMatch(imageUuid)?.group(1);
    if (imageId == null || imageId != uuid.firstMatch(debugUuid)?.group(1))
      fail('Mach-O native symbol UUID mismatch');
    final dwarf = p.join(nativeSymbols, 'Contents/Resources/DWARF/hello');
    final names = await run(['/usr/bin/xcrun', 'nm', '-n', dwarf]);
    final address = RegExp(
      r'^([a-fA-F0-9]+)\s+[tT]\s+_Dart_Initialize$',
      multiLine: true,
    ).firstMatch(names)?.group(1);
    if (address == null) fail('Missing Dart_Initialize native debug symbol');
    await run([
      '/usr/bin/xcrun',
      'atos',
      '-arch',
      'arm64',
      '-o',
      dwarf,
      '0x$address',
    ], contains: 'dart_api_impl.cc');
    await run([hello, '--ffi'], contains: 'FFI_PASS');
    await run([hello, 'alpha', '中文'], contains: 'LAST_TIMER');
    await run([hello, '--exit', '27'], expected: 27);
    await run(
      [hello, '--exit-code', '23'],
      expected: 23,
      contains: 'LAST_TIMER',
    );
    await run(
      [hello, '--fail'],
      expected: -1,
      contains: 'DM_EXPECTED_MAIN_ERROR',
    );
    await run(
      [hello, '--unhandled'],
      expected: -1,
      contains: 'DM_EXPECTED_GLOBAL_ERROR',
    );
    await run([p.join(out, 'maintenance')], contains: 'MAINTENANCE_PASS');
    print('PASS executable/FFI/obfuscation $mode');
  }

  Future<void> negative(
    String name,
    String source,
    String declaration,
    String message, {
    bool config = true,
  }) async {
    final dir = Directory(p.join(output, 'negative', name))
      ..createSync(recursive: true);
    File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync(
      'name: negative\nenvironment:\n  sdk: ^3.14.0\n$declaration',
    );
    File(p.join(dir.path, 'api.dart')).writeAsStringSync(source);
    if (config) {
      saveJson(p.join(dir.path, 'package_config.json'), {
        'configVersion': 2,
        'packages': [
          {
            'name': 'negative',
            'rootUri': './',
            'packageUri': 'lib/',
            'languageVersion': '3.14',
          },
        ],
      });
    }
    await run(
      [
        dm,
        'run',
        'build',
        '-buildmode',
        'c-archive',
        '-C',
        dir.path,
        '-target',
        'macos-arm64',
        '-o',
        p.join(dir.path, 'out'),
      ],
      expected: -1,
      contains: message,
    );
  }

  const binding =
      'dart_mobile:\n  libraries:\n    - library: api.dart\n      exports:\n        call:\n          function: call\n';
  await negative(
    'named',
    'int call({int a = 0}) => a;\n',
    binding,
    'Named parameters are unsupported',
  );
  await negative(
    'object',
    'Object call() => Object();\n',
    binding,
    'Unsupported type',
  );
  await negative(
    'generic',
    'T call<T>(T value) => value;\n',
    binding,
    'Generic functions are unsupported',
  );
  await negative(
    'mirrors',
    "import 'dart:mirrors';\nint call() => reflect(1).hashCode;\n",
    binding,
    'mirrors',
  );
  final signatures = File(p.join(fixtures, 'signatures/invalid.dart'))
      .readAsStringSync();
  for (final entry in {
    'named': 'Named parameters are unsupported',
    'generic': 'Generic functions are unsupported',
    'unsupported': 'Unsupported type',
  }.entries) {
    await negative(
      'fixture-${entry.key}',
      signatures,
      binding.replaceAll('function: call', 'function: ${entry.key}'),
      entry.value,
    );
  }
  final indirect = Directory(p.join(output, 'negative', 'indirect-mirrors'))
    ..createSync(recursive: true);
  File(p.join(indirect.path, 'dependency.dart')).writeAsStringSync(
    "import 'dart:mirrors';\nint reflectValue() => reflect(1).hashCode;\n",
  );
  await negative(
    'indirect-mirrors',
    "import 'dependency.dart';\nint call() => reflectValue();\n",
    binding,
    'mirrors',
  );
  await negative(
    'no-package-config',
    'int call() => 1;\n',
    binding,
    'package_config.json',
    config: false,
  );
  await negative(
    'duplicate',
    'int call() => 1;\n',
    '${binding}    - library: api.dart\n      exports:\n        call:\n          function: call\n',
    'Duplicate route',
  );
  final hook = Directory(p.join(output, 'negative', 'hooks', 'hook'))
    ..createSync(recursive: true);
  File(p.join(hook.path, 'build.dart')).writeAsStringSync('void main() {}\n');
  await negative(
    'hooks',
    'int call() => 1;\n',
    binding,
    'Native Assets hooks are not supported',
  );
  await run(
    [
      dm,
      'run',
      'build',
      '-C',
      app,
      '-target',
      'ios-arm64',
      '-o',
      p.join(output, 'ios-bin-rejected'),
      '-buildmode',
      'exe',
    ],
    expected: -1,
    contains: '-buildmode exe supports only',
  );
  final business = p.join(output, 'business');
  await run([
    dm,
    'run',
    'build',
    '-buildmode',
    'c-archive',
    '-C',
    p.join(fixtures, 'business'),
    '-target',
    'macos-arm64',
    '-o',
    business,
  ]);
  final checks = p.join(business, 'checks');
  await run([
    cc,
    ...flags,
    '-std=c11',
    '-Wall',
    '-Wextra',
    '-Werror',
    '-I$business',
    '-c',
    p.join(root, 'native/test/checks.c'),
    '-o',
    '$checks.o',
  ]);
  await run([
    cxx,
    ...flags,
    '$checks.o',
    p.join(business, 'libbusiness.a'),
    ...frameworks,
    '-o',
    checks,
  ]);
  await run([checks], contains: 'DM_C_SDK_CHECKS=0');
  // Former host-loop demonstration is now an asserting regression test.
  final typed = p.join(business, 'typed_calls');
  await run([
    cc,
    ...flags,
    '-std=c11',
    '-Wall',
    '-Wextra',
    '-Werror',
    '-I$business',
    '-c',
    p.join(root, 'native/test/typed_calls.c'),
    '-o',
    '$typed.o',
  ]);
  await run([
    cxx,
    ...flags,
    '$typed.o',
    p.join(business, 'libbusiness.a'),
    ...frameworks,
    '-o',
    typed,
  ]);
  await run([typed], contains: 'DM_TYPED_CALLS_PASS');
  await run([
    cc,
    ...flags,
    '-std=c11',
    '-Wall',
    '-Wextra',
    '-Werror',
    '-I$business',
    '-fsyntax-only',
    p.join(root, 'native/test/header.c'),
  ]);
  final standalone = p.join(output, 'business-bin');
  await run([
    dm,
    'run',
    'build',
    '-C',
    p.join(fixtures, 'business'),
    '-target',
    'macos-arm64',
    '-o',
    standalone,
    '-buildmode',
    'exe',
  ]);
  await run([
    p.join(standalone, 'business'),
    'test',
  ], contains: 'DM_MAIN_TIMER_DONE');
  // Both former reflection probes are rejected by the final executable build.
  final reflection = p.join(fixtures, 'reflection');
  Directory(p.join(reflection, 'bin')).createSync();
  for (final name in ['reflection_rejected', 'reflection_indirect']) {
    File(p.join(reflection, '$name.dart'))
        .copySync(p.join(reflection, 'bin/$name.dart'));
  }
  for (final entry in {
    'direct': 'reflection_rejected',
    'indirect': 'reflection_indirect',
  }.entries) {
    saveJson(p.join(reflection, 'pubspec.yaml'), {
      'name': 'reflection_probe',
      'environment': {'sdk': '^3.14.0'},
      'executables': {entry.key: entry.value},
    });
    await run([dm, 'dart', 'pub', 'get', '--offline'], cwd: reflection);
    await run(
      [
        dm,
        'run',
        'build',
        '-C',
        reflection,
        '-target',
        'macos-arm64',
        '-o',
        p.join(output, 'reflection-${entry.key}'),
        '-buildmode',
        'exe',
      ],
      expected: -1,
      contains: 'mirrors',
    );
  }
  if (options['ios-simulator'] != null) {
    final simulatorBusiness = p.join(output, 'simulator-business');
    await run([
      dm,
      'run',
      'build',
      '-buildmode',
      'c-archive',
      '-C',
      p.join(fixtures, 'business'),
      '-target',
      'ios-simulator-arm64',
      '-o',
      simulatorBusiness,
    ]);
    final simulatorFlags = [
      '-target',
      'arm64-apple-ios15.0-simulator',
      '-isysroot',
      (await run([
        '/usr/bin/xcrun',
        '--sdk',
        'iphonesimulator',
        '--show-sdk-path',
      ])).trim(),
    ];
    final native = p.join(simulatorBusiness, 'checks');
    await run([
      cc,
      ...simulatorFlags,
      '-std=c11',
      '-Wall',
      '-Wextra',
      '-Werror',
      '-I$simulatorBusiness',
      '-c',
      p.join(root, 'native/test/checks.c'),
      '-o',
      '$native.o',
    ]);
    await run([
      cxx,
      ...simulatorFlags,
      '$native.o',
      p.join(simulatorBusiness, 'libbusiness.a'),
      '-framework',
      'CoreFoundation',
      '-framework',
      'Foundation',
      '-framework',
      'Security',
      '-o',
      native,
    ]);
    await run([
      '/usr/bin/xcrun',
      'simctl',
      'spawn',
      '--arch=arm64',
      options['ios-simulator'],
      native,
    ], contains: 'DM_C_SDK_CHECKS=0');
  }
  cachedResources?.close();
  saveJson(p.join(output, 'verification.json'), {
    'dm_sha256': dmHash,
    'complete': true,
    'resource_reuse': options['reuse-resources'],
    'checks': records,
  });
  print('DM_ACCEPTANCE_PASS ${records.length} commands');
  exit(0);
}
