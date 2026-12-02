import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'build_options.dart';
import 'build_model.dart' show isKernelInput;
import 'frontend.dart';
import 'native_commands.dart';
import 'project.dart';
import 'resources.dart';

String compileOutput(String input, String extension) =>
    '${input.endsWith('.dart') ? input.substring(0, input.length - 5) : input}.$extension';

bool writableCompileOutput(String output) {
  final file = File(output);
  final exists = file.existsSync();
  try {
    final handle = file.openSync(mode: FileMode.append);
    handle.closeSync();
    if (!exists) file.deleteSync();
    return true;
  } on FileSystemException {
    stderr.writeln('Unable to open file $output for writing snapshot.');
    return false;
  }
}

// Both snapshot adapters use the linked frontend. Never run an extracted
// gen_kernel helper, and never delegate these arguments to dmr's parser.
Future<int> compileKernelCli(
  List<String> arguments,
  Resources resources, {
  bool jit = false,
}) async {
  final kind = jit ? 'jit-snapshot' : 'kernel';
  final parser = ArgParser(allowTrailingOptions: !jit)
    ..addFlag('help', abbr: 'h', negatable: false)
    ..addFlag('verbose', abbr: 'v', negatable: false)
    ..addOption('output', abbr: 'o')
    ..addOption(
      'verbosity',
      defaultsTo: 'all',
      allowed: ['error', 'warning', 'info', 'all'],
    )
    ..addOption('packages', abbr: 'p')
    ..addMultiOption('define', abbr: 'D')
    ..addFlag('sound-null-safety', defaultsTo: true, hide: true)
    ..addOption('depfile')
    ..addMultiOption('enable-experiment', hide: true);
  if (jit) {
    parser.addFlag('enable-asserts', negatable: false);
  } else {
    parser
      ..addFlag('link-platform', defaultsTo: true)
      ..addFlag('embed-sources', defaultsTo: true)
      ..addMultiOption('extra-gen-kernel-options', hide: true);
  }
  final args = parser.parse(arguments);
  if (args['help']) {
    stdout.writeln(
      'Compile Dart to a ${jit ? 'trained JIT' : 'kernel'} snapshot.\n\n'
      'Usage: dart compile $kind [options] <dart entry point>${jit ? ' [<training arguments>]' : ''}\n${parser.usage}',
    );
    return 0;
  }
  if (args.rest.isEmpty || (!jit && args.rest.length != 1)) {
    throw const FormatException('Expected one Dart entry point.');
  }
  if (!args['sound-null-safety']) {
    stderr.writeln('Error: --no-sound-null-safety is not supported in Dart 3.');
    return 254;
  }
  final input = File(args.rest.first).absolute.path;
  if (!File(input).existsSync()) {
    stderr.writeln('"${args.rest.first}" file not found.');
    return 255;
  }
  final output = File(
    args['output'] as String? ??
        compileOutput(args.rest.first, jit ? 'jit' : 'dill'),
  ).absolute.path;
  if (!writableCompileOutput(output)) return 255;
  final temporary = jit
      ? Directory.systemTemp.createTempSync('dm-compile-jit-')
      : null;
  try {
    final extra = jit
        ? <String>[]
        : args['extra-gen-kernel-options'] as List<String>;
    validateKernelFlags([
      ...extra,
      for (final define in args['define'] as List<String>) '-D$define',
    ]);
    final project = Project.source(input, packageConfig: args['packages']);
    final kernel = temporary == null
        ? output
        : p.join(temporary.path, 'training.dill');
    final flags = [
      '--platform=${resources.path('platform/vm_platform_product.dill')}',
      '--no-aot',
      '--no-support-mirrors',
      '-Ddart.vm.product=true',
      '--invocation-modes=compile',
      '--verbosity=${args['verbosity']}',
      if (project.packages.isNotEmpty) '--packages=${project.packages}',
      for (final define in args['define'] as List<String>) '-D$define',
      for (final experiment in args['enable-experiment'] as List<String>)
        '--enable-experiment=$experiment',
      if (jit && args['enable-asserts']) '--enable-asserts',
      if (!jit && !args['link-platform']) '--no-link-platform',
      if (!jit && !args['embed-sources']) '--no-embed-sources',
      if (args['depfile'] != null) ...[
        '--depfile=${args['depfile']}',
        '--depfile-target=$output',
      ],
      ...extra,
      if (isKernelInput(input)) '--from-dill=$input',
      '-o',
      kernel,
      input,
    ];
    stdout.writeln('Compiling ${args.rest.first} to $kind file $output.');
    if (args['verbose']) stderr.writeln('[kernel] ${jsonEncode(flags)}');
    final code = await compileKernel(flags);
    if (code != 0) return 254;
    if (!jit) return 0;
    final dart = p.join(resources.path('dart-sdk'), 'bin/dart');
    // The linked JIT owns process exit and deletion after the trained snapshot
    // has been serialized. Source compilation happens above, not in a VM service.
    final vm = [
      dart,
      '--executable-name=$dart',
      '--resolved-executable-name=$dart',
      '--snapshot-kind=app-jit',
      '--snapshot=$output',
      '--delete_temp_dir_on_shutdown=${temporary!.path}',
      '--script_uri_override=${File(input).uri}',
      if (project.packages.isNotEmpty) '--packages=${project.packages}',
      if (args['enable-asserts']) '--enable-asserts',
      for (final define in args['define'] as List<String>) '-D$define',
      for (final experiment in args['enable-experiment'] as List<String>)
        '--enable-experiment=$experiment',
      kernel,
      ...args.rest.skip(1),
    ];
    if (args['verbose']) stderr.writeln('[jit] ${jsonEncode(vm)}');
    return NativeCommands.call('dm_dartvm_main', vm);
  } catch (error, stack) {
    stderr.writeln('Error: $kind compilation failed\n$error');
    if (args['verbose']) stderr.writeln(stack);
    return 254;
  } finally {
    if (temporary != null && temporary.existsSync())
      temporary.deleteSync(recursive: true);
  }
}
