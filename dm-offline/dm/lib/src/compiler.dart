import 'dart:convert';
import 'dart:io';

import 'build_options.dart';

import 'package:args/args.dart';

import 'build_model.dart';

import 'package:path/path.dart' as p;

import 'project.dart';
import 'resources.dart';
import 'util.dart';
import 'frontend.dart';
import 'dependencies.dart';
import 'native_commands.dart';
import 'ohos_toolchain.dart';
import 'android_toolchain.dart';
import 'build_analysis.dart';
import 'dart_symbols.dart';
import 'kernel_pipeline.dart';
import 'pipeline_extensions.dart';

export 'build_options.dart';

class Compiler {
  final BuildRequest request;
  final bool _originalDartCompile, _enableAsserts;
  // Original CLI asset/link stage runs after CFE recorded uses, before snapshot.
  final Future<void> Function(String kernel)? _prepareSnapshot;
  final BuildBehavior behavior;
  final ArtifactEmitter emitter;
  final KernelPipeline? pipeline;
  late final BuildContext context;
  final artifacts = <BuildArtifact>[];
  final Resources resources;
  late final String out;
  late final Runner runner;
  late final Project project;
  late final List<ProgramSpec> programs;
  late final List<String> kernelFlags, snapshotFlags, linkerFlags;

  bool get executable => emitter.executable;

  bool get verbose => request.verbose;

  late final String target;
  late final String mode;
  late final bool android, elf;
  late final String cc, cxx, ar, nm, archiveTool, compilerVersion;
  late final List<String> flags, linkFlags;
  late final Map<String, dynamic> sdk, runtime;
  // Only the source-only maintainer bootstrap supplies this. The distributed
  // command always resolves its statically linked native backend.
  final Future<int> Function(List<String>)? seedSnapshotCompiler;

  Compiler(
    ArgResults args,
    Resources resources, {
    Future<int> Function(List<String>)? seedSnapshotCompiler,
  }) : this.fromRequest(
         BuildRequest.fromArguments(args),
         resources,
         seedSnapshotCompiler: seedSnapshotCompiler,
       );

  Compiler.fromRequest(
    BuildRequest request,
    Resources resources, {
    BuildBehavior? behavior,
    ArtifactEmitter? emitter,
    KernelPipeline? pipeline,
    Future<int> Function(List<String>)? seedSnapshotCompiler,
  }) : this._(
         request,
         resources,
         behavior: behavior,
         emitter: emitter,
         pipeline: pipeline,
         seedSnapshotCompiler: seedSnapshotCompiler,
       );

  // Compatibility is an adapter property, never a caller-selectable policy on
  // package:dm/build.dart. ABI/resource/artifact checks remain shared.
  Compiler.forDartCompile(
    BuildRequest request,
    Resources resources, {
    required ArtifactEmitter emitter,
    bool enableAsserts = false,
    Future<void> Function(String kernel)? prepareSnapshot,
  }) : this._(
         request,
         resources,
         behavior: MainBehavior(),
         emitter: emitter,
         originalDartCompile: true,
         enableAsserts: enableAsserts,
         prepareSnapshot: prepareSnapshot,
       );

  Compiler._(
    this.request,
    this.resources, {
    BuildBehavior? behavior,
    ArtifactEmitter? emitter,
    KernelPipeline? pipeline,
    this.seedSnapshotCompiler,
    bool originalDartCompile = false,
    bool enableAsserts = false,
    Future<void> Function(String kernel)? prepareSnapshot,
  }) : _prepareSnapshot = prepareSnapshot,
       _originalDartCompile = originalDartCompile,
       _enableAsserts = enableAsserts,
       behavior =
           behavior ??
           (request.buildMode == BuildMode.exe
               ? MainBehavior()
               : ExportBehavior()),
       pipeline = configuredKernelPipeline(
         request.pipelineExtensions,
         additional: pipeline,
       ),
       emitter =
           emitter ??
           (request.buildMode == BuildMode.exe
               ? ExecutableEmitter()
               : ArchiveEmitter());

