import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:compiler/src/dart2js.dart' as js;
import 'package:dev_compiler/ddc.dart' as ddc;
import 'package:dart2wasm/dart2wasm.dart' as wasm;
import 'package:dart2wasm/compile.dart' as wasm_compile;
import 'package:dart2wasm/compiler_options.dart' show WasmCompilerOptions;
import 'package:dart2wasm/io_util.dart' as wasm_io;
import 'package:dart2wasm/source_map_utils.dart' as wasm_maps;
import 'package:front_end/src/api_prototype/standard_file_system.dart';
import 'package:front_end/src/api_unstable/vm.dart' show printDiagnosticMessage;
import 'package:path/path.dart' as p;

import 'native_commands.dart';
import 'resources.dart';
import 'util.dart';

Future<int> compileJs(List<String> arguments, Resources resources) async {
  await js.main([
    '--invoker=dart_cli',
    '--cfe-invocation-modes=compile',
    '--libraries-spec=${resources.path('dart-sdk/lib/libraries.json')}',
    '--platform-binaries=${resources.path('dart-sdk/lib/_internal')}/',
    ...arguments,
  ]);
  return exitCode;
}

Future<int> compileDdc(List<String> arguments, Resources resources) async {
  await ddc.internalMain([
    '--dart-sdk-summary=${resources.path('dart-sdk/lib/_internal/ddc_outline.dill')}',
    '--libraries-file=${resources.path('dart-sdk/lib/libraries.json')}',
    ...arguments,
  ]);
  return exitCode;
}

Future<int> compileWasm(List<String> arguments, Resources resources) async {
  final options = wasm.parseArguments([
    '--platform=${resources.path('dart-sdk/lib/_internal/dart2wasm_platform.dill')}',
    ...arguments,
  ]);
  options.validate();
  final result = await wasm_compile.compile(
    options,
    _InProcessWasmIO(options),
    (message) => printDiagnosticMessage(message, stderr.writeln),
  );
  if (result is wasm_compile.CompilationSuccess) return 0;
  if (result is wasm_compile.CFECompileTimeErrors ||
      result is wasm_compile.CompilationDryRunError)
    return 254;
  if (result is wasm_compile.CompilationDryRunResult) return 0;
  if (result is wasm_compile.CFECrashError) {
    stderr.writeln(result.error);
    stderr.writeln(result.stackTrace);
    return 252;
  }
  return 255;
}

// Reuse the upstream compilation phases and IO protocol, replacing only its
// external optimizer launch with our statically linked function call.
class _InProcessWasmIO extends wasm_io.CompilerPhaseInputOutputManager {
  _InProcessWasmIO(WasmCompilerOptions options)
    : super(StandardFileSystem.instance, options);
  @override
  Future<void> runWasmOpt(
    String mainWasmModule,
    int moduleId,
    List<String> flags,
  ) async {
    final inputName = WasmCompilerOptions.moduleNameForId(
      mainWasmModule,
      moduleId,
    );
    final outputName = WasmCompilerOptions.moduleNameForId(
      options.outputFile,
      moduleId,
    );
    final input = p.join(p.dirname(mainWasmModule), inputName);
    final output = p.join(p.dirname(options.outputFile), outputName);
    final sourceMaps = options.translatorOptions.generateSourceMaps;
    List<String?>? classNames;
    if (sourceMaps && moduleId == WasmCompilerOptions.mainModuleId) {
      classNames = wasm_maps.getMinifiedClassNames(
        jsonDecode(await File('$input.map').readAsString()),
      );
    }
    if (options.saveUnopt)
      await File(input).copy(p.setExtension(output, '.unopt.wasm'));
    final code = NativeCommands.call('dm_wasm_opt_main', [
      'dm wasm-opt',
      ...flags,
      input,
      '-o',
      output,
      if (sourceMaps) ...[
        '-ism',
        '$input.map',
        '-osm',
        '$output.map',
        '-osu',
        '${p.basename(output)}.map',
      ],
      if (!options.stripWasm) '-g',
    ]);
    if (code != 0) fail('wasm-opt failed (exit $code)');
    if (classNames != null) {
      final Map<String, Object?> json = jsonDecode(
        await File('$output.map').readAsString(),
      );
      wasm_maps.addMinifiedClassNames(json, classNames);
      await File('$output.map').writeAsString(jsonEncode(json));
    }
  }
}

