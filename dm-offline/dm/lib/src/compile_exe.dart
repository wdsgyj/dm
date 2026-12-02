import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import '../build.dart';
import 'compile_snapshots.dart';
import 'frontend.dart';
import 'native_commands.dart';
import 'build_options.dart';
import 'dependencies.dart';

/// Original dartdev option spelling is confined to this adapter. Compilation
/// and executable behavior are entirely provided by the public build API.
Future<int> compileExeCli(
  List<String> arguments,
  Resources resources, {
  bool snapshot = false,
}) async {
  final kind = snapshot ? 'aot-snapshot' : 'exe';
  final parser = ArgParser()
    ..addFlag('help', abbr: 'h', negatable: false)
    ..addFlag('verbose', abbr: 'v', negatable: false)
    ..addOption('output', abbr: 'o')
    ..addOption(
      'verbosity',
      defaultsTo: 'all',
      allowed: ['error', 'warning', 'info', 'all'],
    )
    ..addMultiOption('define', abbr: 'D')
    ..addFlag('enable-asserts', negatable: false)
    ..addOption('packages', abbr: 'p')
    ..addFlag('sound-null-safety', defaultsTo: true, hide: true)
    ..addOption('save-debugging-info', abbr: 'S')
    ..addOption('depfile')
    ..addOption('recorded-uses')
    ..addMultiOption('extra-gen-snapshot-options', hide: true)
    ..addMultiOption('extra-gen-kernel-options', hide: true)
    ..addOption(
      'target-os',
      allowed: ['android', 'fuchsia', 'ios', 'linux', 'macos', 'windows'],
    )
    ..addOption(
      'target-arch',
      allowed: ['arm', 'arm64', 'ia32', 'x64', 'riscv32', 'riscv64'],
    )
    ..addOption('target-sanitizer', allowed: ['none'], defaultsTo: 'none')
    ..addMultiOption('enable-experiment', hide: true);
  late ArgResults args;
  try {
    args = parser.parse(arguments);
    if (args['help']) {
      stdout.writeln(
        'Compile Dart to ${snapshot ? 'an AOT snapshot' : 'a self-contained executable'}.\n\n'
        'Usage: dart compile $kind [options] <dart entry point>\n${parser.usage}\n\n'
        'dm supports macOS/Android arm64; assertions, assets and mirrors are disabled.',
      );
      return 0;
    }
    if (args.rest.length != 1)
      throw FormatException('Expected one Dart entry point.');
    if (args['enable-asserts'])
      throw FormatException(
        '--enable-asserts conflicts with the dm AOT design (assertions are disabled).',
      );
  } on FormatException catch (error) {
    stderr.writeln(
      '${error.message}\nUsage: dart compile $kind [options] <dart entry point>',
    );
    return 64;
  }
  if (!args['sound-null-safety']) {
    stderr.writeln('Error: --no-sound-null-safety is not supported in Dart 3.');
    return 254;
  }
  final source = File(args.rest.single).absolute;
  if (!source.existsSync()) {
    stderr.writeln('Could not find file "${args.rest.single}".');
    return 255;
  }
  final os =
      args['target-os'] as String? ??
      (Platform.isMacOS ? 'macos' : Platform.operatingSystem);
  final arch = args['target-arch'] as String? ?? 'arm64';
  final target = '$os-$arch';
  if (!['macos-arm64', 'android-arm64'].contains(target)) {
    stderr.writeln(
      'Unsupported target platform $target. Supported: macos-arm64, android-arm64.',
    );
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
  var obfuscate = false;
  String? obfuscationMap;
  final snapshotFlags = <String>[];
  for (final flag in args['extra-gen-snapshot-options'] as List<String>) {
    final name = flag.split('=').first.replaceAll('_', '-');
    if (name == '--obfuscate') {
      obfuscate = true;
    } else if (name == '--no-obfuscate') {
      obfuscate = false;
    } else if (name == '--save-obfuscation-map' && flag.contains('=')) {
      obfuscationMap = flag.substring(flag.indexOf('=') + 1);
    } else {
      snapshotFlags.add(flag);
    }
  }
  final work = Directory.systemTemp.createTempSync('dm-compile-exe-');
  var succeeded = false;
  try {
    if (snapshot) {
      final code = await _compileAotSnapshot(
        args,
        source.path,
        output.path,
        target,
        snapshotFlags,
        obfuscate,
        obfuscationMap,
        work,
        resources,
      );
      succeeded = code == 0;
      return code;
    }
    await build(
      BuildRequest(
        inputFile: source.path,
        outputName: p.basename(output.path),
        outputDirectory: work.path,
        target: target,
        verbose: args['verbose'],
        reportProgress: false,
        retainAnalysis: false,
        dartSymbolFormat: DartSymbolFormat.raw,
        obfuscate: obfuscate,
        obfuscationMapFile: obfuscationMap,
        defines: defines,
        packages: args['packages'],
        verbosity: args['verbosity'],
        experiments: args['enable-experiment'],
        depfile: args['depfile'],
        recordedUses: args['recorded-uses'],
        debugInfoFile: args['save-debugging-info'],
        kernelFlags: args['extra-gen-kernel-options'],
        snapshotFlags: snapshotFlags,
      ),
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(outputFile: output.path),
      resources: resources,
    );
    if (args['verbosity'] != 'error')
      stdout.writeln('Generated: ${output.path}');
    succeeded = true;
    return 0;
  } catch (error, stack) {
    stderr.writeln('Error: AOT compilation failed\n$error');
    if (args['verbose']) stderr.writeln(stack);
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
  bool obfuscate,
  String? obfuscationMap,
  Directory work,
  Resources resources,
) async {
  validateKernelFlags([
    ...args['extra-gen-kernel-options'] as List<String>,
    for (final define in args['define'] as List<String>) '-D$define',
  ]);
  validateSnapshotFlags(snapshotFlags);
  final project = Project.source(source, packageConfig: args['packages']);
  final kernel = p.join(work.path, 'program.dill');
  final auxiliary = FrontendOutputs(
    [
      if (args['depfile'] != null) '--depfile=${args['depfile']}',
      if (args['recorded-uses'] != null)
        '--recorded-usages-file=${args['recorded-uses']}',
      if ((args['enable-experiment'] as List<String>).isNotEmpty)
        '--enable-experiment=${(args['enable-experiment'] as List<String>).join(',')}',
      ...args['extra-gen-kernel-options'] as List<String>,
    ],
    'snapshot',
    false,
  );
  final flags = [
    '--platform=${resources.path('platform/vm_platform_product.dill')}',
    '--aot',
    '--no-support-mirrors',
    '--no-embed-sources',
    '--invocation-modes=compile',
    '-Ddart.vm.product=true',
    '--target-os=${target.split('-').first}',
    '--verbosity=${args['verbosity']}',
    if (project.packages.isNotEmpty) '--packages=${project.packages}',
    for (final define in args['define'] as List<String>) '-D$define',
    ...auxiliary.flags,
    ...auxiliary.finalFlags(work.path),
    if (isKernelInput(source)) '--from-dill=$source',
    '-o',
    kernel,
    source,
  ];
  if (args['verbose']) stderr.writeln('[kernel] $flags');
  if (await compileKernel(flags) != 0) return 254;
  final backend = [
    ...snapshotFlags,
    '--snapshot_kind=app-aot-elf',
    '--elf=$output',
    if (obfuscate) '--obfuscate',
    if (obfuscationMap != null) '--save-obfuscation-map=$obfuscationMap',
    if (args['save-debugging-info'] != null) ...[
      '--save-debugging-info=${args['save-debugging-info']}',
      '--dwarf-stack-traces',
      '--strip',
    ],
    kernel,
  ];
  if (args['verbose']) stderr.writeln('[aot] $backend');
  final code = NativeCommands.snapshot(target, 'release', backend);
  if (code != 0) return 254;
  auxiliary.finish(output, work.path, [source, project.packages]);
  if (args['verbosity'] != 'error') stdout.writeln('Generated: $output');
  return 0;
}
