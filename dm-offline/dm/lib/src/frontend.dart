import 'package:vm/kernel_front_end.dart' as frontend;
import 'package:kernel/verifier.dart' show verifyComponent, VerificationStage;
import 'package:kernel/text/ast_to_text.dart'
    show globalDebuggingNames, NameSystem;
import 'package:kernel/src/tool/batch_util.dart' as batch;

import 'kernel_pipeline.dart';

// Match vm/bin/gen_kernel.dart's CLI lifecycle. Batch mode belongs to the raw
// tool entry point, not to the per-program compiler API used by build pipelines.
Future<int> runGenKernel(List<String> arguments) async {
  if (arguments.isEmpty || arguments.last != '--batch') {
    return compileKernel(arguments);
  }
  await batch.runBatch((arguments) async {
    final code = await compileKernel(arguments);
    // Do not retain ASTs through the global debug name tables between jobs.
    globalDebuggingNames = NameSystem();
    switch (code) {
      case frontend.successExitCode:
        return batch.CompilerOutcome.Ok;
      case frontend.compileTimeErrorExitCode:
      case frontend.badUsageExitCode:
        return batch.CompilerOutcome.Fail;
      default:
        throw 'Could not obtain correct exit code from compiler.';
    }
  });
  return 0;
}

// Compile the upstream Dart frontend into dm's own AOT program. The callback
// belongs to this invocation only, and runs before the VM global transforms.
Future<int> compileKernel(
  List<String> arguments, {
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
    beforeGlobalTransformations: pipeline == null || pipeline.stages.isEmpty
        ? null
        : (component, target) => pipeline.run(
            component,
            context!,
            verify: (ir) => verifyComponent(
              target,
              VerificationStage.afterModularTransformations,
              ir,
            ),
            onStage: onStage,
          ),
  );
}
