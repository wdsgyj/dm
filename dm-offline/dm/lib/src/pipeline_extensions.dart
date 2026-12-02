import 'dart:convert';
import 'dart:io';

import 'package:dm_constant_obfuscation/dm_constant_obfuscation.dart';

import 'kernel_pipeline.dart';

/// Built-in transforms are opt-in in both runtime modes. Registration order is
/// execution order; command-line selector order only determines enabled state.
const pipelineExtensionDefaults = <String, bool>{'constant-obfuscation': false};

/// Resolve repeatable, comma-separated selectors. A bare name or +name enables
/// a transform; -name disables it. The last selector for each name wins.
/// Unknown/empty selectors are errors, including explicitly disabled names.
Map<String, bool> resolvePipelineExtensions(Iterable<String> selectors) {
  final states = Map<String, bool>.of(pipelineExtensionDefaults);
  for (final selector in selectors) {
    for (final item in selector.split(',')) {
      final token = item.trim();
      final prefixed = token.startsWith('+') || token.startsWith('-');
      final name = prefixed ? token.substring(1) : token;
      if (!states.containsKey(name)) {
        throw FormatException(
          'Invalid -pipeline extension: "$token". Available: '
          '${states.keys.join(', ')}. Use +name to enable or -name to disable.',
        );
      }
      states[name] = !token.startsWith('-');
    }
  }
  return Map.unmodifiable(states);
}

/// Built-in stages run before explicit API stages. Arbitrary runtime plugin
/// loading is not supported; new implementations must be linked into the tool.
KernelPipeline configuredKernelPipeline(
  Iterable<String> selectors, {
  KernelPipeline? additional,
}) {
  final states = resolvePipelineExtensions(selectors);
  return KernelPipeline(
    stages: [
      if (states['constant-obfuscation']!)
        KernelTransform(
          name: 'constant-obfuscation',
          transform: (component, context) => ConstantObfuscator(
            onReport: (report) {
              final directory = context.outputDirectoryForPackage(
                'dm_constant_obfuscation',
              );
              File('${directory.path}/report.json').writeAsStringSync(
                '${const JsonEncoder.withIndent('  ').convert(report.toJson())}\n',
              );
              File('${directory.path}/report.txt')
                  .writeAsStringSync(report.toText());
            },
          ).transform(component),
        ),
      ...?additional?.stages,
    ],
  );
}

const pipelineOptionHelp =
    'Enable/disable built-in Kernel extensions: +name,-name (comma-separated, '
    'repeatable; last setting wins). Available: constant-obfuscation (off).';
