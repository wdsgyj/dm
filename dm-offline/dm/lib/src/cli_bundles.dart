import 'dart:io';

import 'package:code_assets/code_assets.dart' hide Sanitizer;
import 'package:dartdev/src/commands/build.dart';
import 'package:dartdev/src/native_assets.dart' show DartNativeAssetsBuilder;
import 'package:dartdev/src/native_assets_bundling.dart';
import 'package:dartdev/src/native_assets_macos.dart';
import 'package:hooks_runner/hooks_runner.dart' show LinkResult;
import 'package:dartdev/src/target.dart' show Target;
import 'package:path/path.dart' as p;

import '../build.dart';
import 'compiler.dart' show Compiler;
import 'frontend.dart';
import 'original_targets.dart';

class _CliAssetFailure implements Exception {
  final String message;

  const _CliAssetFailure(this.message);

  @override
  String toString() => message;
}

String _target(Target? target) => originalTargetName(target ?? Target.current);

/// The official parser and installer supply resolved entry points and package
/// config. Only emission changes: dm links AOT and its matching runtime instead
/// of appending a snapshot to an SDK runtime executable.
Future<int> buildCliBundle(
  EmbeddedCliBuildRequest request,
  Resources resources,
) async {
  final targetError = originalTargetError(
    resources,
    request.target,
    request.sanitizer,
  );
  if (targetError != null) {
    stderr.writeln(targetError);
    return 128;
  }
  if (request.executables.isEmpty) {
    stderr.writeln('No executables to build.');
    return 255;
  }
  if (request.executables.length > 1 &&
      (request.recordUseEnabled || request.depFile != null)) {
    stderr.writeln(
      'Multiple executables with record use or --depfile are not supported.',
    );
    return 255;
  }
  final output = Directory.fromUri(request.outputUri).absolute;
  // Validate everything before the official destructive output replacement.
  if (File(p.join(output.path, 'pubspec.yaml')).existsSync()) {
    stderr.writeln("'dart build' refuses to delete your project.");
    return 128;
  }
  final packages = await DartNativeAssetsBuilder.loadPackageConfig(
    request.packageConfigUri,
  );
  if (packages == null) return 254;
  final firstPackage = packages.packageOf(
    request.executables.first.sourceEntryPoint,
  );
  final runPackageName = request.runPackageName ?? firstPackage?.name;
  if (runPackageName == null || packages[runPackageName] == null) {
    stderr.writeln(
      'Error: Entry point does not reside in a resolved package; use --root-package.',
    );
    return 255;
  }
  final names = <String>{};
  try {
    for (final executable in request.executables) {
      if (executable.name.isEmpty ||
          p.basename(executable.name) != executable.name ||
          !names.add(executable.name)) {
        throw FormatException(
          'Invalid or duplicate executable name: ${executable.name}',
        );
      }
      if (request.runPackageName == null &&
          packages.packageOf(executable.sourceEntryPoint)?.name !=
              runPackageName) {
        throw const FormatException(
          'All entrypoints must reside in the same package.',
        );
      }
      final source = File.fromUri(executable.sourceEntryPoint).absolute;
      if (p.equals(source.path, output.path) ||
          p.isWithin(output.path, source.path) ||
          p.equals(
            File.fromUri(request.packageConfigUri).absolute.path,
            output.path,
          ) ||
          p.isWithin(
            output.path,
            File.fromUri(request.packageConfigUri).absolute.path,
          )) {
        throw const FormatException('Output directory contains a build input.');
      }
      if (!source.existsSync())
        throw FormatException('Input does not exist: ${source.path}');
    }
  } catch (error) {
    stderr.writeln('Error: $error');
    return 255;
  }
  final quiet = request.verbosity == 'error';
  final work = Directory.systemTemp.createTempSync('dm-cli-bundle-');
  var succeeded = false;
  try {
    if (output.existsSync()) {
      if (!quiet) stdout.writeln('Deleting output directory: ${output.path}.');
      output.deleteSync(recursive: true);
    }
    final bin = Directory(p.join(output.path, 'bundle/bin'))
      ..createSync(recursive: true);
    Directory(p.join(output.path, 'bundle/lib')).createSync();
    final runPackage = packages[runPackageName]!;
    final includeDevDependencies = request.executables.any((executable) {
      final root = p.canonicalize(runPackage.root.toFilePath());
      final entry = p.canonicalize(executable.sourceEntryPoint.toFilePath());
      return !p.isWithin(p.join(root, 'bin'), entry) &&
          !p.isWithin(p.join(root, 'lib'), entry);
    });
    final builder = DartNativeAssetsBuilder(
      pubspecUri:
          request.pubspecUri ??
          await DartNativeAssetsBuilder.findWorkspacePubspec(
            request.packageConfigUri,
          ) ??
          await DartNativeAssetsBuilder.findPubspec(
            request.executables.first.sourceEntryPoint,
          ),
      packageConfigUri: request.packageConfigUri,
      packageConfig: packages,
      runPackageName: runPackageName,
      includeDevDependencies: includeDevDependencies,
      verbose: request.verbose,
      dataAssetsExperimentEnabled: request.dataAssetsExperimentEnabled,
      sanitizer: request.sanitizer,
      target: request.target,
    );
    final hasHooks = await builder.hasHooks();
    final buildResult = hasHooks ? await builder.buildNativeAssetsAOT() : null;
    if (hasHooks && buildResult == null) {
      stderr.writeln('Running build hooks failed.');
      return 255;
    }
    LinkResult? linkResult;
    Uri? assetsYaml;
    var linked = false;
    final recordedUses = request.recordUseEnabled
        ? p.join(work.path, 'recorded_uses.json')
        : null;
    for (final executable in request.executables) {
      final artifact = p.join(bin.path, executable.name);
      final compiler = Compiler.forDartCompile(
        BuildRequest(
          inputFile: executable.sourceEntryPoint.toFilePath(),
          packages: request.packageConfigUri.toFilePath(),
          outputDirectory: p.join(work.path, executable.name),
          retainAnalysis: false,
          obfuscate: false, // Preserve the official dart build cli default.
          target: _target(request.target),
          verbose: request.verbose,
          reportProgress: false,
          verbosity: request.verbosity,
          experiments: request.enabledExperiments,
          depfile: request.depFile,
          recordedUses: recordedUses,
        ),
        resources,
        emitter: ExecutableEmitter(outputFile: artifact),
        enableAsserts: request.enableAsserts,
        prepareSnapshot: !hasHooks
            ? null
            : (kernel) async {
                if (!linked) {
                  linkResult = await builder.linkNativeAssetsAOT(
                    recordedUsagesPath: recordedUses,
                    entryPoints: request.executables
                        .map((e) => e.sourceEntryPoint)
                        .toList(),
                    buildResult: buildResult!,
                  );
                  if (linkResult == null)
                    throw const _CliAssetFailure('Running link hooks failed.');
                  final assets = [
                    ...buildResult.encodedAssets,
                    ...linkResult!.encodedAssets,
                  ];
                  if (assets
                      .where((e) => e.isCodeAsset)
                      .map(CodeAsset.fromEncoded)
                      .any((e) => e.linkMode == StaticLinking())) {
                    throw const _CliAssetFailure(
                      "'dart build' does not yet support CodeAssets with static linking.\n"
                      'Use linkMode as dynamic library instead.',
                    );
                  }
                  if (assets.isNotEmpty) {
                    final bundled = await bundleNativeAssets(
                      assets,
                      builder.target,
                      bin.uri,
                      relocatable: true,
                      verbose: request.verbose,
                    );
                    assetsYaml = await writeNativeAssetsYaml(bundled, work.uri);
                  }
                  linked = true;
                }
                if (assetsYaml != null) {
                  final assetKernel = p.join(work.path, 'native_assets.dill');
                  final code = await compileKernel([
                    '--platform=${resources.path('platform/vm_platform_product.dill')}',
                    '--aot',
                    '--native-assets=${assetsYaml!.toFilePath()}',
                    '--target-os=${builder.target.os == OS.macOS ? 'macos' : builder.target.os.name}',
                    '--packages=${request.packageConfigUri.toFilePath()}',
                    for (final experiment in request.enabledExperiments)
                      '--enable-experiment=$experiment',
                    if (request.enableAsserts) '--enable-asserts',
                    '-o',
                    assetKernel,
                  ]);
                  if (code != 0)
                    throw StateError('Compiling native assets failed ($code).');
                  final output = File(kernel).openWrite(mode: FileMode.append);
                  await output.addStream(File(assetKernel).openRead());
                  await output.close();
                }
              },
      );
      await compiler.initialize();
      await compiler.compile();
      if (assetsYaml != null && builder.target.os == OS.macOS) {
        await rewriteInstallPath(File(artifact).uri);
      }
      if (!quiet && request.logGenerated)
        stdout.writeln('Generated: $artifact');
    }
    succeeded = true;
    return 0;
  } catch (error, stack) {
    stderr.writeln('Error: CLI bundle compilation failed\n$error');
    if (request.verbose) stderr.writeln(stack);
    stderr.writeln('Build diagnostics: ${work.path}');
    return error is _CliAssetFailure ? 255 : 254;
  } finally {
    if (succeeded) work.deleteSync(recursive: true);
  }
}