  Future<void> initialize() async {
    target = (request.target);
    mode = (request.runtimeMode.name);
    // Validate project/configuration before creating any output or invoking tools.
    project = request.inputFile == null
        ? Project(request.projectDirectory, packageConfig: request.packages)
        : _originalDartCompile
        ? sourceProjectForOriginalTool(
            request.inputFile!,
            packageConfig: request.packages,
          )
        : Project.source(request.inputFile!, packageConfig: request.packages);
    if (_originalDartCompile) {
      request.validateStructure(executable: executable);
    } else {
      request.validate(executable: executable);
    }
    kernelFlags = request.effectiveKernelFlags;
    snapshotFlags = request.snapshotFlags;
    linkerFlags = request.linkerFlags;
    if (((request.bundleSdk) || (request.linkTools)) &&
        (!executable || target != 'macos-arm64'))
      fail('-bundle-sdk/-link-tools require macOS -buildmode exe');
    if (((request.bundleSdk) || (request.linkTools)) && resources.sdkLayout)
      fail(
        'Building dm requires bootstrap link archives; pass -sdk <bootstrap resource directory>.',
      );
    context = BuildContext(request, project);
    programs = await behavior.resolvePrograms(context);
    out = Directory((request.outputDirectory)).absolute.path;
    if (request.reportProgress) _summary();
    Directory(out).createSync(recursive: true);
    runner = Runner(p.join(out, 'logs'), verbose: verbose);
    sdk = readJson(resources.path('sdk.json'));
    if (sdk['schema'] != 3 || sdk['abi'] != 8 || sdk['protocol'] != 4)
      fail('Incompatible SDK resource metadata');
    final selected = (sdk['runtimes'][target] as Map?)?[mode];
    if (selected == null) fail('SDK does not contain a $target/$mode runtime');
    runtime = (selected as Map).cast<String, dynamic>();
    final notices =
        Directory(resources.path('licenses'))
            .listSync()
            .whereType<File>()
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    File(p.join(out, 'THIRD_PARTY_NOTICES.txt')).writeAsStringSync(
      notices
          .map(
            (file) => '${p.basename(file.path)}\n\n${file.readAsStringSync()}',
          )
          .join('\n\n'),
    );
    final (appleSdk, triple, _) = targets[target]!;
    android = target == 'android-arm64';
    elf = appleSdk.isEmpty;
    if (android) {
      final ndk = findAndroidNdk();
      final bin = p.join(ndk, androidLlvmDirectory);
      cc = p.join(bin, 'clang');
      cxx = p.join(bin, 'clang++');
      ar = p.join(bin, 'llvm-ar');
      nm = p.join(bin, 'llvm-nm');
      archiveTool = ar;
      flags = ['--target=$triple', '-fPIC'];
      linkFlags = [
        '-nostdlib++',
        '-llog',
        '-ldl',
        '-lm',
        '-lunwind',
        '-Wl,-z,max-page-size=16384',
        '-Wl,--build-id=sha1',
      ];
    } else if (target == 'ohos-arm64') {
      final nativeSdk = findOhosNativeSdk();
      final bin = p.join(nativeSdk, 'llvm/bin');
      cc = p.join(bin, 'clang');
      cxx = p.join(bin, 'clang++');
      ar = p.join(bin, 'llvm-ar');
      nm = p.join(bin, 'llvm-nm');
      archiveTool = ar;
      flags = [
        '--target=$triple',
        '--sysroot=${p.join(nativeSdk, 'sysroot')}',
        '-fPIC',
      ];
      linkFlags = [
        '-nostdlib++',
        '-ldl',
        '-lm',
        '-lunwind',
        '-Wl,--build-id=sha1',
      ];
    } else {
      Future<String> find(String tool) async => (await runner.run([
        '/usr/bin/xcrun',
        '--sdk',
        appleSdk,
        '--find',
        tool,
      ], 'find-$tool.log')).trim();

      final sysroot = (await runner.run([
        '/usr/bin/xcrun',
        '--sdk',
        appleSdk,
        '--show-sdk-path',
      ], 'sdk-path.log')).trim();
      cc = await find('clang');
      cxx = await find('clang++');
      ar = await find('libtool');
      nm = await find('nm');
      archiveTool = request.retainAnalysis ? await find('ar') : ar;
      flags = ['-target', triple, '-isysroot', sysroot];
      linkFlags = [
        '-lc++',
        '-framework',
        'CoreFoundation',
        '-framework',
        'Foundation',
        '-framework',
        'Security',
        '-Wl,-dead_strip',
      ];
      if (target == 'macos-arm64')
        linkFlags.addAll(['-framework', 'CoreServices']);
    }
    compilerVersion = await runner.run([
      cc,
      '--version',
    ], 'compiler-version.log');
    final path = resources.path(runtime['archive']);
    if (hashFile(path) != runtime['sha256'])
      fail('SDK runtime checksum mismatch: $target/$mode');
    context.native = NativeBuildContext(
      resources,
      runner,
      out,
      android,
      cc,
      cxx,
      flags,
      linkFlags,
      runtime,
      elf: elf,
      nm: nm,
    );
  }

