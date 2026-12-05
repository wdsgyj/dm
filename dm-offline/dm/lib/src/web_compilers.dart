import 'dart:io';

import 'package:args/args.dart';
import 'package:dartdev/src/experiments.dart';
import 'package:path/path.dart' as p;
import 'package:dartdev/src/commands/compile.dart' show checkFile;
import 'package:compiler/src/dart2js.dart' as js;
import 'package:dev_compiler/ddc.dart' as ddc;
import 'package:dev_compiler/src/command/command.dart' as ddc_command;
import 'package:dart2wasm/dart2wasm.dart' as wasm;
import 'package:dart2wasm/generate_wasm.dart' as wasm_generate;
import 'package:dart2wasm/io_util.dart' as wasm_io;
import 'package:front_end/src/api_prototype/standard_file_system.dart';

import 'native_commands.dart';
import 'resources.dart';

Future<int> compileJs(
  List<String> arguments,
  Resources resources, {
  bool dartCli = false,
}) async {
  await js.main([
    '--libraries-spec=${resources.path('dart-sdk/lib/libraries.json')}',
    if (dartCli) ...['--cfe-invocation-modes=compile', '--invoker=dart_cli'],
    '--platform-binaries=${resources.path('dart-sdk/lib/_internal')}/',
    ...arguments,
  ]);
  return exitCode;
}

Future<int> compileDdc(List<String> arguments, Resources resources) async {
  // Relocate discovery, not user options: explicit summaries infer their own
  // libraries.json, --compile-sdk skips the summary, and worker/@file requests
  // must make the same choices as one-shot invocations.
  ddc_command.embeddedSdkPath = resources.path('dart-sdk');
  try {
    await ddc.internalMain(arguments);
  } catch (error, stack) {
    // The original DDC snapshot runs outside Dartdev's exception handler.
    // Keep its uncaught-error exit policy at this linked execution boundary.
    stderr.writeln('Unhandled exception:\n$error\n$stack');
    return 255;
  } finally {
    ddc_command.embeddedSdkPath = null;
  }
  return exitCode;
}

Future<int> compileWasm(List<String> arguments, Resources resources) async {
  final options = wasm.parseArguments(
    wasmArgumentsWithDefaultPlatform(
      arguments,
      resources.path('dart-sdk/lib/_internal/dart2wasm_platform.dill'),
    ),
  );
  // Keep upstream logging, diagnostics, exit codes, module scheduling and
  // source-map handling. Only the default optimizer execution is linked.
  try {
    return await wasm_generate.generateWasm(
      options,
      errorPrinter: stderr.writeln,
      ioManager: wasm_io.CompilerPhaseInputOutputManager(
        StandardFileSystem.instance,
        options,
        processRunner: options.wasmOptPath == null
            ? (_, args) async => ProcessResult(
                pid,
                NativeCommands.call('dm_wasm_opt_main', [
                  'dm wasm-opt',
                  ...args,
                ]),
                '',
                '',
              )
            : null,
      ),
    );
  } catch (error, stack) {
    // Upstream dart2wasm leaves optimizer/IO exceptions uncaught. Preserve its
    // terminal diagnostic and exit code instead of the dm command's catch.
    stderr.writeln('Unhandled exception:\n$error\n$stack');
    return 255;
  }
}

// SDK relocation supplies a default only when neither upstream alternative is
// present. Use the upstream option declarations so values and `--` boundaries
// cannot be mistaken for compiler options by a string-prefix scan.
List<String> wasmArgumentsWithDefaultPlatform(
  List<String> arguments,
  String platform,
) {
  final parser = ArgParser();
  for (final option in wasm.options) {
    option.applyToParser(parser);
  }
  try {
    final parsed = parser.parse(arguments);
    if (!parsed.wasParsed('platform') && !parsed.wasParsed('libraries-spec')) {
      return ['--platform=$platform', ...arguments];
    }
  } on FormatException {
    // Let the original parser own invalid-option/value diagnostics and exit.
  }
  return arguments;
}

// dart compile wasm has a different public CLI from the lower-level dart2wasm
// tool. Keep that interface at the Dart boundary; direct dm dart2wasm calls use
// the upstream compiler parser without translation.
Future<int> compileWasmCli(
  ArgResults args,
  Resources resources, {
  required bool verbose,
  required Never Function(String) usageError,
}) async {
  if (args.rest.length != 1) usageError('Missing Dart entry point.');
  final input = args.rest.single;
  final output =
      args['output'] as String? ??
      '${input.endsWith('.dart') ? input.substring(0, input.length - 5) : input}.wasm';
  final isMultiRoot = (args['extra-compiler-option'] as List<String>).any(
    (arg) => arg.contains('multi-root'),
  );
  if ((!isMultiRoot || Uri.tryParse(input)?.hasScheme == false) &&
      !checkFile(input)) {
    return 255;
  }
  if (args['shared-memory'] != null &&
      int.tryParse(args['shared-memory']) == null) {
    usageError('Error: The --shared-memory flag must specify a number!');
  }
  final phases = List<String>.from(args['phases']);
  if (args['optimization-level'] == '0' && !args.wasParsed('phases'))
    phases.remove('opt');
  final code = await compileWasm([
    '--platform=${resources.path('dart-sdk/lib/_internal/${args['standalone'] ? 'dart2wasm_standalone' : 'dart2wasm'}_platform.dill')}',
    for (final flag in [
      'print-wasm',
      'print-kernel',
      'enable-asserts',
      'standalone',
      'minify',
      'enable-deferred-loading',
    ])
      if (args[flag] == true) '--$flag',
    if (verbose || args['verbose']) '--verbose',
    if (!args['source-maps']) '--no-source-maps',
    if (!args['strip-wasm']) '--no-strip-wasm',
    '--optimization-level=${args['optimization-level']}',
    '--phases=${phases.join(',')}',
    for (final flag in ['packages', 'recorded-uses', 'depfile'])
      if (args[flag] != null) '--$flag=${args[flag]}',
    for (final define in args['define'] as List<String>) '-D$define',
    for (final experiment in args.enabledExperiments)
      '--enable-experiment=$experiment',
    if (args['shared-memory'] != null) ...[
      '--import-shared-memory',
      '--shared-memory-max-pages=${args['shared-memory']}',
    ],
    ...args['extra-compiler-option'] as List<String>,
    input,
    output,
  ], resources);
  if (code != 0) return code;
  if ((args['extra-compiler-option'] as List<String>).any(
    (e) => e.contains('dry-run'),
  ))
    return 0;
  if (args['standalone']) {
    stdout.writeln(
      "Generated wasm module '$output'. See "
      'https://github.com/dart-lang/sdk/blob/main/pkg/dart2wasm/docs/standalone.md '
      'for usage instructions.',
    );
    stdout.writeln(
      'The standalone option is experimental, and used imports may change'
      'across Dart SDK releases.',
    );
  } else {
    stdout.writeln(
      "Generated wasm module '$output', and JS init file '${p.withoutExtension(output)}.mjs'.",
    );
  }
  return 0;
}
