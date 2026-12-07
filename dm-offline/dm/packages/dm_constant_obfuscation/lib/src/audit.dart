part of '../dm_constant_obfuscation.dart';

/// One original IR occurrence. Source coordinates are one-based and nullable.
/// Nested constant DAG values no longer have their own source coordinates.
class ConstantObfuscationEntry {
  final String? file;
  final int? line, column;
  final String locationPrecision, kind, constantPath, reason;
  final bool converted;

  const ConstantObfuscationEntry({
    required this.file,
    required this.line,
    required this.column,
    required this.locationPrecision,
    required this.kind,
    required this.constantPath,
    required this.reason,
    required this.converted,
  });

  String get reasonText => _reasons[reason] ?? reason;

  Map<String, Object?> toJson() => {
    'file': file,
    'line': line,
    'column': column,
    'location_precision': locationPrecision,
    'kind': kind,
    'constant_path': constantPath,
    'status': converted ? 'converted' : 'skipped',
    'reason': reason,
    'reason_text': reasonText,
  };
}

const _reasons = {
  'runtime_recovery': '已替换为运行时恢复表达式',
  'parameter_default': '参数默认值必须保持为编译期常量',
  'annotation': '注解及其内容必须保持为编译期常量',
  'const_constructor': 'const 构造器的初始化及默认值必须保持常量语义',
  'const_instance_field': '支持 const 构造器的实例字段初始化必须保持常量语义',
  'switch_label': 'switch 标签必须保持编译期常量',
  'constant_pattern': '常量模式必须保持编译期常量',
  'nested_constant': '嵌套于保留的 const 对象或集合，不能替换为运行时调用',
  'unsupported_type': '此常量类型不在字符串或字节序列转换范围内',
  'byte_out_of_range': '整数序列包含不在 0..255 范围内的值',
  'disabled': '对应种类的转换已关闭',
  'below_minimum': '长度小于配置的最小转换长度',
  'library_excluded': '此库被 includeLibrary 配置排除',
  'constant_context': '此表达式仍处于必须保留的常量上下文',
  'not_rewritten': '此 IR 出现位置未被转换器改写',
};

class _AuditOccurrence {
  final Expression source;
  final String kind, path;
  final String? context;
  String reason;
  bool converted = false;
  final String? file;
  final int? line, column;
  final String precision;

  _AuditOccurrence(
    this.source,
    this.kind,
    this.path,
    this.context,
    this.reason,
    this.file,
    this.line,
    this.column,
    this.precision,
  );
}

/// Read original IR before mutation so injected helpers and encrypted payloads
/// cannot pollute counts or erase locations. Preserved contexts are read-only.
class _ConstantAudit extends RecursiveVisitor {
  final ConstantObfuscator options;
  final CoreTypes core;
  final selectedLibraries = <Library>{};
  final _occurrences = <_AuditOccurrence>[];
  final _bySource = Map<Expression, List<_AuditOccurrence>>.identity();
  String? _context;

  _ConstantAudit(this.options, Component component)
    : core = CoreTypes(component);

  Iterable<ConstantObfuscationEntry> get entries sync* {
    for (final item in _occurrences) {
      yield ConstantObfuscationEntry(
        file: item.file,
        line: item.line,
        column: item.column,
        locationPrecision: item.precision,
        kind: item.kind,
        constantPath: item.path,
        reason: item.reason,
        converted: item.converted,
      );
    }
  }

  void scanLibrary(Library library, bool selected) {
    if (selected) selectedLibraries.add(library);
    _within(selected ? null : 'library_excluded', () => library.accept(this));
  }

  void markConverted(Expression source) {
    final records = _bySource[source];
    if (records == null ||
        records.length != 1 ||
        records.single.context != null) {
      throw StateError(
        'Converted expression has no unique executable audit occurrence',
      );
    }
    records.single
      ..converted = true
      ..reason = 'runtime_recovery';
  }

  void _within(String? reason, void Function() visit) {
    final before = _context;
    _context ??= reason;
    try {
      visit();
    } finally {
      _context = before;
    }
  }

  void _annotations(List<Expression> annotations) => _within('annotation', () {
    for (final value in annotations) value.accept(this);
  });

  void _add(Expression source, String kind, String reason, [String path = '']) {
    Location? location;
    try {
      location = source.location;
    } on RangeError {
      /* synthesized offset */
    }
    Uri? file = location?.file;
    for (
      TreeNode? node = source;
      file == null && node != null;
      node = node.parent
    ) {
      if (node is FileUriNode) file = node.fileUri;
    }
    final known = location != null && location.line > 0 && location.column > 0;
    final entry = _AuditOccurrence(
      source,
      kind,
      path,
      _context,
      _context ?? reason,
      file?.toString(),
      known ? location.line : null,
      known ? location.column : null,
      !known
          ? 'unknown'
          : path.isNotEmpty || source.fileOffset == TreeNode.noOffset
          ? 'enclosing'
          : 'exact',
    );
    _occurrences.add(entry);
    (_bySource[source] ??= []).add(entry);
  }

