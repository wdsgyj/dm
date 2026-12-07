import 'dart:io';

import 'package:kernel/ast.dart';
import 'package:kernel/binary/ast_from_binary.dart';

import 'util.dart';

String typeName(DartType type, {bool returns = false}) {
  if (type is VoidType && returns) return 'void';
  if (type is! InterfaceType) fail('Unsupported type: $type');
  final uri = type.classNode.enclosingLibrary.importUri.toString();
  final name = type.classNode.name;
  final nullable = type.nullability == Nullability.nullable;
  if (returns &&
      uri == 'dart:async' &&
      name == 'Future' &&
      !nullable &&
      type.typeArguments.length == 1) {
    return 'Future<${typeName(type.typeArguments.single, returns: true)}>';
  }
  final allowed =
      (uri == 'dart:core' &&
          const ['bool', 'int', 'double', 'String'].contains(name)) ||
      (uri == 'dart:typed_data' && name == 'Uint8List');
  if (!allowed || type.typeArguments.isNotEmpty)
    fail('Unsupported type: $type');
  return '$name${nullable ? '?' : ''}';
}

List<Map<String, dynamic>> infer(
  String kernel,
  List<Map<String, dynamic>> specs,
) {
  final component = Component();
  BinaryBuilder(File(kernel).readAsBytesSync()).readComponent(component);
  if (component.libraries
      .where((l) => l.importUri.scheme != 'dart')
      .any(
        (l) => l.dependencies.any(
          (d) =>
              d.importedLibraryReference.canonicalName?.name == 'dart:mirrors',
        ),
      ))
    fail('dart:mirrors is unsupported (including transitive imports)');
  return specs.map((spec) {
    final uri = Uri.parse(spec['library']);
    final library = component.libraries
        .where((l) => l.fileUri == uri || l.importUri == uri)
        .firstOrNull;
    if (library == null) fail('Export library not found: $uri');
    final className = spec['class'] as String?;
    Iterable<Procedure> procedures = library.procedures;
    if (className != null) {
      final cls = library.classes.where((c) => c.name == className).firstOrNull;
      if (cls == null) fail('Public class not found: $className in $uri');
      if (cls.typeParameters.isNotEmpty)
        fail('Generic classes are unsupported: $className');
      procedures = cls.procedures;
    }
    final name = spec['function'] as String;
    final member = procedures
        .where((p) => p.name.text == name && p.kind == ProcedureKind.Method)
        .firstOrNull;
    if (member == null || (className != null && !member.isStatic))
      fail('Not a declared public top-level/static function: $uri::$name');
    final f = member.function;
    if (f.typeParameters.isNotEmpty)
      fail('Generic functions are unsupported: $name');
    if (f.namedParameters.isNotEmpty)
      fail('Named parameters are unsupported: $name');
    if (f.positionalParameters.length > 32)
      fail('At most 32 positional parameters: $name');
    return {
      ...spec,
      'parameters': [
        for (var i = 0; i < f.positionalParameters.length; ++i)
          {
            'type': typeName(f.positionalParameters[i].type),
            'optional': i >= f.requiredParameterCount,
          },
      ],
      'required_count': f.requiredParameterCount,
      'returns': typeName(f.returnType, returns: true),
    };
  }).toList();
}

/// The probe exports the real main, so CFE owns namespace and signature rules.
List<Map<String, dynamic>> inferMain(
  String kernel,
  List<Map<String, dynamic>> specs,
) {
  final component = Component();
  BinaryBuilder(File(kernel).readAsBytesSync()).readComponent(component);
  if (component.mainMethod == null)
    fail('Executable entry does not export a valid main');
  if (component.libraries
      .where((l) => l.importUri.scheme != 'dart')
      .any(
        (l) => l.dependencies.any(
          (d) =>
              d.importedLibraryReference.canonicalName?.name == 'dart:mirrors',
        ),
      ))
    fail('dart:mirrors is unsupported (including transitive imports)');
  return specs;
}
