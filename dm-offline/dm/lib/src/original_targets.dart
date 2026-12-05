import 'dart:io';

import 'package:code_assets/code_assets.dart' hide Sanitizer;
import 'package:dartdev/src/commands/compile.dart' show Sanitizer;
import 'package:dartdev/src/target.dart' show Target;

import 'build_options.dart' show executableTargets;
import 'resources.dart';
import 'util.dart';

/// Resolve partial target options using the same host defaults as dartdev.
/// Keep the original Target validation (including invalid OS/arch pairs).
Target originalCompileTarget(String? os, String? architecture) {
  final host = Target.current;
  return Target.fromArchitectureAndOS(
    architecture == null
        ? host.architecture
        : Architecture.fromString(architecture),
    os == null ? host.os : OS.fromString(os),
  );
}

String originalTargetName(Target target) =>
    '${target.os.name}-${target.architecture.name}';

/// A snapshot needs a host-runnable backend. An executable additionally needs
/// a runtime for that exact target ABI and an existing executable linker.
/// In particular the Linux backend does not make the OHOS runtime a Linux one.
String? originalTargetError(
  Resources resources,
  Target? target,
  Sanitizer sanitizer, {
  bool snapshot = false,
}) {
  final name = originalTargetName(target ?? Target.current);
  final sdk = readJson(resources.path('sdk.json'));
  if (sanitizer != Sanitizer.none) {
    return 'Unsupported target sanitizer ${sanitizer.name}: this offline SDK '
        'has no matching instrumented backend/runtime.';
  }
  final modules = sdk['native_commands'] as Map<String, dynamic>;
  final hasBackend = modules.values.any(
    (module) =>
        module['target'] == name &&
        module['runtime_mode'] == 'release' &&
        module['cli_symbol'] is String,
  );
  if (!hasBackend) {
    return 'Unsupported target platform $name: this offline SDK has no '
        'linked Release gen_snapshot backend for this target.';
  }
  if (snapshot) return null;
  final runtime = sdk['runtimes']?[name]?['release'];
  if (runtime == null) {
    return 'Unsupported target platform $name for executable output: this '
        'offline SDK has no matching libdm_runtime.a. A snapshot backend alone '
        'does not provide a target runtime.';
  }
  if (!executableTargets.contains(name)) {
    return 'Unsupported target platform $name for executable output: this '
        'offline SDK has no executable linker for this target.';
  }
  if (!File(resources.path(runtime['archive'] as String)).existsSync()) {
    return 'Missing Release runtime archive for $name: ${runtime['archive']}.';
  }
  return null;
}
