/// Opt-in Kernel rewriting with lazy, per-isolate runtime recovery.
library;

import 'dart:math';

import 'package:kernel/ast.dart';
import 'package:kernel/core_types.dart';

part 'src/audit.dart';

/// Diagnostics contain locations and classifications, never plaintext or keys.
class ConstantObfuscationReport {
  final int strings,
      immutableBytes,
      mutableBytes,
      cachedValues,
      preservedContexts;
  final List<ConstantObfuscationEntry> entries;

  ConstantObfuscationReport({
    required this.strings,
    required this.immutableBytes,
    required this.mutableBytes,
    required this.cachedValues,
    required this.preservedContexts,
    Iterable<ConstantObfuscationEntry> entries = const [],
  }) : entries = List.unmodifiable(entries);

  int get converted => entries.where((e) => e.converted).length;

  int get skipped => entries.length - converted;

  int get targetConstants => entries
      .where((e) => e.kind == 'string' || e.kind.endsWith('bytes'))
      .length;

  double get convertedPercent =>
      entries.isEmpty ? 0 : 100 * converted / entries.length;

  double get targetConvertedPercent =>
      targetConstants == 0 ? 0 : 100 * converted / targetConstants;

  Map<String, Object?> toJson() => {
    'schema': 1,
    'scope': 'non-dart libraries before TFA; original IR occurrences, not source literal counts; generated recovery code excluded',
    'counting': 'one record per literal/constant leaf or integer byte-sequence occurrence; nested composite leaves use enclosing locations; byte elements are not counted separately',
    'strings': strings,
    'immutable_bytes': immutableBytes,
    'mutable_bytes': mutableBytes,
    'cached_values': cachedValues,
    'preserved_contexts': preservedContexts,
    'summary': {
      'total': entries.length,
      'converted': converted,
      'skipped': skipped,
      'converted_percent': convertedPercent,
      'target_constants': targetConstants,
      'target_converted_percent': targetConvertedPercent,
      'skipped_by_reason': {
        for (final reason
            in entries
                .where((e) => !e.converted)
                .map((e) => e.reason)
                .toSet()
                .toList()
              ..sort())
          reason: entries
              .where((e) => !e.converted && e.reason == reason)
              .length,
      },
    },
    'entries': entries.map((e) => e.toJson()).toList(),
  };

  String toText() {
    final text = StringBuffer('Constant obfuscation / 常量混淆\n')
      ..writeln(
        'Converted / 已转换: $converted / ${entries.length} (${convertedPercent.toStringAsFixed(2)}%)',
      )
      ..writeln('Skipped / 未转换: $skipped')
      ..writeln(
        'String/byte candidates / 字符串与字节序列: $converted / $targetConstants (${targetConvertedPercent.toStringAsFixed(2)}%)',
      )
      ..writeln(
        'Counts are pre-TFA IR occurrences, not source literal counts. SDK and generated recovery code excluded.',
      )
      ..writeln('计数以转换前 IR 出现次数为准，字节序列整体计一次；嵌套常量可能仅有外围表达式位置。\n');
    for (final entry in entries) {
      text.writeln(
        '${entry.converted ? "CONVERTED 已转换" : "SKIPPED 未转换"} '
        '${entry.file ?? "<unknown>"}:${entry.line ?? "?"}:${entry.column ?? "?"} '
        '[${entry.locationPrecision}] ${entry.kind} ${entry.constantPath} '
        '${entry.reason}: ${entry.reasonText}',
      );
    }
    return text.toString();
  }
}

/// A build-time pass, independent of dm and of platform/runtime wrappers.
///
/// Only executable expressions in selected non-SDK libraries are rewritten.
/// Constant-only contexts stay unchanged. String equality is preserved, but
/// identity with untransformed canonical constants is not guaranteed. Restored
/// const byte lists are shared and unmodifiable; mutable literals remain fresh.
class ConstantObfuscator {
  final bool strings, bytes;
  final int minimumStringLength, minimumByteLength;
  final int? seed;
  final bool Function(Library library)? includeLibrary;
  final void Function(ConstantObfuscationReport report)? onReport;

