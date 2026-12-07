import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:args/args.dart';

import 'build_options.dart';
import 'generator.dart';
import 'project.dart';
import 'signatures.dart';
import 'util.dart';
import 'resources.dart';
import 'pipeline_extensions.dart';

export 'artifact_emitters.dart';

enum BuildMode { exe, cArchive }

enum RuntimeMode { profile, release }

/// Bundled symbols are the dm default; raw preserves official SDK outputs.
enum DartSymbolFormat { bundle, raw }

/// Immutable effective build configuration. Paths are relative to the caller,
/// never to [projectDirectory]; constructing a request does not change cwd.
class BuildRequest {
  final String projectDirectory, outputDirectory, target;
  final BuildMode buildMode;
  final RuntimeMode runtimeMode;
  final DartSymbolFormat dartSymbolFormat;

  /// Defaults to true for Release and false for Profile; may be overridden.
  final bool obfuscate;
  final bool verbose, bundleSdk, linkTools, reportProgress, retainAnalysis;
  final String? packages,
      debugInfo,
      debugInfoFile,
      obfuscationMapFile,
      inputFile,
      outputName;
  final List<String> kernelFlags,
      snapshotFlags,
      linkerFlags,
      nativeLibraries,
      exportSymbols;

  /// Built-in Kernel transform selectors, e.g. ['+constant-obfuscation'].
  final List<String> pipelineExtensions;
  final Map<String, String> defines;
  final List<String> experiments;
  final String? depfile, recordedUses;
  final String? verbosity;

  BuildRequest({
    this.projectDirectory = '.',
    this.outputDirectory = './build',
    String? target,
    this.buildMode = BuildMode.exe,
    this.runtimeMode = RuntimeMode.release,
    this.verbose = false,
    this.reportProgress = true,
    bool? obfuscate,
    this.bundleSdk = false,
    this.linkTools = false,
    this.retainAnalysis = true,
    this.dartSymbolFormat = DartSymbolFormat.bundle,
    this.packages,
    this.debugInfo,
    this.debugInfoFile,
    this.obfuscationMapFile,
    this.inputFile,
    this.outputName,
    Map<String, String> defines = const {},
    List<String> experiments = const [],
    this.depfile,
    this.recordedUses,
    this.verbosity,
    List<String> kernelFlags = const [],
    List<String> snapshotFlags = const [],
    List<String> linkerFlags = const [],
    List<String> nativeLibraries = const [],
    List<String> exportSymbols = const [],
    List<String> pipelineExtensions = const [],
  }) : obfuscate = obfuscate ?? runtimeMode == RuntimeMode.release,
       target = target ?? hostTarget,
       defines = Map.unmodifiable(defines),
       experiments = List.unmodifiable(experiments),
       kernelFlags = List.unmodifiable(kernelFlags),
       snapshotFlags = List.unmodifiable(snapshotFlags),
       linkerFlags = List.unmodifiable(linkerFlags),
       nativeLibraries = List.unmodifiable(nativeLibraries),
       exportSymbols = List.unmodifiable(exportSymbols),
       pipelineExtensions = List.unmodifiable(pipelineExtensions);

  factory BuildRequest.fromArguments(ArgResults args) => BuildRequest(
    projectDirectory: args['C'],
    outputDirectory: args['o'],
    target: args['target'],
    buildMode: args['buildmode'] == 'exe' ? BuildMode.exe : BuildMode.cArchive,
    runtimeMode: args['mode'] == 'profile'
        ? RuntimeMode.profile
        : RuntimeMode.release,
    verbose: args['v'],
    obfuscate: args.wasParsed('obfuscate') ? args['obfuscate'] as bool : null,
    bundleSdk: args['bundle-sdk'],
    linkTools: args['link-tools'],
    packages: args['packages'],
    debugInfo: args['debug-info'],
    kernelFlags: extraFlags(args, 'kflags'),
    snapshotFlags: extraFlags(args, 'sflags'),
    linkerFlags: extraFlags(args, 'ldflags'),
    nativeLibraries: args['native-library'],
    exportSymbols: args['export-symbol'],
    pipelineExtensions: args['pipeline'],
  );

