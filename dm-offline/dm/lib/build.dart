/// Shared AOT build API. CLI parsing is only an adapter to BuildRequest.
library;

import 'src/build_model.dart';
import 'src/compiler.dart';
import 'src/resources.dart';
import 'src/kernel_pipeline.dart';

export 'src/build_model.dart';
export 'src/kernel_pipeline.dart';
export 'src/pipeline_extensions.dart'
    show pipelineExtensionDefaults, resolvePipelineExtensions;
export 'src/resources.dart' show Resources;
export 'src/project.dart' show Project;
export 'src/util.dart' show Runner;

Future<BuildResult> build(
  BuildRequest request, {
  required BuildBehavior behavior,
  required ArtifactEmitter emitter,
  Resources? resources,
  KernelPipeline? pipeline,
}) async {
  final inputs = resources ?? Resources.open();
  try {
    final compiler = Compiler.fromRequest(
      request,
      inputs,
      behavior: behavior,
      emitter: emitter,
      pipeline: pipeline,
    );
    await compiler.initialize();
    await compiler.compile();
    return BuildResult(compiler.artifacts);
  } finally {
    if (resources == null) inputs.close();
  }
}
