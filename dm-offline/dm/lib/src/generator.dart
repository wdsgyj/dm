import 'util.dart';
import 'bootstrap_template.dart';

import 'package:path/path.dart' as p;

String probe(List<Map<String, dynamic>> bindings) =>
    '${imports(bindings)}\nvoid main() {}\n';

List<String> libraries(List<Map<String, dynamic>> bindings) =>
    bindings.map((b) => b['library'] as String).toSet().toList();

String imports(List<Map<String, dynamic>> bindings) =>
    libraries(bindings).indexed
        .map((e) => 'import ${quote(e.$2)} as business${e.$1};')
        .join('\n');

String generate(List<Map<String, dynamic>> bindings) {
  final uris = libraries(bindings);
  final cases = <String>[];
  for (final b in bindings) {
    final target =
        'business${uris.indexOf(b['library'])}.${b.containsKey('class') ? '${b['class']}.' : ''}${b['function']}';
    final parameters = b['parameters'] as List;
    final required = b['required_count'] as int;
    final decoded = [
      for (var i = 0; i < parameters.length; ++i)
        '_argument(args, $i, ${kind(parameters[i]['type'])}, ${nullable(parameters[i]['type'])}) as ${parameters[i]['type']}',
    ];
    final returns = b['returns'] as String;
    final isVoid = returns == 'void' || returns == 'Future<void>';
    final calls = [
      for (var count = required; count <= parameters.length; ++count)
        '            case $count: ${isVoid ? 'await Future<void>.sync(() => $target(${decoded.take(count).join(', ')})); result = null;' : 'result = await $target(${decoded.take(count).join(', ')});'} break;',
    ];
    cases.add('''        case ${quote(b['route'])}:
          if (count < $required || count > ${parameters.length}) throw const _Arguments();
          switch (count) {
${calls.join('\n')}
          }
          outputKind = ${kind(returns)}; nullable = ${isVoid || nullable(returns)};
          break;''');
  }
  return bootstrapTemplate
      .replaceFirst('IMPORTS', imports(bindings))
      .replaceFirst('CASES', cases.join('\n'));
}

String base(String type) =>
    type.startsWith('Future<') ? type.substring(7, type.length - 1) : type;

bool nullable(String type) => base(type).endsWith('?');

int kind(String type) {
  final t = base(type).replaceAll('?', '');
  return const {
        'void': 0,
        'bool': 1,
        'int': 2,
        'double': 3,
        'String': 4,
        'Uint8List': 5,
      }[t] ??
      (throw FormatException('Unsupported type $type'));
}

String mainProbe(Map<String, dynamic> binding) {
  final library = binding['library'] as String;
  // Dart import/export strings contain URIs, while source-only API requests
  // carry filesystem paths (including literal %, # and ? characters).
  final uri = p.isAbsolute(library) ? Uri.file(library).toString() : library;
  return "export ${quote(uri)} show main;\n";
}