  List<String> get effectiveKernelFlags => [
    if (verbosity != null) '--verbosity=$verbosity',
    for (final entry in defines.entries) '-D${entry.key}=${entry.value}',
    if (experiments.isNotEmpty) '--enable-experiment=${experiments.join(',')}',
    if (depfile != null) '--depfile=$depfile',
    if (recordedUses != null) '--recorded-usages-file=$recordedUses',
    ...kernelFlags,
  ];

  void validate({bool? executable}) {
    validateStructure(executable: executable);
    for (final key in defines.keys) {
      if (key.startsWith('dart.vm.'))
        fail('Invalid or managed definition: $key');
    }
    validateKernelFlags(effectiveKernelFlags);
    validateSnapshotFlags(snapshotFlags);
    if (retainAnalysis) {
      for (final flag in snapshotFlags) {
        final name = flag.substring(2).split('=').first.replaceAll('-', '_');
        if (name == 'print_instructions_sizes_to')
          fail('-sflags: instruction-size output is managed by dmr build.');
      }
    }
  }

  // Shared artifact invariants. Only the internal original-compile adapter
  // uses this alone; the public build API always calls validate().
  void validateStructure({bool? executable}) {
    resolvePipelineExtensions(pipelineExtensions);
    final emitsExecutable = executable ?? buildMode == BuildMode.exe;
    if (dartSymbolFormat == DartSymbolFormat.bundle &&
        (debugInfoFile != null || obfuscationMapFile != null))
      fail(
        'Exact DWARF/map paths require DartSymbolFormat.raw; use debugInfo for .dmsym output',
      );
    if (debugInfo != null && debugInfoFile != null)
      fail('Choose debugInfo or debugInfoFile');
    if (inputFile != null && inputFile!.contains('\u0000'))
      fail('Input path contains NUL');
    if (!targets.containsKey(target)) fail('Unsupported target: $target');
    if (emitsExecutable && !executableTargets.contains(target))
      fail('$target supports c-archive only');
    if (!emitsExecutable && linkerFlags.isNotEmpty)
      fail('-ldflags requires -buildmode exe');
    if (verbosity != null &&
        !['error', 'warning', 'info', 'all'].contains(verbosity))
      fail('Invalid frontend verbosity: $verbosity');
    for (final key in defines.keys) {
      if (key.contains('=') || key.contains('\u0000'))
        fail('Invalid definition: $key');
    }
    validateLinkFlags(linkerFlags);
  }
}

class BuildContext {
  final BuildRequest request;
  final Project project;
  late final NativeBuildContext native;

  BuildContext(this.request, this.project);
}

/// Shared native tools available to custom emitters after AOT compilation.
class NativeBuildContext {
  final Resources resources;
  final Runner runner;
  final String outputDirectory, cc, cxx;
  final String? nm;
  final bool android, elf;
  final List<String> compileFlags, linkFlags;
  final Map<String, dynamic> runtime;

  NativeBuildContext(
    this.resources,
    this.runner,
    this.outputDirectory,
    this.android,
    this.cc,
    this.cxx,
    List<String> compileFlags,
    List<String> linkFlags,
    Map<String, dynamic> runtime, {
    bool? elf,
    this.nm,
  }) : elf = elf ?? android,
       compileFlags = List.unmodifiable(compileFlags),
       linkFlags = List.unmodifiable(linkFlags),
       runtime = Map.unmodifiable(runtime);
}

class ProgramSpec {
  final String name;
  final List<Map<String, dynamic>> bindings;
  final bool fromKernel;

  ProgramSpec(
    this.name,
    List<Map<String, dynamic>> bindings, {
    this.fromKernel = false,
  }) : bindings = List.unmodifiable(
         bindings.map((b) => Map<String, dynamic>.unmodifiable(b)),
       );
}

class PreparedProgram {
  final List<Map<String, dynamic>> bindings;
  final String? source;
  final String? inputFile;
  final bool fromKernel;

