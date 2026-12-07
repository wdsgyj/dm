// Verify statically linked commands while sandboxing out SDK helper execution.
import 'dart:convert';

import 'support.dart' show projectRoot;

import 'verify_aot_test.dart' as aot_test;
import 'verify_dartdev.dart' as dartdev;
import 'verify_services.dart' as services;
import 'verify_jit_capabilities.dart' as jit_capabilities;
import 'verify_frontend.dart' as frontend;
import 'verify_cli_bundles.dart' as cli_bundles;
import 'verify_cli_root_package.dart' as cli_root_package;
import 'verify_run_analyze.dart' as run_analyze;
import 'verify_compile.dart' as compile;
import 'verify_compile_options.dart' as compile_options;
import 'verify_dart_driver.dart' as dart_driver;
import 'verify_tool_details.dart' as tool_details;
import 'verify_original_baselines.dart' as original_baselines;
import 'verify_native_targets.dart' as native_targets;
import 'verify_compile_contract.dart' as compile_contract;
import 'verify_aot_assertions.dart' as aot_assertions;
import 'verify_native_assets.dart' as native_assets;
import 'verify_gen_kernel_batch.dart' as gen_kernel_batch;
import 'verify_wasm_sdk_options.dart' as wasm_sdk_options;
import 'verify_wasm_tool_behavior.dart' as wasm_tool_behavior;
import 'verify_snapshot_vm_options.dart' as snapshot_vm_options;
import 'verify_build.dart' as build_cli;
import 'verify_build_api.dart' as build_api;
import 'verify_build_analysis.dart' as build_analysis;
import 'verify_exe_compatibility.dart' as exe_compatibility;
import 'verify_runtime_initialization.dart' as runtime_initialization;
import 'verify_android_toolchain.dart' as android_toolchain;
import 'verify_help.dart' as help;
import 'verify_command_aliases.dart' as aliases;
import 'verify_symbolize.dart' as symbolize;
import 'verify_kernel_pipeline.dart' as kernel_pipeline;
import 'verify_pipeline_options.dart' as pipeline_options;
import 'verify_constant_obfuscation.dart' as constant_obfuscation;
import 'verify_process_paths.dart' as process_paths;

