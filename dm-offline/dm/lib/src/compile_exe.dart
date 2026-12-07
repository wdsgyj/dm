import 'dart:io';

import 'package:args/args.dart';
import 'package:dartdev/src/experiments.dart';
import 'package:dartdev/src/commands/compile.dart' show checkFile, Sanitizer;
import 'package:path/path.dart' as p;

import '../build.dart';
import 'compile_snapshots.dart';
import 'frontend.dart';
import 'native_commands.dart';
import 'compiler.dart' show Compiler;
import 'dependencies.dart';
import 'original_native_assets.dart';
import 'original_targets.dart';
import 'project.dart' show sourceProjectForOriginalTool;

/// Original dartdev options use the shared compiler's compatibility entry.
/// The public dm build API keeps its own product policy.
Future<int> compileExeCli(
  ArgResults args,
  Resources resources, {
  bool snapshot = false,
  required bool verbose,
  required Never Function(String) usageError,
  required bool nativeAssetsExperimentEnabled,
}) async {
  if (args.rest.length != 1) usageError('Missing Dart entry point.');
  if (!checkFile(args.rest.single)) return 255;
  final source = File(args.rest.single).absolute;
  if (!args['sound-null-safety']) {
    stdout.writeln(
      'Error: the flag --no-sound-null-safety is not supported in Dart 3.',
    );
    return 254;
  }
  final resolvedTarget = originalCompileTarget(
    args['target-os'],
    args['target-arch'],
  );
  final target = originalTargetName(resolvedTarget);
  final sanitizer = Sanitizer.fromString(args['target-sanitizer'])!;
  final targetError = originalTargetError(
    resources,
    resolvedTarget,
    sanitizer,
    snapshot: snapshot,
  );
  if (targetError != null) {
    stderr.writeln(targetError);
    return 128;
  }
  final defaultOutput = source.path.replaceFirst(RegExp(r'\.(dart|dill)$'), '');
  final output = File(
    args['output'] as String? ??
        (snapshot ? '$defaultOutput.aot' : '$defaultOutput.exe'),
  ).absolute;
  if (!writableCompileOutput(output.path)) {
    return 255;
  }
  final defines = <String, String>{};
  for (final value in args['define'] as List<String>) {
    final equal = value.indexOf('=');
    defines[equal < 0 ? value : value.substring(0, equal)] = equal < 0
        ? ''
        : value.substring(equal + 1);
  }
  final snapshotFlags = args['extra-gen-snapshot-options'] as List<String>;
  // Keep dm artifact bookkeeping accurate, without consuming/reordering the
  // original backend options. The backend still receives every option below.
  var obfuscate = false;
  String? obfuscationMap;
  String? debugInfo = args['save-debugging-info'];
  for (final flag in snapshotFlags) {
    final name = flag.split('=').first.replaceAll('_', '-');
    if (name == '--obfuscate') obfuscate = true;
    if (name == '--no-obfuscate') obfuscate = false;
    if (name == '--save-debugging-info' && flag.contains('=')) {
      debugInfo = flag.substring(flag.indexOf('=') + 1);
    }
    if (name == '--save-obfuscation-map' && flag.contains('=')) {
      obfuscationMap = flag.substring(flag.indexOf('=') + 1);
    }
  }
  final work = Directory.systemTemp.createTempSync('dm-compile-exe-');
  var succeeded = false;
  try {
    final hookCode = await checkOriginalCompileHooks(
      source.path,
      nativeAssetsExperimentEnabled: nativeAssetsExperimentEnabled,
      verbose: verbose,
    );
    if (hookCode != 0) return hookCode;
    final experiments = args.enabledExperiments;
    if (snapshot) {
      final code = await _compileAotSnapshot(
        args,
        source.path,
        output.path,
        target,
        snapshotFlags,
        work,
        resources,
        verbose,
        experiments,
      );
      succeeded = code == 0;
      return code;
    }
    final compiler = Compiler.forDartCompile(
      BuildRequest(
        inputFile: source.path,
        outputName: p.basename(output.path),
        outputDirectory: work.path,
        target: target,
        verbose: verbose,
        reportProgress: false,
        retainAnalysis: false,
        dartSymbolFormat: DartSymbolFormat.raw,
        obfuscate: obfuscate,
        obfuscationMapFile: obfuscationMap,
        defines: defines,
        packages: args['packages'],
        verbosity: args['verbosity'],
        experiments: experiments,
        depfile: args['depfile'],
        recordedUses: args['recorded-uses'],
        debugInfoFile: debugInfo,
        kernelFlags: args['extra-gen-kernel-options'],
        snapshotFlags: snapshotFlags,
      ),
      resources,
      emitter: ExecutableEmitter(outputFile: output.path),
      enableAsserts: args['enable-asserts'],
    );
    await compiler.initialize();
    await compiler.compile();
    if (args['verbosity'] != 'error')
      stdout.writeln('Generated: ${output.path}');
    succeeded = true;
    return 0;
  } catch (error, stack) {
    stderr.writeln('Error: AOT compilation failed\n$error');
    if (verbose) stderr.writeln(stack);
    stderr.writeln('Build diagnostics: ${work.path}');
    return 254;
  } finally {
    if (succeeded) work.deleteSync(recursive: true);
  }
}

Future<int> _compileAotSnapshot(
  ArgResults args,
  String source,
  String output,
  String target,
  List<String> snapshotFlags,
  Directory work,
  Resources resources,
  bool verbose,
  List<String> experiments,
) async {
  final project = sourceProjectForOriginalTool(
    source,
    packageConfig: args['packages'],
  );
  final kernel = p.join(work.path, 'program.dill');
  final auxiliary = FrontendOutputs(
    [
      if (args['depfile'] != null) '--depfile=${args['depfile']}',
      if (args['recorded-uses'] != null)
        '--recorded-usages-file=${args['recorded-uses']}',
      if (experiments.isNotEmpty)
        '--enable-experiment=${experiments.join(',')}',
      ...args['extra-gen-kernel-options'] as List<String>,
    ],
    'snapshot',
    false,
  );
  final flags = [
    '--platform=${resources.path('platform/vm_platform_product.dill')}',
    '--aot',
    if (args['enable-asserts']) '--enable-asserts',
    '--no-embed-sources',
    '--invocation-modes=compile',
    '-Ddart.vm.product=true',
    '--target-os=${target.split('-').first}',
    '--verbosity=${args['verbosity']}',
    if (project.packages.isNotEmpty) '--packages=${project.packages}',
    for (final define in args['define'] as List<String>) '-D$define',
    ...auxiliary.finalFlags(work.path),
    if (isKernelInput(source)) '--from-dill=$source',
    '-o',
    kernel,
    ...auxiliary.flags,
    source,
  ];
  if (verbose) stderr.writeln('[kernel] $flags');
  if (await compileKernel(flags) != 0) return 254;
  final backend = [
    '--snapshot_kind=app-aot-elf',
    '--elf=$output',
    if (args['save-debugging-info'] != null) ...[
      '--save-debugging-info=${args['save-debugging-info']}',
      '--dwarf-stack-traces',
      '--strip',
    ],
    if (args['enable-asserts']) '--enable-asserts',
    ...snapshotFlags,
    kernel,
  ];
  if (verbose) stderr.writeln('[aot] $backend');
  final code = await NativeCommands.originalSnapshot(target, backend);
  if (code != 0) return 254;
  auxiliary.finish(output, work.path, [source, project.packages]);
  if (args['verbosity'] != 'error') stdout.writeln('Generated: $output');
  return 0;
}