  ConstantObfuscator({
    this.strings = true,
    this.bytes = true,
    this.seed,
    this.minimumStringLength = 1,
    this.minimumByteLength = 1,
    this.includeLibrary,
    this.onReport,
  }) {
    if (minimumStringLength < 1 || minimumByteLength < 1) {
      throw ArgumentError('Minimum constant lengths must be positive');
    }
  }

  /// Return the same Component after rewriting, ready for the next IR stage.
  /// All mutable compilation state belongs to this call, not this pass object.
  Component transform(Component component) {
    if (component.libraries.any((lib) => lib.importUri == _runtimeUri)) {
      throw StateError('Constant obfuscation already ran on this Component');
    }
    final audit = _ConstantAudit(this, component);
    for (final library in component.libraries) {
      if (library.importUri.scheme != 'dart') {
        audit.scanLibrary(library, includeLibrary?.call(library) ?? true);
      }
    }
    final rewrite = _Rewrite(this, component, audit);
    for (final library in component.libraries.toList()) {
      if (audit.selectedLibraries.contains(library)) {
        final before =
            rewrite.stringCount +
            rewrite.constByteCount +
            rewrite.mutableByteCount;
        library.accept(rewrite);
        if (before !=
            rewrite.stringCount +
                rewrite.constByteCount +
                rewrite.mutableByteCount) {
          library.dependencies.add(
            LibraryDependency.import(rewrite.helper!)..parent = library,
          );
        }
      }
    }
    if (rewrite.helper != null) {
      rewrite.helper!.accept(_GeneratedLocations());
      component.uriToSource[_generatedSource] = Source.emptySource(
        [0],
        _runtimeUri,
        _generatedSource,
      );
      component.libraries.add(rewrite.helper!..parent = component);
    }
    onReport?.call(
      ConstantObfuscationReport(
        strings: rewrite.stringCount,
        immutableBytes: rewrite.constByteCount,
        mutableBytes: rewrite.mutableByteCount,
        cachedValues: rewrite.cache.length,
        preservedContexts: rewrite.preserved,
        entries: audit.entries,
      ),
    );
    return component;
  }
}

class _GeneratedLocations extends RecursiveVisitor {
  @override
  void defaultTreeNode(TreeNode node) {
    node.fileOffset = 0;
    if (node is Member) node.fileEndOffset = 0;
    if (node is FunctionNode) node.fileEndOffset = 0;
    node.visitChildren(this);
  }
}

final _runtimeUri = Uri.parse('dm-constant-obfuscation:runtime');

// A synthetic SDK extension source, not a filesystem input for depfiles.
final _generatedSource = Uri.parse(
  'org-dartlang-sdk:///dm_constant_obfuscation/generated.dart',
);

class _Rewrite extends Transformer {
  final ConstantObfuscator options;
  final CoreTypes core;
  final _ConstantAudit audit;
  final Random random;
  final cache = <String, Field>{};
  int stringCount = 0, constByteCount = 0, mutableByteCount = 0, preserved = 0;
  Library? helper;
  late Procedure decodeUnits, decodeString, decodeBytes;
  late final intType = core.intNonNullableRawType;
  late final stringType = core.stringNonNullableRawType;
  late final listType = InterfaceType(
    core.listClass,
    Nullability.nonNullable,
    DartTypeList(intType),
  );

  _Rewrite(this.options, Component component, this.audit)
    : core = CoreTypes(component),
      random = options.seed == null ? Random.secure() : Random(options.seed);

  // Traverse declarations without ever rewriting their metadata or defaults.
  @override
  TreeNode visitLibrary(Library node) {
    for (final field in node.fields) field.accept(this);
    for (final procedure in node.procedures) procedure.accept(this);
    for (final cls in node.classes) cls.accept(this);
    preserved += node.annotations.length;
    return node;
  }

  @override
  TreeNode visitClass(Class node) {
    for (final field in node.fields) field.accept(this);
    for (final procedure in node.procedures) procedure.accept(this);
    for (final constructor in node.constructors) constructor.accept(this);
    preserved += node.annotations.length;
    return node;
  }

  @override
  TreeNode visitProcedure(Procedure node) {
    preserved += node.annotations.length;
    node.function.accept(this);
    return node;
  }

