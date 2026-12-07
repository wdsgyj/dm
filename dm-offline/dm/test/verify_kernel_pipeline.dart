// Exercise actual typed IR passes before AOT TFA, with no source rewriting.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:args/args.dart';
import 'package:dm/build.dart';
import 'package:dm/src/frontend.dart';
import 'package:dm/src/util.dart';
import 'package:kernel/ast.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

Procedure procedure(Component ir, Uri library, String name) => ir.libraries
    .singleWhere((lib) => lib.importUri == library)
    .procedures
    .singleWhere((member) => member.name.text == name);

void returnString(Procedure member, String value) {
  final statement = ReturnStatement(
    StringLiteral(value)..fileOffset = member.fileOffset,
  )..fileOffset = member.fileOffset;
  member.function.body = statement..parent = member.function;
}

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true)
            ..addOption(
              'resources',
              defaultsTo: p.join(buildRoot, 'resources/rebuilt'),
            )
            ..addFlag('cross', negatable: false))
          .parse(arguments);
  final dm = File(args['dm']).absolute.path;
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new directory under build/');
  Directory(out).createSync(recursive: true);
  final checks = <Map<String, dynamic>>[];

  void check(bool passed, String name) {
    checks.add({'name': name, 'passed': passed});
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'checks': checks,
    });
    if (!passed) fail('Kernel pipeline check failed: $name');
  }

  final unicodeContext = KernelTransformContext(
    programName: '程序 with spaces',
    target: 'macos-arm64',
    runtimeMode: 'release',
    inputKernel: false,
    pipelineOutputDirectory: p.join(out, 'context-paths'),
  );
  check(
    unicodeContext.outputDirectoryForPackage('_consumer_pass').existsSync(),
    'Unicode/spaces in program names and private package names remain supported',
  );
  final resources = Resources.open(executablePath: dm);
  try {
    final project = Directory(p.join(out, 'project'))..createSync();
    final dependency = File(p.join(project.path, 'dependency.dart'))
      ..writeAsStringSync("String payload() => 'IR_BEFORE';\n");
    final source = File(p.join(project.path, 'main.dart'))
      ..writeAsStringSync(
        "import 'dependency.dart';\nvoid main() { print(payload()); }\n",
      );
    final visited = <String>[];
    Component? previous;

    KernelPipeline makePipeline() => KernelPipeline(
      stages: [
        KernelTransform(
          name: 'replace-component',
          transform: (input, context) {
            visited.add('${context.programName}:replace-component');
            final diagnostics = context.outputDirectoryForPackage(
              'consumer_pass',
            );
            check(
              p.equals(
                diagnostics.path,
                p.join(
                  context.pipelineOutputDirectory!,
                  'consumer_pass',
                  context.programName,
                ),
              ),
              'public package/program output directory',
            );
            File(p.join(diagnostics.path, 'observed.txt'))
                .writeAsStringSync(context.target);
            for (final invalid in [
              '../escape',
              '.',
              'with/slash',
              'UpperCase',
            ]) {
              var rejected = false;
              try {
                context.outputDirectoryForPackage(invalid);
              } on ArgumentError {
                rejected = true;
              }
              check(rejected, 'reject invalid package output name: $invalid');
            }
            check(
              context.target.endsWith('arm64') &&
                  ['release', 'profile'].contains(context.runtimeMode),
              'typed per-program context',
            );
            // Transfer the graph to another in-memory Component, preserving canonical
            // names, metadata, source mappings and the entry-point reference.
            final replacement =
                Component(
                    nameRoot: input.root,
                    libraries: input.libraries,
                    uriToSource: input.uriToSource,
                  )
                  ..setMainMethodAndMode(input.mainMethodName, true)
                  ..problemsAsJson = input.problemsAsJson;
            replacement.metadata.addAll(input.metadata);
            returnString(
              procedure(replacement, dependency.uri, 'payload'),
              'IR_FIRST',
            );
            previous = replacement;
            return replacement;
          },
        ),
        KernelTransform(
          name: 'inject-reachable-call',
          transform: (input, context) async {
            check(
              identical(input, previous),
              'stage input is previous Component output',
            );
            visited.add('${context.programName}:inject-reachable-call');
            await Future<void>.delayed(Duration.zero);
            final member = procedure(input, dependency.uri, 'payload');
            final library = member.enclosingLibrary;
            final helper = Procedure(
              Name('dmInjectedHelper'),
              ProcedureKind.Method,
              FunctionNode(null, returnType: member.function.returnType)
                ..fileOffset = member.function.fileOffset
                ..fileEndOffset = member.function.fileEndOffset,
              isStatic: true,
              fileUri: member.fileUri,
            )..fileOffset = member.fileOffset;
            returnString(helper, 'IR_FINAL');
            library.addProcedure(helper);
            final call = StaticInvocation(
              helper,
              Arguments.empty()..fileOffset = member.fileOffset,
            )..fileOffset = member.fileOffset;
            member.function.body = ReturnStatement(call)
              ..fileOffset = member.fileOffset
              ..parent = member.function;
            return input;
          },
        ),
        KernelTransform(
          name: 'observe-final-ir',
          transform: (input, context) {
            visited.add('${context.programName}:observe-final-ir');
            check(
              procedure(input, dependency.uri, 'dmInjectedHelper').function.body
                  is ReturnStatement,
              'async mutation visible to following stage',
            );
            return input;
          },
        ),
      ],
    );

    final targets = args['cross']
        ? [
            'macos-arm64',
            'android-arm64',
            'ios-arm64',
            'ios-simulator-arm64',
            'ohos-arm64',
          ]
        : ['macos-arm64'];
    for (final target in targets) {
      for (final mode in RuntimeMode.values) {
        final name = '$target-${mode.name}';
        final root = p.join(out, name);
        final executable = target == 'macos-arm64';
        final before = visited.length;
        final result = await build(
          BuildRequest(
            inputFile: source.path,
            outputName: 'app',
            outputDirectory: root,
            target: target,
            runtimeMode: mode,
            reportProgress: false,
          ),
          behavior: MainBehavior(),
          emitter: executable ? ExecutableEmitter() : ArchiveEmitter(),
          resources: resources,
          pipeline: makePipeline(),
        );
        check(
          visited.skip(before).join(',') == 'app:replace-component,app:inject-reachable-call,app:observe-final-ir',
          'serial once per final compile, not signature probe: $name',
        );
        check(
          File(p.join(root, 'pipeline/consumer_pass/app/observed.txt'))
                  .readAsStringSync() ==
              target,
          'consumer stage diagnostics survive work cleanup: $name',
        );
        final artifact = result.artifacts.single;
        final manifest = readJson(artifact.manifestPath);
        check(
          (manifest['kernel_transforms'] as List).join(',') ==
              'replace-component,inject-reachable-call,observe-final-ir',
          'manifest pipeline: $name',
        );
        check(
          (readJson(
                    p.join(root, 'logs/app-signatures.log.json'),
                  )['kernel_transforms']
                  as List)
              .isEmpty,
          'signature pass is unchanged: $name',
        );
        check(
          !Directory(p.join(root, 'work')).existsSync(),
          'successful IR cleanup: $name',
        );
        if (executable) {
          final run = await Process.run(artifact.path, []);
          check(
            run.exitCode == 0 && run.stdout == 'IR_FINAL\n',
            'injected call survives TFA and executes: $name',
          );
        }
      }
    }
    // A consumer can itself be AOT compiled and use the same public API.
    final driver = File(p.join(out, 'driver.dart'))
      ..writeAsStringSync(r'''import 'dart:io';
import 'package:dm/build.dart';
import 'package:kernel/ast.dart';
Future<void> main(List<String> args) async {
  final resources = Resources.directory(args[0]);
  try {
    final result = await build(BuildRequest(inputFile: args[1], outputName: 'consumer',
      outputDirectory: args[2], reportProgress: false), resources: resources,
      behavior: MainBehavior(), emitter: ExecutableEmitter(),
      pipeline: KernelPipeline(stages: [KernelTransform(name: 'aot-consumer', transform: (ir, context) {
        final member = ir.libraries.singleWhere((lib) => lib.importUri == File(args[3]).uri)
          .procedures.singleWhere((proc) => proc.name.text == 'payload');
        member.function.body = ReturnStatement(StringLiteral('IR_AOT_CONSUMER')..fileOffset = member.fileOffset)
          ..fileOffset = member.fileOffset
          ..parent = member.function;
        return ir;
      })]));
    final run = await Process.run(result.artifacts.single.path, []);
    if (run.exitCode != 0 || run.stdout != 'IR_AOT_CONSUMER\n') throw StateError('AOT consumer failed: ${run.stdout} ${run.stderr}');
    print('IR_AOT_DRIVER_PASS');
  } finally { resources.close(); }
}
''');
    // A standalone compiler driver must link its native backend explicitly.
    // SDK products intentionally omit these maintainer-only command archives.
    final linkResources = Resources.directory(
      Directory(args['resources']).absolute.path,
    );
    final backend = readJson(
      linkResources.path('sdk.json'),
    )['native_commands']['dm_gen_snapshot_macos_release'];
    final backendArchive = linkResources.path(backend['archive']);
    check(
      hashFile(backendArchive) == backend['sha256'],
      'AOT consumer native backend matches locked resources',
    );
    final builtDriver = await build(
      BuildRequest(
        inputFile: driver.path,
        outputName: 'driver',
        packages: (await Isolate.packageConfig)!.toFilePath(),
        nativeLibraries: [backendArchive],
        exportSymbols: ['dm_gen_snapshot_macos_release'],
        outputDirectory: p.join(out, 'aot-driver'),
        reportProgress: false,
      ),
      resources: resources,
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
    );
    final driverRun = await Process.run(builtDriver.artifacts.single.path, [
      resources.root,
      source.path,
      p.join(out, 'aot-consumer'),
      dependency.path,
    ]);
    check(
      driverRun.exitCode == 0 && driverRun.stdout == 'IR_AOT_DRIVER_PASS\n',
      'AOT-compiled public API consumer executes its own IR pipeline: ${driverRun.stderr}',
    );
    // Official linked, non-AOT Kernel inputs enter the same memory pipeline.
    final dill = p.join(out, 'input.dill');
    check(
      await compileKernel([
            '--platform',
            resources.path('platform/vm_platform_product.dill'),
            '--no-aot',
            '--link-platform',
            '--no-support-mirrors',
            '-o',
            dill,
            source.path,
          ]) ==
          0,
      'prepare linked Kernel input',
    );
    var sawKernel = false;
    final fromKernel = await build(
      BuildRequest(
        inputFile: dill,
        outputName: 'linked 程序',
        outputDirectory: p.join(out, 'linked'),
        reportProgress: false,
      ),
      resources: resources,
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
      pipeline: KernelPipeline(
        stages: [
          KernelTransform(
            name: 'linked-input',
            transform: (input, context) {
              sawKernel = context.inputKernel;
              File(
                p.join(
                  context.outputDirectoryForPackage('consumer_pass').path,
                  'linked.txt',
                ),
              ).writeAsStringSync('linked');
              returnString(
                procedure(input, dependency.uri, 'payload'),
                'IR_LINKED',
              );
              return input;
            },
          ),
        ],
      ),
    );
    final linkedRun = await Process.run(fromKernel.artifacts.single.path, []);
    check(
      sawKernel && linkedRun.exitCode == 0 && linkedRun.stdout == 'IR_LINKED\n',
      'linked Kernel is transformed',
    );
    check(
      File(p.join(out, 'linked/pipeline/consumer_pass/linked 程序/linked.txt'))
          .existsSync(),
      'Unicode/spaces program diagnostics survive actual build',
    );
    // Empty pipelines retain default behavior and cannot retain prior callbacks.
    final plain = await build(
      BuildRequest(
        inputFile: source.path,
        outputName: 'plain',
        outputDirectory: p.join(out, 'plain'),
        reportProgress: false,
      ),
      resources: resources,
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
      pipeline: KernelPipeline(),
    );
    final plainRun = await Process.run(plain.artifacts.single.path, []);
    check(
      plainRun.exitCode == 0 && plainRun.stdout == 'IR_BEFORE\n',
      'no callback leakage to next compilation',
    );
    for (final malformed in [false, true]) {
      final root = p.join(out, malformed ? 'invalid-ir' : 'throwing-pass');
      var next = false, rejected = false;
      try {
        await build(
          BuildRequest(
            inputFile: source.path,
            outputName: 'bad',
            outputDirectory: root,
            reportProgress: false,
          ),
          behavior: MainBehavior(),
          emitter: ExecutableEmitter(),
          resources: resources,
          pipeline: KernelPipeline(
            stages: [
              KernelTransform(
                name: 'failing-stage',
                transform: (ir, context) {
                  if (!malformed) throw StateError('IR_EXPECTED_FAILURE');
                  returnString(
                    procedure(ir, dependency.uri, 'payload'),
                    'broken',
                  );
                  // Intentionally violate parent ownership for the verifier.
                  procedure(
                    ir,
                    dependency.uri,
                    'payload',
                  ).function.body!.parent = null;
                  return ir;
                },
              ),
              KernelTransform(
                name: 'must-not-run',
                transform: (ir, context) {
                  next = true;
                  return ir;
                },
              ),
            ],
          ),
        );
      } on KernelTransformException catch (error) {
        rejected =
            error.stage == 'failing-stage' &&
            error.toString().contains('failing-stage');
      }
      check(
        rejected && !next,
        'stage errors/invalid IR identify stage and stop successors: malformed=$malformed',
      );
      check(
        !File(p.join(root, 'bad')).existsSync() &&
            !File(p.join(root, 'logs/bad-aot.json')).existsSync() &&
            Directory(p.join(root, 'work/bad')).existsSync(),
        'failed passes stop before backend and retain diagnostics: malformed=$malformed',
      );
    }
    for (final names in [
      [''],
      ['same', 'same'],
      ['line\nbreak'],
    ]) {
      var rejected = false;
      try {
        KernelPipeline(
          stages: names.map(
            (name) => KernelTransform(name: name, transform: (ir, _) => ir),
          ),
        );
      } on ArgumentError {
        rejected = true;
      }
      check(rejected, 'invalid stage names rejected: $names');
    }
    saveJson(p.join(out, 'verification.json'), {
      'complete': true,
      'targets': targets,
      'device_execution': false,
      'checks': checks,
    });
    print('DM_KERNEL_PIPELINE_PASS ${checks.length} checks');
  } finally {
    resources.close();
  }
}
