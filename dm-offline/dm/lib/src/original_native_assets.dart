import 'dart:io';

import 'package:dartdev/src/native_assets.dart';
import 'package:path/path.dart' as p;

// dart compile only rejects build hooks for bin entrypoints in the selected
// package's non-dev dependency graph. Kernel/JIT compilation does not build
// assets; dart run/test/build/install own their respective upstream pipelines.
Future<int> checkOriginalCompileHooks(
  String source, {
  required bool nativeAssetsExperimentEnabled,
  required bool verbose,
}) async {
  final sourceUri = File(source).absolute.uri;
  final configUri = await DartNativeAssetsBuilder.ensurePackageConfig(
    sourceUri.resolve('.'),
  );
  if (configUri == null) return 0;
  final packages = await DartNativeAssetsBuilder.loadPackageConfig(configUri);
  if (packages == null) return 254;
  final package = packages.packageOf(sourceUri);
  if (package == null ||
      !p.isWithin(
        p.canonicalize(p.join(package.root.toFilePath(), 'bin')),
        p.canonicalize(source),
      ))
    return 0;
  final builder = DartNativeAssetsBuilder(
    pubspecUri: await DartNativeAssetsBuilder.findWorkspacePubspec(configUri),
    packageConfigUri: configUri,
    packageConfig: packages,
    runPackageName: package.name,
    includeDevDependencies: false,
    dataAssetsExperimentEnabled: false,
    verbose: verbose,
  );
  if (!nativeAssetsExperimentEnabled) {
    return await builder.warnOnNativeAssets() ? 255 : 0;
  }
  if (await builder.hasHooks()) {
    stderr.writeln(
      "'dart compile' does not support build hooks, use 'dart build' instead.\n"
      'Packages with build hooks: ${(await builder.packagesWithBuildHooks()).join(', ')}.',
    );
    return 255;
  }
  return 0;
}