  void _summary() {
    stdout.writeln(
      'dmr build\n'
      '  Working directory: ${Directory.current.path}\n'
      '  Project (-C): ${project.root}\n'
      '  Output (-o): $out\n'
      '  Host: $hostTarget\n'
      '  Target: $target\n'
      '  Build mode: ${(executable ? 'exe' : 'c-archive')}\n'
      '  Runtime mode: $mode\n'
      '  Verbose: $verbose\n'
      '  Obfuscate: ${(request.obfuscate)}\n'
      '  Pipeline extensions: ${jsonEncode(resolvePipelineExtensions(request.pipelineExtensions))}\n'
      '  Kernel stages: ${jsonEncode([for (final stage in pipeline!.stages) stage.name])}\n'
      '  Analysis materials: ${request.retainAnalysis ? p.join(out, 'analysis/<program>') : 'disabled'}\n'
      '  Native symbols: ${executable ? p.join(out, 'symbols/native') : 'DWARF retained in static library; host extracts final-image symbols'}\n'
      '  Dart debug info: ${request.debugInfoFile ?? request.debugInfo ?? ((request.obfuscate) ? p.join(out, 'symbols/dart') : 'disabled')}\n'
      '  Pipeline materials: ${p.join(out, 'pipeline/<package>/<program>')}\n'
      '  Logs: ${p.join(out, 'logs')}\n'
      '  Temporary work: ${p.join(out, 'work/<program>')} (removed on success; retained on failure)\n'
      '  Assertions: ${_enableAsserts ? 'enabled' : 'disabled'}\n'
      '  Package config: ${project.packages}\n'
      '  Native toolchain: auto-detect (${target == 'android-arm64'
          ? 'Android NDK'
          : target == 'ohos-arm64'
          ? 'OHOS Native SDK'
          : 'Xcode via xcrun'})\n'
      '  SDK resources: ${resources.root}\n'
      '  Bundle SDK: ${(request.bundleSdk)}\n'
      '  Link tools: ${(request.linkTools)}\n'
      '  Native libraries: ${jsonEncode((request.nativeLibraries))}\n'
      '  Export symbols: ${jsonEncode((request.exportSymbols))}\n'
      '  kflags: ${jsonEncode(kernelFlags)}\n'
      '  sflags: ${jsonEncode(snapshotFlags)}\n'
      '  ldflags: ${jsonEncode(linkerFlags)}',
    );
  }

  Future<void> archive(String output, List<String> inputs) async {
    final destination = File(output);
    if (destination.existsSync()) destination.deleteSync();
    if (!elf) {
      await runner.run([
        ar,
        '-static',
        '-o',
        output,
        ...inputs,
      ], '${p.basename(output)}-archive.log');
      return;
    }
    final temp = Directory(p.join(out, 'work')).createTempSync('archive-');
    try {
      final lines = ['create result.a'];
      for (final (i, path) in inputs.indexed) {
        final alias = 'input$i${p.extension(path)}';
        Link(p.join(temp.path, alias)).createSync(File(path).absolute.path);
        lines.add('${path.endsWith('.a') ? 'addlib' : 'addmod'} $alias');
      }
      await runner.run(
        [ar, '-M'],
        '${p.basename(output)}-archive.log',
        cwd: temp.path,
        input: '${[...lines, 'save', 'end'].join('\n')}\n',
      );
      File(p.join(temp.path, 'result.a')).copySync(output);
    } finally {
      temp.deleteSync(recursive: true);
    }
  }

  Future<void> compile() async {
    for (final entry in programs) {
      if (request.reportProgress)
        stdout.writeln('Compiling ${entry.name} ($target/$mode)...');
      artifacts.add(await program(project, entry));
    }
  }

  Future<BuildArtifact> program(Project project, ProgramSpec spec) async {
    final name = spec.name;
    var bindings = spec.bindings;
    final pipelineRoot = Directory(p.join(out, 'pipeline'));
    // Invalidate this program's previous reports even when all passes are off.
    // Other executables in the same output directory keep their own materials.
    if (FileSystemEntity.typeSync(pipelineRoot.path, followLinks: false) ==
        FileSystemEntityType.link) {
      fail('Pipeline output cannot be a link: ${pipelineRoot.path}');
    }
    if (pipelineRoot.existsSync()) {
      for (final package
          in pipelineRoot.listSync(followLinks: false).whereType<Directory>()) {
        final previous = Directory(p.join(package.path, name));
        if (FileSystemEntity.typeSync(previous.path, followLinks: false) ==
            FileSystemEntityType.link) {
          fail('Pipeline output cannot be a link: ${previous.path}');
        }
        if (previous.existsSync()) previous.deleteSync(recursive: true);
        if (package.listSync().isEmpty) package.deleteSync();
      }
      if (pipelineRoot.listSync().isEmpty) pipelineRoot.deleteSync();
    }
    final work = Directory(p.join(out, 'work', name));
    if (work.existsSync()) work.deleteSync(recursive: true);
    work.createSync(recursive: true);
    final analysis = request.retainAnalysis ? BuildAnalysis(out, name) : null;
    final entry = p.join(work.path, 'bootstrap.dart');
    File(entry).writeAsStringSync(behavior.probeSource(spec));
    final kernel = p.join(work.path, 'program.dill');
    final auxiliary = FrontendOutputs(kernelFlags, name, programs.length > 1);
    var packages = project.packages;
    if (packages.isEmpty) {
      packages = p.join(work.path, 'package_config.json');
      saveJson(packages, {'configVersion': 2, 'packages': []});
    }
    final command = [
      '--platform',
      resources.path(
        'platform/vm_platform${mode == 'release' ? '_product' : ''}.dill',
      ),
      // Match dart2native's frontend contract. In particular, signature
      // discovery and AOT generation must see the same compile-time environment.
      '--invocation-modes=compile', '--no-embed-sources',
      '-Ddart.vm.product=${mode == 'release'}',
      if (_enableAsserts) '--enable-asserts',
      if (!_originalDartCompile) '--no-support-mirrors',
      '--target-os=${targets[target]!.$3}', '--packages=$packages',
      if (!_originalDartCompile) ...auxiliary.flags,
    ];
    final probeKernel = spec.fromKernel
        ? spec.bindings.single['library'] as String
        : kernel;
    if (!spec.fromKernel)
      await _kernel([
        ...command,
        '--no-aot',
        '-o',
        kernel,
        if (_originalDartCompile) ...auxiliary.flags,
        entry,
      ], '$name-signatures.log');
    final prepared = await behavior.prepareProgram(context, spec, probeKernel);
    bindings = prepared.bindings;
    if (prepared.source != null)
      File(entry).writeAsStringSync(prepared.source!);
    final finalInput = prepared.inputFile ?? entry;
    await _kernel(
      [
        ...command,
        '--aot',
        ...auxiliary.finalFlags(work.path),
        if (prepared.fromKernel) '--from-dill=$finalInput',
        if (mode == 'profile') '--source=dart:vmservice_io',
        '-o',
        kernel,
        if (_originalDartCompile) ...auxiliary.flags,
        finalInput,
      ],
      '$name-kernel.log',
      transformContext: KernelTransformContext(
        programName: name,
        target: target,
        runtimeMode: mode,
        inputKernel: prepared.fromKernel,
        pipelineOutputDirectory: pipelineRoot.path,
      ),
    );
    await _prepareSnapshot?.call(kernel);
    final programId = hashFile(kernel);
    final assembly = p.join(work.path, 'program.S');
    final debugDirectory = request.debugInfoFile == null
        ? request.debugInfo
        : p.dirname(File(request.debugInfoFile!).absolute.path);
    final debug = debugDirectory == null
        ? ((request.obfuscate) ? p.join(out, 'symbols/dart') : null)
        : Directory(debugDirectory).absolute.path;
    if (debug != null) Directory(debug).createSync(recursive: true);
    final stem = '$name-$target-$mode';
    final bundled = request.dartSymbolFormat == DartSymbolFormat.bundle;
    final symbolWork = p.join(work.path, 'dart-symbols');
    if (bundled && debug != null) Directory(symbolWork).createSync();
    final dwarf = debug == null
        ? null
        : bundled
        ? p.join(symbolWork, 'program.dwarf')
        : request.debugInfoFile == null
        ? p.join(debug, '$stem.dwarf')
        : File(request.debugInfoFile!).absolute.path;
    final obfuscationMap = request.obfuscationMapFile == null
        ? (debug == null
              ? null
              : bundled
              ? p.join(symbolWork, 'obfuscation.json')
              : p.join(debug, '$stem.obfuscation.json'))
        : File(request.obfuscationMapFile!).absolute.path;
    if (request.obfuscate && obfuscationMap != null)
      File(obfuscationMap).parent.createSync(recursive: true);
    final snapshot = [
      if (!_originalDartCompile) ...snapshotFlags,
      '--snapshot_kind=app-aot-assembly',
      '--assembly=$assembly',
      if (!_originalDartCompile || debug != null) '--strip',
      if (analysis != null)
        '--print-instructions-sizes-to=${analysis.path('instructions.json')}',
      if ((request.obfuscate)) '--obfuscate',
      if (debug != null) '--dwarf-stack-traces',
      if (dwarf != null) '--save-debugging-info=$dwarf',
      if ((request.obfuscate)) '--save-obfuscation-map=$obfuscationMap',
      if (_enableAsserts) '--enable-asserts',
      if (_originalDartCompile) ...snapshotFlags,
      kernel,
    ];
    final backend = NativeCommands.backendSymbol(target, mode);
    final snapshotCode = await runner.stage(
      'AOT backend ($backend)',
      snapshot,
      () async => _originalDartCompile
          ? await NativeCommands.originalSnapshot(target, snapshot)
          : seedSnapshotCompiler == null
          ? NativeCommands.snapshot(target, mode, snapshot)
          : await seedSnapshotCompiler!(snapshot),
      extra: {'sflags': snapshotFlags},
    );
    saveJson(p.join(runner.logs, '$name-aot.json'), {
      'execution': _originalDartCompile
          ? 'original native CLI in same dm executable child process'
          : seedSnapshotCompiler == null
          ? 'in-process native function'
          : 'maintainer seed compiler',
      'symbol': backend,
      'arguments': snapshot,
      'sflags': snapshotFlags,
      'exit_code': snapshotCode,
    });
    if (snapshotCode != 0) fail('AOT compilation failed (exit $snapshotCode)');
    analysis?.validateInstructions();
    final obj = p.join(work.path, 'program.o');
    await runner.run([
      cc,
      ...flags,
      '-c',
      assembly,
      '-o',
      obj,
    ], '$name-assemble.log');
    if ((await runner.run([
      nm,
      '-u',
      obj,
    ], '$name-aot-undefined.txt')).trim().isNotEmpty)
      fail('AOT introduced unexpected external link symbols');
    final descriptor = p.join(work.path, 'program.c');
    File(descriptor).writeAsStringSync('''#include "internal/dm_session.h"
extern const uint8_t dm_data[] __asm__(${sdk['snapshot_symbols']['data']});
extern const uint8_t dm_text[] __asm__(${sdk['snapshot_symbols']['text']});
static const DmProgram program = {sizeof(DmProgram), DM_ABI_VERSION, DM_PROTOCOL_VERSION,
 ${behavior.programFlags | (executable ? 1 : 0)}, dm_data, dm_text, ${quote(programId)}, ${quote(runtime['build_id'])}};
const DmProgram* dm_program_get(void) { return &program; }
''');
    final descobj = p.join(work.path, 'descriptor.o');
    await runner.run([
      cc,
      ...flags,
      '-Wall',
      '-Wextra',
      '-Werror',
      '-I${resources.path('include')}',
      '-c',
      descriptor,
      '-o',
      descobj,
    ], '$name-descriptor.log');
    final toolModules = ((request.bundleSdk) || (request.linkTools))
        ? (sdk['native_commands'] as Map<String, dynamic>)
        : <String, dynamic>{};
    final nativeLibraries = [
      ...(request.nativeLibraries).map((e) => File(e).absolute.path),
      ...toolModules.values.map((e) => resources.path(e['archive'])),
    ];
    for (final path in nativeLibraries) {
      if (!File(path).existsSync() || !path.endsWith('.a'))
        fail('Native archive not found: $path');
    }
    for (final module in toolModules.values) {
      if (hashFile(resources.path(module['archive'])) != module['sha256'])
        fail('Native command checksum mismatch: ${module['archive']}');
    }
    final combined = p.join(executable ? work.path : out, 'lib$name.a');
    await archive(combined, [
      descobj,
      obj,
      resources.path(runtime['archive']),
      ...nativeLibraries,
    ]);
    if (analysis != null) {
      await analysis.recordInputs(
        runner,
        archiveTool,
        [
          (role: 'runtime', path: resources.path(runtime['archive'])),
          for (final path in nativeLibraries)
            (role: 'native-library', path: path),
        ],
        [
          (
            role: 'descriptor',
            path: descobj,
            member: elf ? 'input0.o' : 'descriptor.o',
          ),
          (role: 'dart-aot', path: obj, member: elf ? 'input1.o' : 'program.o'),
        ],
        {
          'cc': cc,
          'cxx': cxx,
          'archive_tool': archiveTool,
          'archive_builder': ar,
          'nm': nm,
          'compiler_version': compilerVersion,
          'compile_flags': flags,
        },
      );
      if (!executable) {
        final members = await runner.run(
          [archiveTool, '-t', combined],
          '$name-analysis-members.log',
          logStdout: false,
        );
        File(analysis.path('archive-members.txt')).writeAsStringSync(members);
        final symbols = await runner.run(
          [nm, '-a', '-n', combined],
          '$name-analysis-symbols.log',
          logStdout: false,
        );
        File(analysis.path('symbols.txt')).writeAsStringSync(symbols);
      }
    }
    final exports = [
      ...(request.exportSymbols),
      ...toolModules.keys,
      for (final module in toolModules.values)
        if (module['cli_symbol'] != null) module['cli_symbol'] as String,
    ];
    for (final symbol in exports) {
      if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(symbol))
        fail('Invalid native C export: $symbol');
    }
    final publicSymbols = [
      'dm_program_get',
      'dm_runtime_build_id',
      'dm_executor_create',
      'dm_executor_pump',
      'dm_executor_release',
      'dm_session_open',
      'dm_session_send',
      'dm_session_close',
      'dm_session_release',
      'dm_service_configure',
      'dm_service_uri',
      'dm_runtime_configure',
      'dm_runtime_configure_arguments',
      'dm_runtime_version',
      'dm_runtime_shutdown',
    ];
    final ffiFlags = elf
        ? [
            for (final symbol in exports) ...[
              '-Wl,-u,$symbol',
              '-Wl,--export-dynamic-symbol=$symbol',
            ],
          ]
        : [
            for (final symbol in exports) ...[
              '-Wl,-u,_$symbol',
              '-Wl,-exported_symbol,_$symbol',
            ],
          ];
    final emitted = await emitter.emit(
      context,
      CompiledProgram(
        name,
        work.path,
        combined,
        bindings,
        nativeCommands: toolModules,
        ffiFlags: ffiFlags,
        analysisDirectory: analysis?.directory,
      ),
    );
    final artifact = emitted.path;
    auxiliary.finish(artifact, work.path, [
      p.join(project.root, 'pubspec.yaml'),
      project.packages,
      resources.path('sdk.json'),
      resources.path('include/internal/dm_session.h'),
      resources.path(runtime['archive']),
      if (executable) resources.path('standalone.c'),
      ...nativeLibraries,
      if (request.inputFile != null) File(request.inputFile!).absolute.path,
    ]);
    final nativeDebugFiles = emitted.nativeDebugFiles;
    String? symbolBundle;
    if (bundled && dwarf != null) {
      final bundle = DartSymbolBundle.create(
        dwarfBytes: File(dwarf).readAsBytesSync(),
        obfuscationBytes: request.obfuscate
            ? File(obfuscationMap!).readAsBytesSync()
            : null,
        identity: {
          'target': target,
          'runtime_mode': mode,
          'dart_revision': sdk['dart_revision'],
          'program_id': programId,
          'runtime_build_id': runtime['build_id'],
          'artifact_sha256': hashFile(artifact),
        },
      );
      symbolBundle = p.join(debug!, '$stem.dmsym');
      final staging = Directory(debug).createTempSync('dm-symbols-');
      try {
        final staged = File(p.join(staging.path, 'symbols.dmsym'))
          ..writeAsBytesSync(bundle.toBytes(), flush: true);
        staged.renameSync(symbolBundle);
      } finally {
        staging.deleteSync(recursive: true);
      }
    }
    final dartDebugFiles = <String, String>{
      if (symbolBundle != null)
        p.relative(symbolBundle, from: out): hashFile(symbolBundle),
      if (!bundled && dwarf != null)
        p.relative(dwarf, from: out): hashFile(dwarf),
      if (!bundled && request.obfuscate && obfuscationMap != null)
        p.relative(obfuscationMap, from: out): hashFile(obfuscationMap),
    };
    final analysisFiles =
        analysis?.finish(
          artifact: artifact,
          target: target,
          mode: mode,
          programId: programId,
          runtimeBuildId: runtime['build_id'],
          executable: executable,
          nativeDebugFiles: nativeDebugFiles,
          dartDebugFiles: dartDebugFiles,
        ) ??
        <String, String>{};
    saveJson(emitted.manifestPath, {
      'embedded_sdk_resources': (request.bundleSdk),
      'linked_sdk_tools': (request.bundleSdk) || (request.linkTools),
      'build_options': {
        'buildmode': (executable ? 'exe' : 'c-archive'),
        'mode': mode,
        'verbose': verbose,
        'cwd': Directory.current.path,
        'project': project.root,
        'output': out,
        'kflags': kernelFlags,
        'sflags': snapshotFlags,
        'ldflags': linkerFlags,
        'pipeline_extensions': resolvePipelineExtensions(
          request.pipelineExtensions,
        ),
      },
      'schema': 2,
      'kind': executable ? 'executable' : 'combined-static-library',
      'abi': sdk['abi'],
      'protocol': sdk['protocol'],
      'package': project.name,
      'program': name,
      'target': target,
      'runtime_mode': mode,
      'dart_revision': sdk['dart_revision'],
      'runtime_build_id': runtime['build_id'],
      'program_id': programId,
      'pubspec_sha256': File(p.join(project.root, 'pubspec.yaml')).existsSync()
          ? hashFile(p.join(project.root, 'pubspec.yaml'))
          : null,
      'package_config_sha256': project.packages.isEmpty
          ? null
          : hashFile(project.packages),
      'artifact': p.basename(artifact),
      'sha256': hashFile(artifact),
      'obfuscate': (request.obfuscate),
      'asserts': _enableAsserts,
      'dart_stack_traces': debug == null ? 'symbolic' : 'dwarf',
      'depfile': auxiliary.depfile,
      'recorded_uses': auxiliary.recordedUses,
      'kernel_transforms': [
        for (final stage in pipeline?.stages ?? <KernelTransform>[]) stage.name,
      ],
      'pipeline_files': {
        if (pipelineRoot.existsSync())
          for (final package
              in pipelineRoot
                  .listSync(followLinks: false)
                  .whereType<Directory>())
            if (Directory(p.join(package.path, name)).existsSync())
              for (final file in Directory(
                p.join(package.path, name),
              ).listSync(recursive: true, followLinks: false).whereType<File>())
                p.relative(file.path, from: out): hashFile(file.path),
      },
      'gen_snapshot_backend': backend,
      'runtime_sha256': runtime['sha256'],
      'native_debug_info': runtime['native_debug_info'] ?? 'unavailable',
      'native_debug_files': nativeDebugFiles,
      'analysis_files': analysisFiles,
      'symbol_files': {'native': nativeDebugFiles, 'dart': dartDebugFiles},
      'bindings': bindings,
      'system_link_flags': linkFlags,
      'ffi_link_flags': ffiFlags,
      'public_c_symbols': publicSymbols,
      'native_archives': {
        for (final path in nativeLibraries) path: hashFile(path),
      },
      'dart_symbol_bundle': symbolBundle == null
          ? null
          : p.relative(symbolBundle, from: out),
      'obfuscation_map': !bundled && request.obfuscate ? obfuscationMap : null,
      'debug_files': {
        for (final entry in dartDebugFiles.entries)
          p.basename(entry.key): entry.value,
      },
      'commands': runner.commands,
    });
    work.deleteSync(recursive: true);
    if (work.parent.listSync().isEmpty) work.parent.deleteSync();
    if (request.reportProgress) stdout.writeln('Built $artifact');
    return BuildArtifact(
      emitted.path,
      emitted.manifestPath,
      nativeDebugFiles,
      analysisFiles: analysisFiles,
    );
  }

  Future<void> _kernel(
    List<String> arguments,
    String log, {
    KernelTransformContext? transformContext,
  }) async {
    final code = await runner.stage(
      'Kernel frontend ($log)',
      arguments,
      () => compileKernel(
        arguments,
        pipeline: transformContext == null ? null : pipeline,
        context: transformContext,
        onStage: (name, elapsed) {
          if (verbose)
            stdout.writeln(
              '[Kernel transform $name] elapsed=${elapsed.inMilliseconds}ms',
            );
        },
      ),
      extra: {'kflags': kernelFlags},
    );
    saveJson(p.join(runner.logs, '$log.json'), {
      'execution': 'in-process Dart function',
      'arguments': arguments,
      'kflags': kernelFlags,
      'exit_code': code,
      'kernel_transforms': transformContext == null
          ? <String>[]
          : [
              for (final stage in pipeline?.stages ?? <KernelTransform>[])
                stage.name,
            ],
    });
    if (code != 0) fail('Kernel compilation failed (exit $code)');
  }
}