  @override
  TreeNode visitFunctionNode(FunctionNode node) {
    preserved += [
      ...node.positionalParameters,
      ...node.namedParameters,
    ].where((p) => p.defaultValue != null).length;
    if (node.body != null) node.body = transform(node.body!)..parent = node;
    return node;
  }

  @override
  TreeNode visitConstructor(Constructor node) {
    preserved += node.annotations.length;
    if (node.isConst) {
      preserved++;
      return node;
    }
    transformList(node.initializers, node);
    node.function.accept(this);
    return node;
  }

  @override
  TreeNode visitField(Field node) {
    preserved += node.annotations.length;
    if (!node.isStatic &&
        (node.enclosingClass?.constructors.any((c) => c.isConst) ?? false)) {
      if (node.initializer != null) preserved++;
      return node;
    }
    if (node.initializer != null) {
      final previous = node.initializer!;
      node.initializer = transform(previous)..parent = node;
      if (node.isConst && !identical(previous, node.initializer)) {
        node.isConst = false;
        node.isFinal = true;
      }
    }
    return node;
  }

  @override
  TreeNode visitVariableDeclaration(VariableDeclaration node) {
    final variable = node.variable;
    // Avoid variable annotations as well as parameter defaults.
    if (variable.initializer != null) {
      final previous = variable.initializer!;
      variable.initializer = transform(previous)..parent = variable;
      if (variable.isConst && !identical(previous, variable.initializer)) {
        variable.isConst = false;
        variable.isFinal = true;
      }
    }
    return node;
  }

  @override
  TreeNode visitSwitchCase(SwitchCase node) {
    preserved += node.expressions.length;
    node.body = transform(node.body)..parent = node;
    return node;
  }

  @override
  TreeNode visitConstantPattern(ConstantPattern node) {
    preserved++;
    return node;
  }

  @override
  TreeNode visitStringLiteral(StringLiteral node) =>
      _string(node.value, node) ?? node;

  Expression? _string(String value, Expression source) {
    if (!options.strings || value.length < options.minimumStringLength)
      return null;
    audit.markConverted(source);
    stringCount++;
    return _cached('s$value', value.codeUnits, true)
      ..fileOffset = source.fileOffset;
  }

  bool _intType(DartType type) => type == intType;

  bool _byteValues(List<int> values) =>
      values.length >= options.minimumByteLength &&
      values.every((value) => value >= 0 && value <= 255);

  @override
  TreeNode visitConstantExpression(ConstantExpression node) {
    final value = node.constant;
    if (value is StringConstant) return _string(value.value, node) ?? node;
    if (options.bytes &&
        value is ListConstant &&
        _intType(value.typeArgument) &&
        value.entries.every((e) => e is IntConstant)) {
      final values = value.entries
          .cast<IntConstant>()
          .map((e) => e.value)
          .toList();
      if (_byteValues(values)) {
        audit.markConverted(node);
        constByteCount++;
        return _cached('b${values.join(',')}', values, false)
          ..fileOffset = node.fileOffset;
      }
    }
    if (value is! PrimitiveConstant) preserved++;
    return node;
  }

  @override
  TreeNode visitListLiteral(ListLiteral node) {
    if (node.isConst) {
      preserved++;
      return node;
    }
    return _mutable(node.expressions, node.typeArgument, node) ??
        super.visitListLiteral(node);
  }

  @override
  TreeNode visitStaticInvocation(StaticInvocation node) {
    // VM modular lowering has already replaced 1..8-element list literals
    // with the SDK's specialized factories. Match resolved SDK members only.
    final target = node.target;
    if (target.enclosingLibrary == core.coreLibrary &&
        target.enclosingClass?.name == '_GrowableList' &&
        RegExp(r'^_literal[1-8]$').hasMatch(target.name.text) &&
        node.arguments.types.length == 1 &&
        node.arguments.named.isEmpty &&
        node.arguments.positional.length ==
            int.parse(target.name.text.substring(8))) {
      final result = _mutable(
        node.arguments.positional,
        node.arguments.types.single,
        node,
      );
      if (result != null) return result;
    }
    return super.visitStaticInvocation(node);
  }

