/// Ordered, in-memory Kernel passes before VM AOT global transformations.
library;

import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:kernel/ast.dart' show Component;

export 'package:kernel/ast.dart' show Component;

/// One pass may mutate [input] or return a replacement component. The returned
/// object becomes the next pass's input; no binary serialization is inserted.
typedef KernelTransformCallback = FutureOr<Component> Function(
  Component input,
  KernelTransformContext context,
);

/// Per-program facts. This is the final code-generation pass, not signature
/// discovery. Source input has already undergone CFE constant evaluation and
/// modular transforms; inputKernel may already contain additional transforms.
class KernelTransformContext {
  final String programName, target, runtimeMode;
  final bool inputKernel;

  /// Build-owned pipeline root. Null for callers not producing build outputs.
  final String? pipelineOutputDirectory;

  const KernelTransformContext({
    required this.programName,
    required this.target,
    required this.runtimeMode,
    required this.inputKernel,
    this.pipelineOutputDirectory,
  });

  /// Persistent diagnostics for this package and program, separate from work,
  /// logs, symbols and analysis. Rebuilt programs start with an empty directory.
  /// Packages sharing this name share ownership; passes should use subdirectories.
  Directory outputDirectoryForPackage(String packageName) {
    if (!RegExp(r'^[a-z_][a-z0-9_]*$').hasMatch(packageName)) {
      throw ArgumentError.value(
        packageName,
        'packageName',
        'Expected a Dart package name',
      );
    }
    if (programName.isEmpty ||
        programName == '.' ||
        programName == '..' ||
        p.isAbsolute(programName) ||
        p.basename(programName) != programName ||
        programName.contains('\u0000')) {
      throw ArgumentError.value(
        programName,
        'programName',
        'Expected a single path component',
      );
    }
    final root = pipelineOutputDirectory;
    if (root == null)
      throw StateError('No pipeline output directory configured');
    var path = Directory(root).absolute.path;
    for (final part in ['', packageName, programName]) {
      if (part.isNotEmpty) path = p.join(path, part);
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.directory) {
        throw StateError(
          'Pipeline output must be a directory, not a link or file: $path',
        );
      }
      Directory(path).createSync(recursive: true);
    }
    return Directory(path);
  }
}

/// A named pass. Names must be nonempty and unique within a pipeline.
class KernelTransform {
  final String name;
  final KernelTransformCallback transform;

  const KernelTransform({required this.name, required this.transform});
}

/// Pipelines are immutable descriptions; callbacks must manage their own state
/// if reused by independent/concurrent builds. Execution within one is serial.
class KernelPipeline {
  final List<KernelTransform> stages;

  KernelPipeline({Iterable<KernelTransform> stages = const []})
    : stages = List.unmodifiable(stages) {
    final names = <String>{};
    for (final stage in this.stages) {
      if (stage.name.trim().isEmpty ||
          stage.name.contains('\n') ||
          stage.name.contains('\r') ||
          stage.name.contains('\u0000') ||
          !names.add(stage.name)) {
        throw ArgumentError.value(
          stage.name,
          'name',
          'Kernel stage names must be nonempty, single-line and unique',
        );
      }
    }
  }

  /// Called by the frontend with its target-specific structural verifier.
  /// Failures stop compilation before TFA/backend invocation. Verification is
  /// structural; preserving Dart semantics and embedding signatures is the
  /// transform author's responsibility. Do not retain/mutate the IR after return.
  Future<Component> run(
    Component input,
    KernelTransformContext context, {
    required void Function(Component) verify,
    void Function(String name, Duration elapsed)? onStage,
  }) async {
    var current = input;
    for (final stage in stages) {
      final watch = Stopwatch()..start();
      try {
        current = await stage.transform(current, context);
        verify(current);
      } catch (error, stack) {
        Error.throwWithStackTrace(
          KernelTransformException(stage.name, error),
          stack,
        );
      }
      onStage?.call(stage.name, watch.elapsed);
    }
    return current;
  }
}

class KernelTransformException implements Exception {
  final String stage;
  final Object cause;

  const KernelTransformException(this.stage, this.cause);

  @override
  String toString() => 'Kernel transform "$stage" failed: $cause';
}