  String _stringReason(String value) => !options.strings
      ? 'disabled'
      : value.length < options.minimumStringLength
      ? 'below_minimum'
      : 'not_rewritten';

  String _bytesReason(List<int> values) => !options.bytes
      ? 'disabled'
      : values.any((v) => v < 0 || v > 255)
      ? 'byte_out_of_range'
      : values.length < options.minimumByteLength
      ? 'below_minimum'
      : 'not_rewritten';

  @override
  void visitLibrary(Library node) {
    _annotations(node.annotations);
    for (final declaration in <Annotatable>[
      ...node.typedefs,
      ...node.extensions,
      ...node.extensionTypeDeclarations,
    ]) {
      _annotations(declaration.annotations);
    }
    for (final field in node.fields) field.accept(this);
    for (final procedure in node.procedures) procedure.accept(this);
    for (final cls in node.classes) cls.accept(this);
  }

  @override
  void visitClass(Class node) {
    _annotations(node.annotations);
    for (final parameter in node.typeParameters)
      _annotations(parameter.annotations);
    for (final field in node.fields) field.accept(this);
    for (final procedure in node.procedures) procedure.accept(this);
    for (final constructor in node.constructors) constructor.accept(this);
  }

  @override
  void visitProcedure(Procedure node) {
    _annotations(node.annotations);
    node.function.accept(this);
  }

  @override
  void visitFunctionNode(FunctionNode node) {
    for (final parameter in node.typeParameters)
      _annotations(parameter.annotations);
    for (final parameter in [
      ...node.positionalParameters,
      ...node.namedParameters,
    ]) {
      _annotations(parameter.annotations);
      // Implicit null defaults are compiler bookkeeping, not source constants.
      if (parameter.hasDeclaredDefaultValue) {
        _within(
          'parameter_default',
          () => parameter.defaultValue?.accept(this),
        );
      }
    }
    node.body?.accept(this);
  }

  @override
  void visitConstructor(Constructor node) {
    _annotations(node.annotations);
    _within(node.isConst ? 'const_constructor' : null, () {
      for (final initializer in node.initializers) initializer.accept(this);
      node.function.accept(this);
    });
  }