  Expression? _mutable(
    List<Expression> expressions,
    DartType type,
    Expression source,
  ) {
    if (options.bytes && _intType(type)) {
      final values = <int>[];
      for (final expression in expressions) {
        if (expression is IntLiteral) {
          values.add(expression.value);
        } else if (expression is ConstantExpression &&
            expression.constant is IntConstant) {
          values.add((expression.constant as IntConstant).value);
        } else {
          return null;
        }
      }
      if (_byteValues(values)) {
        audit.markConverted(source);
        mutableByteCount++;
        final value = _cached('b${values.join(',')}', values, false);
        return StaticInvocation(
          _member(core.listClass, 'of', ProcedureKind.Factory),
          Arguments(ExpressionList(value), types: DartTypeList(intType)),
        )..fileOffset = source.fileOffset;
      }
    }
    return null;
  }

  StaticGet _cached(String key, List<int> values, bool string) {
    _ensureHelpers();
    final field = cache.putIfAbsent(key, () {
      final field = Field.immutable(
        Name('_value${cache.length}', helper),
        type: string ? stringType : listType,
        isStatic: true,
        isFinal: true,
        initializer: _encodedCall(string ? decodeString : decodeBytes, values),
        fileUri: _generatedSource,
      );
      helper!.addField(field);
      return field;
    });
    return StaticGet(field);
  }

  StaticInvocation _encodedCall(Procedure target, List<int> values) {
    var state = random.nextInt(0xffffffff) + 1;
    final initial = state;
    final encoded = <Constant>[];
    for (final value in values) {
      state = _step(state);
      encoded.add(IntConstant(value ^ (state & 0xffff)));
    }
    return StaticInvocation(
      target,
      Arguments(
        ExpressionList.from([
          ConstantExpression(
            ListConstant(intType, ConstantList.from(encoded)),
            listType,
          ),
          IntLiteral(initial),
        ]),
      ),
    );
  }

  static int _step(int state) {
    state ^= (state << 13) & 0xffffffff;
    state ^= state >>> 17;
    state ^= (state << 5) & 0xffffffff;
    return state;
  }

  Procedure _member(Class cls, String name, [ProcedureKind? kind]) {
    for (Class? owner = cls; owner != null; owner = owner.superclass) {
      for (final member in owner.procedures) {
        if (member.name.text == name &&
            (kind == null
                ? member.kind == ProcedureKind.Method ||
                      member.kind == ProcedureKind.Operator
                : member.kind == kind))
          return member;
      }
    }
    throw StateError('Locked Kernel platform is missing ${cls.name}.$name');
  }

  Expression _op(Expression receiver, String operator, Expression argument) {
    final member = _member(core.intClass, operator);
    final invocation = InstanceInvocation(
      InstanceAccessKind.Instance,
      receiver,
      member.name,
      Arguments(ExpressionList(argument)),
      interfaceTarget: member,
      functionType: member.function.computeFunctionType(
        Nullability.nonNullable,
      ),
    );
    return invocation.functionType.returnType == intType
        ? invocation
        : AsExpression(invocation, intType);
  }

  InstanceGet _length(Variable input) => InstanceGet(
    InstanceAccessKind.Instance,
    VariableGet(input),
    Name('length'),
    interfaceTarget: _member(core.listClass, 'length', ProcedureKind.Getter),
    resultType: intType,
  );

  Procedure _procedure(
    String name,
    DartType returnType,
    List<PositionalParameter> parameters,
    Statement body,
  ) {
    // Match the VM target's ordinary lexical-variable representation. Explicit
    // closure-context scopes are experimental and not emitted by this target.
    final fn = FunctionNode(
      body,
      positionalParameters: PositionalParameterList.from(parameters),
      returnType: returnType,
    );
    final procedure = Procedure(
      Name(name, helper),
      ProcedureKind.Method,
      fn,
      isStatic: true,
      fileUri: _generatedSource,
    );
    procedure.addAnnotation(
      ConstantExpression(
        InstanceConstant(core.pragmaClass.reference, DartTypeList.empty, {
          core.pragmaName.fieldReference: StringConstant('vm:never-inline'),
          core.pragmaOptions.fieldReference: NullConstant(),
        }),
        core.pragmaNonNullableRawType,
      ),
    );
    helper!.addProcedure(procedure);
    return procedure;
  }