// dart compile wasm has a different public CLI from the lower-level dart2wasm
// tool. Keep that interface at the Dart boundary; direct dm dart2wasm calls use
// the upstream compiler parser without translation.
Future<int> compileWasmCli(List<String> arguments, Resources resources) async {
  final parser = ArgParser()
    ..addFlag('help', abbr: 'h', negatable: false)
    ..addOption('output', abbr: 'o')
    ..addFlag('verbose', abbr: 'v', negatable: false)
    ..addFlag('print-wasm', negatable: false)
    ..addFlag('print-kernel', negatable: false)
    ..addFlag('enable-asserts', negatable: false)
    ..addFlag('standalone', negatable: false)
    ..addOption('shared-memory')
    ..addMultiOption(
      'phases',
      allowed: ['cfe', 'tfa', 'codegen', 'opt'],
      defaultsTo: ['cfe', 'tfa', 'codegen', 'opt'],
    )
    ..addMultiOption('extra-compiler-option', abbr: 'E', splitCommas: false)
    ..addOption(
      'optimization-level',
      abbr: 'O',
      allowed: ['0', '1', '2', '3', '4'],
      defaultsTo: '1',
    )
    ..addFlag('source-maps', defaultsTo: true)
    ..addFlag('strip-wasm', defaultsTo: true)
    ..addFlag('minify', defaultsTo: false)
    ..addFlag('enable-deferred-loading', defaultsTo: false)
    ..addOption('packages', abbr: 'p')
    ..addMultiOption('define', abbr: 'D', splitCommas: false)
    ..addOption('recorded-uses')
    ..addOption('depfile')
    ..addMultiOption('enable-experiment');
  final args = parser.parse(arguments);
  if (args['help']) {
    stdout.writeln(
      'Usage: dart compile wasm [options] <dart entry point>\n${parser.usage}',
    );
    return 0;
  }
  if (args.rest.length != 1)
    throw const FormatException('Expected one Dart entry point.');
  final input = args.rest.single;
  final output =
      args['output'] as String? ??
      '${input.endsWith('.dart') ? input.substring(0, input.length - 5) : input}.wasm';
  final isMultiRoot = (args['extra-compiler-option'] as List<String>).any(
    (arg) => arg.contains('multi-root'),
  );
  if ((!isMultiRoot || Uri.tryParse(input)?.hasScheme == false) &&
      !File(input).existsSync()) {
    stderr.writeln('"$input" file not found.');
    return 255;
  }
  if (args['shared-memory'] != null &&
      int.tryParse(args['shared-memory']) == null) {
    throw const FormatException(
      'The --shared-memory flag must specify a number!',
    );
  }
  final phases = List<String>.from(args['phases']);
  if (args['optimization-level'] == '0' && !args.wasParsed('phases'))
    phases.remove('opt');
  return compileWasm([
    '--platform=${resources.path('dart-sdk/lib/_internal/${args['standalone'] ? 'dart2wasm_standalone' : 'dart2wasm'}_platform.dill')}',
    for (final flag in [
      'verbose',
      'print-wasm',
      'print-kernel',
      'enable-asserts',
      'standalone',
      'minify',
      'enable-deferred-loading',
    ])
      if (args[flag] == true) '--$flag',
    if (!args['source-maps']) '--no-source-maps',
    if (!args['strip-wasm']) '--no-strip-wasm',
    '--optimization-level=${args['optimization-level']}',
    '--phases=${phases.join(',')}',
    for (final flag in ['packages', 'recorded-uses', 'depfile'])
      if (args[flag] != null) '--$flag=${args[flag]}',
    for (final define in args['define'] as List<String>) '-D$define',
    for (final experiment in args['enable-experiment'] as List<String>)
      '--enable-experiment=$experiment',
    if (args['shared-memory'] != null) ...[
      '--import-shared-memory',
      '--shared-memory-max-pages=${args['shared-memory']}',
    ],
    ...args['extra-compiler-option'] as List<String>,
    input,
    output,
  ], resources);
}
