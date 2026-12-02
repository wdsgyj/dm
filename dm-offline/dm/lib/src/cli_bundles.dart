import 'dart:io';

import 'package:code_assets/code_assets.dart' show OS;
import 'package:dartdev/src/commands/build.dart';
import 'package:dartdev/src/commands/compile.dart' show Sanitizer;
import 'package:dartdev/src/native_assets.dart' show DartNativeAssetsBuilder;
import 'package:dartdev/src/target.dart' show Target;
import 'package:path/path.dart' as p;

import '../build.dart';

String _target(Target? target) => target == null
    ? 'macos-arm64'
    : '${target.os == OS.macOS ? 'macos' : target.os.name}-${target.architecture.name}';

String? cliBundleTargetError(Target? target, Sanitizer sanitizer) {
  if (sanitizer != Sanitizer.none) {
    return 'Target sanitizers are not supported by dm runtimes.';
  }
  final name = _target(target);
  return ['macos-arm64', 'android-arm64'].contains(name)
      ? null
      : 'Unsupported target platform $name. Supported: macos-arm64, android-arm64.';
}

/// The official parser and installer supply resolved entry points and package
/// config. Only emission changes: dm links AOT and its matching runtime instead
/// of appending a snapshot to an SDK runtime executable.
Future<int> buildCliBundle(
  EmbeddedCliBuildRequest request,
  Resources resources,
) async {
  final targetError = cliBundleTargetError(request.target, request.sanitizer);
  if (targetError != null) {
    stderr.writeln(targetError);
    return 128;
  }
  if (request.enableAsserts) {
    stderr.writeln('--enable-asserts conflicts with the dm AOT design (assertions are disabled).');
    return 64;
  }
  if (request.executables.isEmpty) {
    stderr.writeln('No executables to build.');
    return 255;
  }
  if (request.executables.length > 1 &&
      (request.recordUseEnabled || request.depFile != null)) {
    stderr.writeln('Multiple executables with record use or --depfile are not supported.');
    return 255;
  }
  final output = Directory.fromUri(request.outputUri).absolute;
  // Validate everything before the official destructive output replacement.
  if (File(p.join(output.path, 'pubspec.yaml')).existsSync()) {
    stderr.writeln("'dart build' refuses to delete your project.");
    return 128;
  }
  final packages = await DartNativeAssetsBuilder.loadPackageConfig(request.packageConfigUri);
  if (packages == null) return 254;
  final firstPackage = packages.packageOf(request.executables.first.sourceEntryPoint);
  final runPackageName = request.runPackageName ?? firstPackage?.name;
  if (runPackageName == null || packages[runPackageName] == null) {
    stderr.writeln('Error: Entry point does not reside in a resolved package; use --root-package.');
    return 255;
  }
  final names = <String>{};
  try {
    for (final executable in request.executables) {
      if (executable.name.isEmpty || p.basename(executable.name) != executable.name ||
          !names.add(executable.name)) {
        throw FormatException('Invalid or duplicate executable name: ${executable.name}');
      }
      if (request.runPackageName == null &&
          packages.packageOf(executable.sourceEntryPoint)?.name != runPackageName) {
        throw const FormatException('All entrypoints must reside in the same package.');
      }
      final source = File.fromUri(executable.sourceEntryPoint).absolute;
      if (p.equals(source.path, output.path) || p.isWithin(output.path, source.path) ||
          p.equals(File.fromUri(request.packageConfigUri).absolute.path, output.path) ||
          p.isWithin(output.path, File.fromUri(request.packageConfigUri).absolute.path)) {
        throw const FormatException('Output directory contains a build input.');
      }
      // Also checks the complete resolved dependency graph for unsupported hooks.
      Project.source(source.path, packageConfig: request.packageConfigUri.toFilePath());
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
    final bin = Directory(p.join(output.path, 'bundle/bin'))..createSync(recursive: true);
    Directory(p.join(output.path, 'bundle/lib')).createSync();
    for (final executable in request.executables) {
      final artifact = p.join(bin.path, executable.name);
      await build(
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
          recordedUses: request.recordUseEnabled
              ? p.join(work.path, 'recorded_uses.json') : null,
        ),
        behavior: MainBehavior(),
        emitter: ExecutableEmitter(outputFile: artifact),
        resources: resources,
      );
      if (!quiet && request.logGenerated) stdout.writeln('Generated: $artifact');
    }
    succeeded = true;
    return 0;
  } catch (error, stack) {
    stderr.writeln('Error: CLI bundle compilation failed\n$error');
    if (request.verbose) stderr.writeln(stack);
    stderr.writeln('Build diagnostics: ${work.path}');
    return 254;
  } finally {
    if (succeeded) work.deleteSync(recursive: true);
  }
}