import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';
import 'package:dm/src/tool_wrappers.dart';
import 'package:dm/src/resources.dart';

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption('dm', mandatory: true)
    ..addOption('out', mandatory: true);
  final options = parser.parse(arguments);
  final out = Directory(options['out']).absolute.path;
  if (Directory(out).existsSync()) fail('Output exists: $out');
  Directory(out).createSync(recursive: true);
  final originalDm = File(options['dm']).absolute.path;
  final dm = p.join(out, 'dm');
  Link(dm).createSync(originalDm);
  final resources = Resources.open(executablePath: originalDm);
  final platform = resources.path('platform/vm_platform_product.dill');
  final dmHash = hashFile(dm);
  // The SDK executable is already runnable; chmod here would follow the symlink.
  final sandbox = p.join(out, 'no-sdk-tool-exec.sb');
  File(sandbox).writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');
  final checks = <Map<String, dynamic>>[];

  Future<String> run(
    List<String> command, {
    int expected = 0,
    String? contains,
    String? input,
    bool samePid = false,
    String? cwd,
  }) async {
    final process = await Process.start('/usr/bin/sandbox-exec', [
      '-f',
      sandbox,
      ...command,
    ], workingDirectory: cwd ?? out);
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    if (input != null) process.stdin.write(input);
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(minutes: 3),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final output = '${await stdoutFuture}${await stderrFuture}';
    final passed =
        code == expected &&
        (contains == null || output.contains(contains)) &&
        (!samePid || output.contains('PID=${process.pid}'));
    final log = '${checks.length.toString().padLeft(3, '0')}.log';
    File(p.join(out, log)).writeAsStringSync(output);
    checks.add({
      'command': command,
      'exit_code': code,
      'expected': expected,
      'passed': passed,
      'log': log,
      'pid': process.pid,
      'assert_same_pid': samePid,
    });
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': dmHash,
      'checks': checks,
    });
    if (!passed)
      fail('Native command check failed: $command (exit $code)\n$output');
    return output;
  }

  await run([dm, '--help'], contains: 'dm run <command>');
  await run([dm, 'run', '--help'], contains: 'dmr');
  await run([dm, 'run', 'build', '-help'], contains: '-buildmode');
  await dart_driver.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'dart_driver'),
  ]);
  await frontend.main(['--dm', originalDm, '--out', p.join(out, 'frontend')]);
  await help.main(['--dm', originalDm, '--out', p.join(out, 'help')]);
  await original_baselines.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'original-baselines'),
  ]);
  await aliases.main(['--dm', originalDm, '--out', p.join(out, 'aliases')]);
  await symbolize.main(['--dm', originalDm, '--out', p.join(out, 'symbolize')]);
  for (final command in ['compile', 'pub', 'format', 'analyze']) {
    await run([dm, command, '--help'], expected: 1, contains: 'Unknown tool');
  }
  await run(
    [dm, 'run', 'compile', '-help'],
    expected: 1,
    contains: 'Unknown dmr command',
  );
  await run(
    [dm, 'run', 'script.dart'],
    expected: 1,
    contains: 'Unknown dmr command',
  );
  await run([dm, 'dart', '--help'], contains: 'Usage: dart');
  await run(
    [dm, 'dart', 'compile', 'wasm', '--unknown-compiler-option'],
    expected: 64,
    contains: 'Could not find an option',
  );
  for (final target in [
    'macos-arm64',
    'android-arm64',
    'ios-arm64',
    'ios-simulator-arm64',
    'ohos-arm64',
  ]) {
    for (final mode in ['release', 'profile']) {
      await run([
        dm,
        'run',
        'gen_snapshot',
        '--target',
        target,
        '--runtime-mode=$mode',
        '--version',
      ], contains: 'Dart SDK version: 3.14.2');
    }
  }
  await run(
    [dm, 'run', 'gen_snapshot', '--target=windows-arm64', '--version'],
    expected: 64,
    contains: 'unsupported target/mode',
  );
  await run(
    [dm, 'run', 'gen_snapshot', '--runtime-mode=debug', '--version'],
    expected: 64,
    contains: 'unsupported target/mode',
  );
  await run(
    [dm, 'run', 'gen_snapshot', '--target'],
    expected: 64,
    contains: 'missing selector value',
  );
  await run([
    dm,
    'run',
    'gen_snapshot',
    '--help',
  ], contains: 'ios-simulator-arm64');
  final legacyHelp = await run([dm, 'gen_snapshot', '--help']);
  if (legacyHelp.contains('dmr gen_snapshot') ||
      legacyHelp.contains('--runtime-mode') ||
      legacyHelp.contains('ios-simulator-arm64'))
    fail('Legacy help includes dm selectors');
  await run([
    dm,
    'gen_snapshot',
    '--version',
  ], contains: 'Dart SDK version: 3.14.2');
  for (final selector in [
    '--target=windows-arm64',
    '--runtime-mode=debug',
    '--target',
  ]) {
    await run(
      [dm, 'gen_snapshot', selector],
      expected: 255,
      contains: 'At least one input is required',
    );
  }
  await run([
    dm,
    'dartaotruntime',
    '--version',
  ], contains: 'Dart SDK version: 3.14.2');
  await run([dm, 'wasm-opt', '--version'], contains: 'wasm-opt version 133');
  await run([dm, 'dartvm', '--version'], contains: 'Dart SDK version: 3.14.2');
  // Official dartdev embeds Pub without its standalone --version flag.
  await run(
    [dm, 'dart', 'pub', '--version'],
    expected: 64,
    contains: 'Missing subcommand',
  );
  final empty = Directory.systemTemp.createTempSync('dm-pub-no-project-');
  try {
    await run(
      [dm, 'dart', 'pub', 'get', '--offline'],
      expected: 66,
      contains: 'pubspec.yaml',
      cwd: empty.path,
    );
  } finally {
    empty.deleteSync();
  }
  File(
    p.join(out, 'pubspec.yaml'),
  ).writeAsStringSync('name: direct_tool_test\nenvironment:\n  sdk: ^3.14.0\n');
  await run([
    dm,
    'dart',
    'pub',
    'get',
    '--offline',
  ], contains: 'Got dependencies!');
  final source = p.join(out, 'main.dart');
  File(source).writeAsStringSync(
    "import 'dart:io';\nFuture<void> main(List<String> args) async { print('PID=\$pid'); print(args); print(stdin.readLineSync()); await Future<void>.delayed(const Duration(milliseconds: 5)); exitCode = args.isEmpty ? 0 : int.parse(args.first); }\n",
  );
  await run(
    [dm, 'dart', 'format', '--output=none', '--set-exit-if-changed', source],
    expected: 1,
    contains: 'Formatted',
  );
  await run([dm, 'dart', 'format', source], contains: 'Formatted');
  await run([dm, 'dart', 'analyze', source], contains: 'No issues found!');
  await run(
    [dm, 'dart', 'run', source, '23', '中文'],
    expected: 23,
    contains: 'stdin-direct',
    input: 'stdin-direct\n',
    samePid: true,
  );
  await run(
    [
      dm,
      'dart',
      source,
      '0',
      '-bin',
      '--target=android-arm64',
      '',
      'space value',
      '中文',
    ],
    contains: '-bin, --target=android-arm64, , space value, 中文',
    input: 'raw-arguments\n',
    samePid: true,
  );
  await run(
    [dm, 'dartvm', source],
    input: 'vm-input\n',
    contains: 'vm-input',
    samePid: true,
  );
  final definitions = p.join(out, 'definitions.dart');
  File(definitions).writeAsStringSync(
    "void main() { print(const String.fromEnvironment('DM_OPTION')); }\n",
  );
  await run(
    [dm, 'dart', '-DDM_OPTION=global-value', definitions],
    contains: 'global-value',
    samePid: false,
  );
  // The locked native driver forwards bare --define/--packages to the JIT,
  // which rejects them. Keep the same boundary as verify_dart_driver and
  // verify_run_analyze; only the equals spelling is a successful run here.
  await run(
    [
      dm,
      'dart',
      'run',
      '--define',
      'DM_OPTION=separate value',
      '--packages',
      p.join(out, '.dart_tool/package_config.json'),
      definitions,
    ],
    expected: 255,
    contains: 'Unrecognized flags: define',
  );
  await run(
    [
      dm,
      'dart',
      'run',
      '--packages',
      p.join(out, '.dart_tool/package_config.json'),
      definitions,
    ],
    expected: 255,
    contains: 'Unrecognized flags: packages',
  );
  await run([
    dm,
    'dart',
    'run',
    '--define=DM_OPTION=separate value',
    '--packages=${p.join(out, '.dart_tool/package_config.json')}',
    definitions,
  ], contains: 'separate value');
  final aotKernel = p.join(out, 'aot.dill');
  final aot = p.join(out, 'program.aot');
  await run([
    dm,
    'gen_kernel',
    '--platform',
    platform,
    '--aot',
    '--no-support-mirrors',
    '--target-os=macos',
    '-Ddart.vm.product=true',
    '-o',
    aotKernel,
    source,
  ]);
  await run([
    dm,
    'gen_snapshot',
    '--snapshot_kind=app-aot-elf',
    '--elf=$aot',
    aotKernel,
  ]);
  await run(
    [dm, 'dartaotruntime', aot],
    input: 'aot-input\n',
    contains: 'aot-input',
    samePid: true,
  );
  // Even valid dm selectors must reach upstream unchanged on the legacy route.
  for (final selector in ['--target=macos-arm64', '--runtime-mode=release']) {
    await run(
      [
        dm,
        'gen_snapshot',
        selector,
        '--snapshot_kind=app-aot-elf',
        '--elf=${p.join(out, 'invalid-selector.aot')}',
        aotKernel,
      ],
      expected: 255,
      contains: 'Setting VM flags failed: Unrecognized flags:',
    );
  }
  final wat = p.join(out, 'input.wat'), wasm = p.join(out, 'output.wasm');
  File(wat).writeAsStringSync(
    '(module (func (export "answer") (result i32) i32.const 42))\n',
  );
  await run([dm, 'wasm-opt', wat, '-O1', '-o', wasm]);
  if (File(wasm).readAsBytesSync().take(4).join(',') != '0,97,115,109')
    fail('Invalid optimized Wasm');
  final webSource = p.join(out, 'web.dart');
  File(webSource).writeAsStringSync("void main() { print('DM_WEB_PASS'); }\n");
  final js = p.join(out, 'web.js');
  await run([dm, 'dart', 'compile', 'js', '-o', js, webSource]);
  if (!File(js).readAsStringSync().contains('DM_WEB_PASS'))
    fail('Missing Dart JS output');
  // Top-level --verbose is consumed by the original native driver. Ask the
  // original HelpCommand for verbose help to expose hidden compiler options.
  final wasmHelp = await run([
    dm,
    'dart',
    '--verbose',
    'compile',
    'wasm',
    '--help',
  ], contains: 'Usage: dart compile wasm');
  if (wasmHelp.contains('--extra-compiler-option'))
    fail('Native --verbose leaked into Dartdev help');
  await run([
    dm,
    'dart',
    'help',
    '-v',
    'compile',
    'wasm',
  ], contains: '--extra-compiler-option');
  await run([
    dm,
    'dart',
    'compile',
    'wasm',
    '-O0',
    '--no-source-maps',
    '-o',
    p.join(out, 'standard.wasm'),
    webSource,
  ]);
  if (!File(p.join(out, 'standard.wasm')).existsSync())
    fail('Standard Dart Wasm CLI did not produce output');
  final webWasm = p.join(out, 'web.wasm');
  await run([
    dm,
    'dart2wasm',
    '--phases=cfe,tfa,codegen,opt',
    '--save-unopt',
    webSource,
    webWasm,
  ]);
  if (File(webWasm).readAsBytesSync().take(4).join(',') != '0,97,115,109' ||
      !File(p.join(out, 'web.unopt.wasm')).existsSync())
    fail('Missing optimized Dart Wasm output');
  // Two deferred modules require successful native optimization to return to
  // Dart and invoke the same statically linked optimizer again in this process.
  File(p.join(out, 'deferred.dart'))
      .writeAsStringSync("int answer() => int.parse('42');\n");
  File(p.join(out, 'multi.dart')).writeAsStringSync(
    "import 'deferred.dart' deferred as deferredLib;\nFuture<void> main() async { await deferredLib.loadLibrary(); print(deferredLib.answer()); }\n",
  );
  await run([
    dm,
    'dart2wasm',
    '--enable-deferred-loading',
    '--phases=cfe,tfa,codegen,opt',
    p.join(out, 'multi.dart'),
    p.join(out, 'multi.wasm'),
  ]);
  if (Directory(out)
          .listSync()
          .whereType<File>()
          .where(
            (f) =>
                p.basename(f.path).startsWith('multi') &&
                f.path.endsWith('.wasm'),
          )
          .length <
      2) {
    fail('Expected multiple optimized Wasm modules');
  }
  final bin = p.join(out, 'SDK wrappers with spaces');
  Directory(bin).createSync();
  Link(p.join(bin, 'dm')).createSync(dm);
  await writeToolWrappers(bin);
  for (final tool in [
    'dart',
    'dartvm',
    'dartaotruntime',
    'utils/gen_snapshot',
    'utils/wasm-opt',
  ]) {
    // Invoke shell explicitly: the sandbox intentionally denies exec of these
    // basenames. The script itself then execs only the adjacent dm.
    await run([
      '/bin/sh',
      p.join(bin, tool),
      '--version',
    ], contains: tool.endsWith('wasm-opt') ? 'wasm-opt version 133' : '3.14.2');
  }
  await run([
    '/bin/sh',
    p.join(bin, 'dmr'),
    '--help',
  ], contains: 'dmr <command>');
  await run([
    '/bin/sh',
    p.join(bin, 'dmr'),
    'build',
    '-help',
  ], contains: '-buildmode');
  await run([
    '/bin/sh',
    p.join(bin, 'dmr'),
    'gen_snapshot',
    '--target=android-arm64',
    '--runtime-mode=profile',
    '--version',
  ], contains: 'Dart SDK version: 3.14.2');
  final selectedAot = p.join(out, 'selected.aot');
  await run([
    '/bin/sh',
    p.join(bin, 'dmr'),
    'gen_snapshot',
    '--target=macos-arm64',
    '--runtime-mode=release',
    '--snapshot_kind=app-aot-elf',
    '--elf=$selectedAot',
    aotKernel,
  ]);
  await run(
    [dm, 'dartaotruntime', selectedAot],
    input: 'selected-input\n',
    contains: 'selected-input',
    samePid: true,
  );
  final legacyError = await run(
    [dm, 'gen_snapshot', '--target=android-arm64'],
    expected: 255,
    contains: 'At least one input is required',
  );
  final wrappedError = await run(
    ['/bin/sh', p.join(bin, 'utils/gen_snapshot'), '--target=android-arm64'],
    expected: 255,
    contains: 'At least one input is required',
  );
  if (legacyError != wrappedError)
    fail('Legacy wrapper changed upstream error output');
  // Verify every shell wrapper preserves argv, including empty arguments and
  // shell metacharacters, using an adjacent recording dispatcher.
  final recorder = p.join(out, 'Argument forwarding with spaces');
  Directory(recorder).createSync();
  File(p.join(recorder, 'dm')).writeAsStringSync(r'''#!/bin/sh
printf '%s\0' "$@"
''');
  await Process.run('/bin/chmod', ['755', p.join(recorder, 'dm')]);
  await writeToolWrappers(recorder);
  const originalArguments = [
    '--help',
    '-bin',
    '--target=x',
    '--',
    '',
    'space value',
    '中文',
    r'$(false)',
    r'$HOME',
    '"quoted"',
    'line\nbreak',
  ];
  for (final entry in {
    'dart': 'dart',
    'dmr': 'run',
    'dartvm': 'dartvm',
    'dartaotruntime': 'dartaotruntime',
    'utils/gen_snapshot': 'gen_snapshot',
    'utils/gen_kernel': 'gen_kernel',
    'utils/wasm-opt': 'wasm-opt',
  }.entries) {
    final result = await Process.run('/bin/sh', [
      p.join(recorder, entry.key),
      ...originalArguments,
    ]);
    if (result.exitCode != 0 ||
        result.stdout !=
            '${[entry.value, ...originalArguments].join('\u0000')}\u0000') {
      fail('Wrapper changed original arguments: ${entry.key}');
    }
  }
  for (final entry in {
    'dart': 'dart',
    'dartvm': 'dartvm',
    'dartaotruntime': 'dartaotruntime',
    'utils/gen_snapshot': 'gen_snapshot',
    'utils/wasm-opt': 'wasm-opt',
  }.entries) {
    final direct = await run([dm, entry.value, '--help']);
    final wrapped = await run(['/bin/sh', p.join(bin, entry.key), '--help']);
    if (direct != wrapped)
      fail('Wrapper help differs from direct tool invocation: ${entry.key}');
  }
  final wrappedKernel = p.join(out, 'wrapped.dill');
  await run([
    '/bin/sh',
    p.join(bin, 'utils/gen_kernel'),
    '--platform',
    platform,
    '--aot',
    '--no-support-mirrors',
    '--target-os=macos',
    '-Ddart.vm.product=true',
    '-o',
    wrappedKernel,
    source,
  ]);
  if (!File(wrappedKernel).existsSync() ||
      File(wrappedKernel).lengthSync() == 0)
    fail('gen_kernel wrapper did not produce Kernel');
  final symbols = await run(['/usr/bin/xcrun', 'nm', '-gU', dm]);
  for (final name in [
    'dm_dartvm_main',
    'dm_gen_snapshot_macos_release',
    'dm_wasm_opt_main',
  ]) {
    if (!symbols.contains('_$name')) fail('Missing public native entry: $name');
  }
  await build_cli.main(['--dm', dm, '--out', p.join(out, 'build-cli')]);
  await process_paths.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'process-paths'),
  ]);
  await android_toolchain.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'android-toolchain'),
  ]);
  await kernel_pipeline.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'kernel-pipeline'),
  ]);
  await pipeline_options.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'pipeline-options'),
  ]);
  await constant_obfuscation.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'constant-obfuscation'),
  ]);
  await build_api.main([
    '--resources',
    resources.root,
    '--out',
    p.join(out, 'build-api'),
  ]);
  await runtime_initialization.main([
    '--resources',
    resources.root,
    '--out',
    p.join(out, 'runtime-initialization'),
  ]);
  await run([
    'python3',
    '-B',
    p.join(projectRoot, 'test/verify_extension_api.py'),
    '--dm',
    originalDm,
    '--resources',
    resources.root,
    '--out',
    p.join(out, 'extension-api'),
  ]);
  await build_analysis.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'build-analysis'),
  ]);
  await exe_compatibility.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'exe-compatibility'),
  ]);
  await compile.main(['--dm', originalDm, '--out', p.join(out, 'compile')]);
  await compile_options.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'compile-options'),
  ]);
  await tool_details.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'tool-details'),
  ]);
  await native_targets.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'native-targets'),
  ]);
  await compile_contract.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'compile-contract'),
  ]);
  await native_assets.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'native-assets'),
  ]);
  await cli_root_package.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'cli-root-package'),
  ]);
  await gen_kernel_batch.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'gen-kernel-batch'),
  ]);
  await wasm_sdk_options.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'wasm-sdk-options'),
  ]);
  await wasm_tool_behavior.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'wasm-tool-behavior'),
  ]);
  await snapshot_vm_options.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'snapshot-vm-options'),
  ]);
  await aot_assertions.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'aot-assertions'),
  ]);
  await dartdev.main(['--dm', originalDm, '--out', p.join(out, 'dartdev')]);
  await aot_test.main(['--dm', originalDm, '--out', p.join(out, 'aot-test')]);
  await jit_capabilities.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'jit-capabilities'),
  ]);
  await services.main(['--dm', originalDm, '--out', p.join(out, 'services')]);
  await run_analyze.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'run-analyze'),
  ]);
  await cli_bundles.main([
    '--dm',
    originalDm,
    '--out',
    p.join(out, 'cli-bundles'),
  ]);
  final originalBaseline = readJson(
    p.join(out, 'original-baselines/verification.json'),
  );
  final aliasResults = readJson(p.join(out, 'aliases/verification.json'));
  if (originalBaseline['complete'] != true ||
      originalBaseline['baseline_kind'] != 'locked-unpatched-source' ||
      aliasResults['baseline_kind'] != 'alias-consistency-and-dm-product') {
    fail('Original source and alias evidence must remain distinct');
  }
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': dmHash,
    'compatibility_scope': 'Scoped locked-source comparisons and artifact/product tests; no independent official SDK binary equivalence',
    'run_analyze': readJson(p.join(out, 'run-analyze/verification.json')),
    'aot_test': readJson(p.join(out, 'aot-test/verification.json')),
    'jit_capabilities': readJson(
      p.join(out, 'jit-capabilities/verification.json'),
    ),
    'services': readJson(p.join(out, 'services/verification.json')),
    'cli_bundles': readJson(p.join(out, 'cli-bundles/verification.json')),
    'sandbox': 'network denied and SDK executable tool names denied',
    'compile': readJson(p.join(out, 'compile/verification.json')),
    'compile_options': readJson(
      p.join(out, 'compile-options/verification.json'),
    ),
    'tool_details': readJson(p.join(out, 'tool-details/verification.json')),
    'native_targets': readJson(p.join(out, 'native-targets/verification.json')),
    'compile_contract': readJson(
      p.join(out, 'compile-contract/verification.json'),
    ),
    'native_assets': readJson(p.join(out, 'native-assets/verification.json')),
    'cli_root_package': readJson(
      p.join(out, 'cli-root-package/verification.json'),
    ),
    'gen_kernel_batch': readJson(
      p.join(out, 'gen-kernel-batch/verification.json'),
    ),
    'wasm_sdk_options': readJson(
      p.join(out, 'wasm-sdk-options/verification.json'),
    ),
    'wasm_tool_behavior': readJson(
      p.join(out, 'wasm-tool-behavior/verification.json'),
    ),
    'snapshot_vm_options': readJson(
      p.join(out, 'snapshot-vm-options/verification.json'),
    ),
    'aot_assertions': readJson(p.join(out, 'aot-assertions/verification.json')),
    'dartdev': readJson(p.join(out, 'dartdev/verification.json')),
    'build_cli': readJson(p.join(out, 'build-cli/verification.json')),
    'process_paths': readJson(p.join(out, 'process-paths/verification.json')),
    'android_toolchain': readJson(
      p.join(out, 'android-toolchain/verification.json'),
    ),
    'help': readJson(p.join(out, 'help/verification.json')),
    'original_baselines': readJson(
      p.join(out, 'original-baselines/verification.json'),
    ),
    'aliases': readJson(p.join(out, 'aliases/verification.json')),
    'kernel_pipeline': readJson(
      p.join(out, 'kernel-pipeline/verification.json'),
    ),
    'pipeline_options': readJson(
      p.join(out, 'pipeline-options/verification.json'),
    ),
    'constant_obfuscation': readJson(
      p.join(out, 'constant-obfuscation/verification.json'),
    ),
    'symbolize': readJson(p.join(out, 'symbolize/verification.json')),
    'build_analysis': readJson(p.join(out, 'build-analysis/verification.json')),
    'exe_compatibility': readJson(
      p.join(out, 'exe-compatibility/verification.json'),
    ),
    'runtime_initialization': readJson(
      p.join(out, 'runtime-initialization/verification.json'),
    ),
    'wrapper_argument_preservation': {
      'passed': true,
      'wrappers': 7,
      'arguments_per_wrapper': originalArguments.length,
    },
    'checks': checks,
  });
  print('DM_INPROCESS_TOOLS_PASS ${checks.length} commands');
  resources.close();
}