  PreparedProgram(
    this.bindings,
    this.source, {
    this.inputFile,
    this.fromKernel = false,
  });
}

abstract interface class BuildBehavior {
  int get programFlags;

  Future<List<ProgramSpec>> resolvePrograms(BuildContext context);

  String probeSource(ProgramSpec program);

  Future<PreparedProgram> prepareProgram(
    BuildContext context,
    ProgramSpec program,
    String kernel,
  );
}

class MainBehavior implements BuildBehavior {
  @override
  int get programFlags => 2;

  @override
  Future<List<ProgramSpec>> resolvePrograms(BuildContext context) async {
    final input = context.request.inputFile;
    final entries = input == null
        ? context.project.executables()
        : {
            artifactFilename(
              context.request.outputName ?? p.basenameWithoutExtension(input),
            ): File(input)
                .absolute
                .path,
          };
    return [
      for (final e in entries.entries)
        ProgramSpec(e.key, [
          {'route': '__dm_main', 'library': e.value, 'function': 'main'},
        ], fromKernel: isKernelInput(e.value)),
    ];
  }

  @override
  String probeSource(ProgramSpec program) => mainProbe(program.bindings.single);

  @override
  Future<PreparedProgram> prepareProgram(
    BuildContext context,
    ProgramSpec program,
    String kernel,
  ) async {
    final bindings = inferMain(kernel, program.bindings);
    return PreparedProgram(
      bindings,
      null,
      inputFile: bindings.single['library'] as String,
      fromKernel: program.fromKernel,
    );
  }
}

class ExportBehavior implements BuildBehavior {
  @override
  int get programFlags => 0;

  @override
  Future<List<ProgramSpec>> resolvePrograms(BuildContext context) async => [
    ProgramSpec(context.project.name, context.project.bindings()),
  ];

  @override
  String probeSource(ProgramSpec program) => probe(program.bindings);

  @override
  Future<PreparedProgram> prepareProgram(
    BuildContext context,
    ProgramSpec program,
    String kernel,
  ) async {
    final bindings = infer(kernel, program.bindings);
    return PreparedProgram(bindings, generate(bindings));
  }
}

class CompiledProgram {
  final String name, workDirectory, archivePath;
  final String? analysisDirectory;
  final List<Map<String, dynamic>> bindings;
  final Map<String, dynamic> nativeCommands;
  final List<String> ffiFlags;

  CompiledProgram(
    this.name,
    this.workDirectory,
    this.archivePath,
    this.bindings, {
    required Map<String, dynamic> nativeCommands,
    required List<String> ffiFlags,
    this.analysisDirectory,
  }) : nativeCommands = Map.unmodifiable(nativeCommands),
       ffiFlags = List.unmodifiable(ffiFlags);
}

abstract interface class ArtifactEmitter {
  bool get executable;

  Future<BuildArtifact> emit(BuildContext context, CompiledProgram program);
}

class BuildArtifact {
  final String path, manifestPath;
  final Map<String, String> nativeDebugFiles, analysisFiles;

  BuildArtifact(
    this.path,
    this.manifestPath,
    Map<String, String> nativeDebugFiles, {
    Map<String, String> analysisFiles = const {},
  }) : nativeDebugFiles = Map.unmodifiable(nativeDebugFiles),
       analysisFiles = Map.unmodifiable(analysisFiles);
}

class BuildResult {
  final List<BuildArtifact> artifacts;

  BuildResult(Iterable<BuildArtifact> artifacts)
    : artifacts = List.unmodifiable(artifacts);
}

bool isKernelInput(String input) {
  final uri = Uri.parse(input);
  if (uri.scheme == 'package') return false;
  final file = uri.scheme == 'file' ? File.fromUri(uri) : File(input);
  if (!file.existsSync()) fail('Input does not exist: $input');
  final stream = file.openSync();
  try {
    final bytes = stream.readSync(4);
    return bytes.length == 4 &&
        bytes[0] == 0x90 &&
        bytes[1] == 0xab &&
        bytes[2] == 0xcd &&
        bytes[3] == 0xef;
  } finally {
    stream.closeSync();
  }
}
