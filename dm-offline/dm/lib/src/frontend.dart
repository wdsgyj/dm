import 'package:vm/kernel_front_end.dart' as frontend;
import 'package:kernel/verifier.dart' show verifyComponent, VerificationStage;
import 'kernel_pipeline.dart';

// Compile the upstream Dart frontend into dm's own AOT program. The callback
// belongs to this invocation only, and runs before the VM global transforms.
Future<int> compileKernel(List<String> arguments, {
  KernelPipeline? pipeline,
  KernelTransformContext? context,
  void Function(String name, Duration elapsed)? onStage,
}) {
  if (pipeline != null && pipeline.stages.isNotEmpty && context == null) {
    throw ArgumentError('A Kernel pipeline requires per-program context');
  }
  return frontend.runCompiler(
    frontend.createCompilerArgParser().parse(arguments),
    'dm gen_kernel --platform <platform.dill> [options] <entry.dart>',
    beforeGlobalTransformations: pipeline == null || pipeline.stages.isEmpty ? null
      : (component, target) => pipeline.run(component, context!,
          verify: (ir) => verifyComponent(target,
            VerificationStage.afterModularTransformations, ir),
          onStage: onStage),
  );
}