  @override
  void visitField(Field node) {
    _annotations(node.annotations);
    final preserved =
        !node.isStatic &&
        (node.enclosingClass?.constructors.any((c) => c.isConst) ?? false);
    _within(
      preserved ? 'const_instance_field' : null,
      () => node.initializer?.accept(this),
    );
  }

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    _annotations(node.variable.annotations);
    node.variable.initializer?.accept(this);
  }

  @override
  void visitSwitchCase(SwitchCase node) {
    _within('switch_label', () {
      for (final expression in node.expressions) expression.accept(this);
    });
    node.body.accept(this);
  }

  @override
  void visitConstantPattern(ConstantPattern node) =>
      _within('constant_pattern', () => node.visitChildren(this));

  @override
  void visitStringLiteral(StringLiteral node) =>
      _add(node, 'string', _stringReason(node.value));

  @override
  void visitIntLiteral(IntLiteral node) =>
      _add(node, 'int', 'unsupported_type');

  @override
  void visitDoubleLiteral(DoubleLiteral node) =>
      _add(node, 'double', 'unsupported_type');

  @override
  void visitBoolLiteral(BoolLiteral node) =>
      _add(node, 'bool', 'unsupported_type');

  @override
  void visitNullLiteral(NullLiteral node) =>
      _add(node, 'null', 'unsupported_type');

  @override
  void visitSymbolLiteral(SymbolLiteral node) =>
      _add(node, 'symbol', 'unsupported_type');

  @override
  void visitTypeLiteral(TypeLiteral node) =>
      _add(node, 'type', 'unsupported_type');

  @override
  void visitStaticTearOff(StaticTearOff node) =>
      _add(node, 'tear_off', 'unsupported_type');

  @override
  void visitConstructorTearOff(ConstructorTearOff node) =>
      _add(node, 'tear_off', 'unsupported_type');

  @override
  void visitRedirectingFactoryTearOff(RedirectingFactoryTearOff node) =>
      _add(node, 'tear_off', 'unsupported_type');

  @override
  void visitTypedefTearOff(TypedefTearOff node) =>
      _add(node, 'tear_off', 'unsupported_type');

  @override
  void visitConstantExpression(ConstantExpression node) =>
      _constant(node.constant, node, '', <Constant>{});

  void _constant(
    Constant value,
    Expression source,
    String path,
    Set<Constant> active,
  ) {
    if (!active.add(value)) return;
    try {
      if (value is StringConstant) {
        _add(
          source,
          'string',
          path.isEmpty ? _stringReason(value.value) : 'nested_constant',
          path,
        );
      } else if (value is ListConstant &&
          value.typeArgument == core.intNonNullableRawType &&
          value.entries.every((e) => e is IntConstant)) {
        final values = value.entries
            .cast<IntConstant>()
            .map((e) => e.value)
            .toList();
        _add(
          source,
          'immutable_bytes',
          path.isEmpty ? _bytesReason(values) : 'nested_constant',
          path,
        );
      } else {
        final children = <(String, Constant)>[];
        if (value is ListConstant) {
          for (var i = 0; i < value.entries.length; i++)
            children.add(('elements[$i]', value.entries[i]));
        } else if (value is SetConstant) {
          for (var i = 0; i < value.entries.length; i++)
            children.add(('elements[$i]', value.entries[i]));
        } else if (value is MapConstant) {
          for (var i = 0; i < value.entries.length; i++) {
            children.add(('keys[$i]', value.entries[i].key));
            children.add(('values[$i]', value.entries[i].value));
          }
        } else if (value is InstanceConstant) {
          // Numeric field indices avoid placing user-controlled names in reports.
          var i = 0;
          for (final field in value.fieldValues.values)
            children.add(('fields[${i++}]', field));
        } else if (value is RecordConstant) {
          for (var i = 0; i < value.positional.length; i++)
            children.add(('positional[$i]', value.positional[i]));
          var i = 0;
          for (final field in value.named.values)
            children.add(('named[${i++}]', field));
        }
        if (children.isEmpty) {
          final kind = value is IntConstant
              ? 'int'
              : value is DoubleConstant
              ? 'double'
              : value is BoolConstant
              ? 'bool'
              : value is NullConstant
              ? 'null'
              : value is SymbolConstant
              ? 'symbol'
              : value is TypeLiteralConstant
              ? 'type'
              : value is TearOffConstant || value is TypedefTearOffConstant
              ? 'tear_off'
              : value is InstantiationConstant
              ? 'instantiation'
              : value is InstanceConstant
              ? 'instance'
              : value is ListConstant
              ? 'list'
              : value is SetConstant
              ? 'set'
              : value is MapConstant
              ? 'map'
              : value is RecordConstant
              ? 'record'
              : value is UnevaluatedConstant
              ? 'unevaluated'
              : 'other';
          _add(source, kind, 'unsupported_type', path);
        } else {
          for (final (key, child) in children) {
            _constant(child, source, path.isEmpty ? key : '$path.$key', active);
          }
        }
      }
    } finally {
      active.remove(value);
    }
  }

  bool _sequence(
    List<Expression> expressions,
    DartType type,
    Expression source, {
    bool isConst = false,
  }) {
    if (type != core.intNonNullableRawType) return false;
    final values = <int>[];
    for (final expression in expressions) {
      if (expression is IntLiteral) {
        values.add(expression.value);
      } else if (expression is ConstantExpression &&
          expression.constant is IntConstant) {
        values.add((expression.constant as IntConstant).value);
      } else {
        return false;
      }
    }
    _within(
      isConst ? 'constant_context' : null,
      () => _add(
        source,
        isConst ? 'immutable_bytes' : 'mutable_bytes',
        _bytesReason(values),
      ),
    );
    return true;
  }

  @override
  void visitListLiteral(ListLiteral node) {
    if (!_sequence(
      node.expressions,
      node.typeArgument,
      node,
      isConst: node.isConst,
    )) {
      _within(
        node.isConst ? 'constant_context' : null,
        () => node.visitChildren(this),
      );
    }
  }

  @override
  void visitStaticInvocation(StaticInvocation node) {
    final target = node.target;
    if (target.enclosingLibrary == core.coreLibrary &&
        target.enclosingClass?.name == '_GrowableList' &&
        RegExp(r'^_literal[1-8]$').hasMatch(target.name.text) &&
        node.arguments.types.length == 1 &&
        node.arguments.named.isEmpty &&
        node.arguments.positional.length ==
            int.parse(target.name.text.substring(8)) &&
        _sequence(node.arguments.positional, node.arguments.types.single, node))
      return;
    node.visitChildren(this);
  }
}