  void _ensureHelpers() {
    if (helper != null) return;
    helper = Library(_runtimeUri, fileUri: _generatedSource);
    helper!.dependencies.add(
      LibraryDependency.import(core.coreLibrary)..parent = helper,
    );
    final input = PositionalParameter(parameterName: 'input', type: listType);
    final seed = PositionalParameter(parameterName: 'seed', type: intType);
    final state = LocalVariable(
      name: 'state',
      type: intType,
      initializer: VariableGet(seed),
    );
    final index = LocalVariable(
      name: 'i',
      type: intType,
      initializer: IntLiteral(0),
    );
    final filled = _member(core.listClass, 'filled', ProcedureKind.Factory);
    final output = LocalVariable(
      name: 'output',
      type: listType,
      initializer: StaticInvocation(
        filled,
        Arguments(
          ExpressionList.from([_length(input), IntLiteral(0)]),
          types: DartTypeList(intType),
          named: NamedExpressionList(
            NamedExpression('growable', BoolLiteral(true)),
          ),
        ),
      ),
    );

    Expression stateGet() => VariableGet(state);

    Statement update(Expression value) =>
        ExpressionStatement(VariableSet(state, _op(stateGet(), '^', value)));

    Expression shiftMasked(int bits) => _op(
      _op(stateGet(), '<<', IntLiteral(bits)),
      '&',
      IntLiteral(0xffffffff),
    );

    final get = InstanceInvocation(
      InstanceAccessKind.Instance,
      VariableGet(input),
      Name('[]'),
      Arguments(ExpressionList(VariableGet(index))),
      interfaceTarget: _member(core.listClass, '[]'),
      functionType: FunctionType(
        DartTypeList(intType),
        intType,
        Nullability.nonNullable,
      ),
    );
    final set = InstanceInvocation(
      InstanceAccessKind.Instance,
      VariableGet(output),
      Name('[]='),
      Arguments(
        ExpressionList.from([
          VariableGet(index),
          _op(get, '^', _op(stateGet(), '&', IntLiteral(0xffff))),
        ]),
      ),
      interfaceTarget: _member(core.listClass, '[]='),
      functionType: FunctionType(
        DartTypeList.from([intType, intType]),
        const VoidType(),
        Nullability.nonNullable,
      ),
    );
    final less = _member(core.numClass, '<');
    final loop = ForStatement(
      [VariableDeclaration(index)],
      InstanceInvocation(
        InstanceAccessKind.Instance,
        VariableGet(index),
        less.name,
        Arguments(ExpressionList(_length(input))),
        interfaceTarget: less,
        functionType: less.function.computeFunctionType(
          Nullability.nonNullable,
        ),
      ),
      ExpressionList(
        VariableSet(index, _op(VariableGet(index), '+', IntLiteral(1))),
      ),
      Block([
        update(shiftMasked(13)),
        update(_op(stateGet(), '>>>', IntLiteral(17))),
        update(shiftMasked(5)),
        ExpressionStatement(set),
      ]),
    );
    final body = Block([
      VariableStatement(VariableDeclaration(state)),
      VariableStatement(VariableDeclaration(output)),
      loop,
      ReturnStatement(VariableGet(output)),
    ]);
    decodeUnits = _procedure('_decodeUnits', listType, [input, seed], body);

    Procedure wrapper(String name, bool string) {
      final input = PositionalParameter(parameterName: 'input', type: listType);
      final seed = PositionalParameter(parameterName: 'seed', type: intType);
      final decode = StaticInvocation(
        decodeUnits,
        Arguments(ExpressionList.from([VariableGet(input), VariableGet(seed)])),
      );
      final factory = string
          ? _member(core.stringClass, 'fromCharCodes', ProcedureKind.Factory)
          : core.listUnmodifiableConstructor;
      return _procedure(
        name,
        string ? stringType : listType,
        [input, seed],
        ReturnStatement(
          StaticInvocation(
            factory,
            Arguments(
              ExpressionList(decode),
              types: string ? DartTypeList.empty : DartTypeList(intType),
            ),
          ),
        ),
      );
    }

    decodeString = wrapper('_decodeString', true);
    decodeBytes = wrapper('_decodeBytes', false);
  }
}
