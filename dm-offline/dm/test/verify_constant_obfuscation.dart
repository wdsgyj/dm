// Actual IR transformation, optimized AOT execution and artifact inspection.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/args.dart';
import 'package:dm/build.dart';
import 'package:dm/src/util.dart';
import 'package:dm_constant_obfuscation/dm_constant_obfuscation.dart';
import 'package:kernel/ast.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

const secret = 'DM_SECRET_MARKER_f1a9b802_7d3e_46ac';

const dependencySecret = 'DM_DEPENDENCY_MARKER_c8e29473';

const globalSecret = 'DM_GLOBAL_MARKER_6190e5b7';

const localSecret = 'DM_LOCAL_MARKER_8a35d621';

const unicode = '中\u0000文😀\ud800x\udfff';

const byteValues = [0, 255, 31, 128, 64, 3, 129, 250];

bool containsBytes(List<int> data, List<int> pattern) {
  for (var offset = 0; offset <= data.length - pattern.length; offset++) {
    var same = true;
    for (var i = 0; i < pattern.length; i++) {
      if (data[offset + i] != pattern[i]) {
        same = false;
        break;
      }
    }
    if (same) return true;
  }
  return false;
}

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true)
            ..addOption(
              'resources',
              defaultsTo: p.join(buildRoot, 'resources/rebuilt'),
            )
            ..addFlag('cross', negatable: false))
          .parse(arguments);
  final dm = File(args['dm']).absolute.path;
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new directory under build/');
  Directory(out).createSync(recursive: true);
  final checks = <Map<String, dynamic>>[];

  void check(bool passed, String name) {
    checks.add({'name': name, 'passed': passed});
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'checks': checks,
    });
    if (!passed) fail('Constant obfuscation check failed: $name');
  }

  final empty = ConstantObfuscationReport(
    strings: 0,
    immutableBytes: 0,
    mutableBytes: 0,
    cachedValues: 0,
    preservedContexts: 0,
  );
  check(
    empty.convertedPercent == 0 &&
        empty.targetConvertedPercent == 0 &&
        (empty.toJson()['summary'] as Map)['total'] == 0,
    'empty report uses zero coverage, never NaN',
  );
  final project = Directory(p.join(out, 'project'))..createSync();
  final dependency = File(p.join(project.path, 'dependency.dart'))
    ..writeAsStringSync("String dependency() => '$dependencySecret';\n");
  final source = File(p.join(project.path, 'main.dart'))
    ..writeAsStringSync(r'''
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';
import 'dependency.dart';
class Tag { final String value; const Tag(this.value); }
class ConstOwner { final String initial = 'INSTANCE_KEEP'; const ConstOwner(); }
@Tag('ANNOTATION_KEEP')
String secret() => 'DM_SECRET_MARKER_f1a9b802_7d3e_46ac';
String again() => 'DM_SECRET_MARKER_f1a9b802_7d3e_46ac';
const globalValue = 'DM_GLOBAL_MARKER_6190e5b7';
String global() => globalValue;
String local() { const value = 'DM_LOCAL_MARKER_8a35d621'; return value; }
String unicode() => '中\u0000文😀\ud800x\udfff';
String empty() => '';
String defaultValue([String value = 'DEFAULT_KEEP']) => value;
String choose(String value) { switch(value) {case 'SWITCH_KEEP': return secret(); default: return empty();} }
List<int> immutable() => const <int>[0,255,31,128,64,3,129,250];
List<int> immutableAgain() => const <int>[0,255,31,128,64,3,129,250];
List<int> mutable() => <int>[0,255,31,128,64,3,129,250];
List<int> longBytes() => <int>[0,255,31,128,64,3,129,250,77];
Uint8List typed() => Uint8List.fromList(<int>[0,255,31,128,64,3,129,250]);
Future<void> main() async {
  final a = mutable(), b = mutable();
  a[0] = 42; a.add(99);
  final u = typed(); u[0] = 17;
  var readonly = false;
  try { immutable()[0] = 9; } on UnsupportedError { readonly = true; }
  String failure;
  try { throw StateError(secret()); } catch (error) { failure = error.toString(); }
  String closure() => secret();
  print(jsonEncode({'secret': secret(), 'dependency': dependency(), 'global': global(), 'local': local(),
    'unicode': unicode().codeUnits, 'empty': empty(), 'default': defaultValue(), 'switch': choose('SWITCH_KEEP'),
    'const_instance': const ConstOwner().initial, 'nested': const ['NESTED_KEEP'],
    'readonly': readonly, 'immutable': immutable(), 'long': longBytes(), 'same_const': identical(immutable(), immutableAgain()),
    'same_string': identical(secret(), again()), 'mutable': b, 'changed': a, 'typed': typed(), 'typed_changed': u,
    'other_numbers': <int>[-1,256,65536], 'closure': closure(), 'isolate': await Isolate.run(secret), 'error': failure}));
}
''');
  final resources = Resources.open(executablePath: dm);
  final reports = <Map<String, dynamic>>[];
  final encoded = <List<int>>[];
  try {
    final targets = args['cross']
        ? [
            'macos-arm64',
            'android-arm64',
            'ios-arm64',
            'ios-simulator-arm64',
            'ohos-arm64',
          ]
        : ['macos-arm64'];
    for (final target in targets) {
      for (final mode in RuntimeMode.values) {
        final name = '$target-${mode.name}';
        ConstantObfuscationReport? report;
        final pass = ConstantObfuscator(
          seed: 57491,
          includeLibrary: (lib) =>
              [source.uri, dependency.uri].contains(lib.importUri),
          onReport: (value) {
            report = value;
          },
        );
        final pipeline = KernelPipeline(
          stages: [
            KernelTransform(
              name: 'check-disabled-pass',
              transform: (ir, context) {
                var count = 0;
                ConstantObfuscationReport? disabled, excluded;
                ConstantObfuscator(
                  strings: false,
                  bytes: false,
                  onReport: (r) {
                    count = r.cachedValues;
                    disabled = r;
                  },
                ).transform(ir);
                ConstantObfuscator(
                  includeLibrary: (_) => false,
                  onReport: (r) => excluded = r,
                ).transform(ir);
                check(
                  disabled!.entries.any(
                        (entry) =>
                            entry.kind == 'string' &&
                            entry.reason == 'disabled',
                      ) &&
                      disabled!.converted == 0 &&
                      disabled!.convertedPercent == 0 &&
                      excluded!.entries.every(
                        (entry) => entry.reason == 'library_excluded',
                      ),
                  'disabled and excluded constants retain audit reasons: $name',
                );
                ConstantObfuscationReport? minimum;
                ConstantObfuscator(
                  minimumStringLength: 1 << 30,
                  minimumByteLength: 1 << 30,
                  onReport: (r) => minimum = r,
                ).transform(ir);
                check(
                  minimum!.converted == 0 &&
                      minimum!.entries.any(
                        (entry) => entry.reason == 'below_minimum',
                      ),
                  'minimum length preserves payloads with an audit reason: $name',
                );
                final mapping = ir.uriToSource.remove(source.uri);
                try {
                  ConstantObfuscationReport? missingSource;
                  ConstantObfuscator(
                    strings: false,
                    bytes: false,
                    onReport: (r) => missingSource = r,
                  ).transform(ir);
                  check(
                    missingSource!.entries.any(
                      (entry) =>
                          entry.file == source.uri.toString() &&
                          entry.line == null &&
                          entry.column == null &&
                          entry.locationPrecision == 'unknown',
                    ),
                    'missing source mapping is explicit, never a fabricated line: $name',
                  );
                } finally {
                  if (mapping != null) ir.uriToSource[source.uri] = mapping;
                }
                check(
                  count == 0 &&
                      ir.libraries.every(
                        (lib) =>
                            lib.importUri.scheme != 'dm-constant-obfuscation',
                      ),
                  'disabled switches and library filter do not inject helpers: $name',
                );
                return ir;
              },
            ),
            KernelTransform(
              name: 'obfuscate-constants',
              transform: (ir, context) {
                final result = pass.transform(ir);
                final directory = context.outputDirectoryForPackage(
                  'dm_constant_obfuscation',
                );
                saveJson(
                  p.join(directory.path, 'report.json'),
                  report!.toJson(),
                );
                File(p.join(directory.path, 'report.txt'))
                    .writeAsStringSync(report!.toText());
                return result;
              },
            ),
            KernelTransform(
              name: 'inspect-constants',
              transform: (ir, context) {
                final helper = ir.libraries.singleWhere(
                  (lib) => lib.importUri.scheme == 'dm-constant-obfuscation',
                );
                final visitor = _Strings();
                for (final field in helper.fields) field.accept(visitor);
                check(
                  !visitor.values.any(
                    [
                      secret,
                      dependencySecret,
                      globalSecret,
                      localSecret,
                    ].contains,
                  ),
                  'no protected plaintext in injected IR: $name',
                );
                check(
                  helper.fields.every(
                    (f) => f.isStatic && f.isFinal && !f.isConst,
                  ),
                  'lazy final per-value caches: $name',
                );
                final list =
                    ((helper.fields.first.initializer as StaticInvocation)
                                    .arguments
                                    .positional
                                    .first
                                as ConstantExpression)
                            .constant
                        as ListConstant;
                encoded.add(
                  list.entries.cast<IntConstant>().map((v) => v.value).toList(),
                );
                check(
                  helper.procedures.every((m) => m.annotations.isNotEmpty),
                  'runtime decoder optimization barriers: $name',
                );
                final bytePayloads = _BytePayloads();
                for (final lib in ir.libraries.where(
                  (lib) => [source.uri, dependency.uri].contains(lib.importUri),
                ))
                  lib.accept(bytePayloads);
                check(
                  !bytePayloads.values.any(
                    (v) => jsonEncode(v) == jsonEncode(byteValues),
                  ),
                  'original byte payloads removed from business IR: $name',
                );
                var rejected = false;
                try {
                  pass.transform(ir);
                } on StateError {
                  rejected = true;
                }
                check(rejected, 'duplicate application rejected: $name');
                return ir;
              },
            ),
          ],
        );
        final result = await build(
          BuildRequest(
            inputFile: source.path,
            outputName: 'app',
            depfile: p.join(out, name, 'app.d'),
            outputDirectory: p.join(out, name),
            target: target,
            runtimeMode: mode,
            reportProgress: false,
          ),
          behavior: MainBehavior(),
          emitter: target == 'macos-arm64'
              ? ExecutableEmitter()
              : ArchiveEmitter(),
          resources: resources,
          pipeline: pipeline,
        );
        check(
          report != null &&
              report!.strings > 10 &&
              report!.immutableBytes >= 2 &&
              report!.mutableBytes >= 2 &&
              report!.cachedValues < report!.strings + report!.immutableBytes &&
              report!.preservedContexts > 0,
          'coverage and sharing report: $name ${report?.toJson()}',
        );
        reports.add({'target': target, 'mode': mode.name, ...report!.toJson()});
        check(
          File(result.artifacts.single.path).existsSync(),
          'AOT output: $name',
        );
        final depfile = File(p.join(out, name, 'app.d')).readAsStringSync();
        check(
          depfile.contains('dependency.dart') &&
              !depfile.contains('dm_constant_obfuscation/generated.dart'),
          'real source dependencies without synthetic file paths: $name',
        );
        if (target == 'macos-arm64') {
          final run = await Process.run(result.artifacts.single.path, []);
          check(
            run.exitCode == 0,
            'execute transformed AOT: $name (${run.stderr})',
          );
          final value =
              jsonDecode(run.stdout as String) as Map<String, dynamic>;
          for (final entry in {
            'secret': secret,
            'dependency': dependencySecret,
            'global': globalSecret,
            'local': localSecret,
            'empty': '',
            'default': 'DEFAULT_KEEP',
            'switch': secret,
            'const_instance': 'INSTANCE_KEEP',
            'closure': secret,
            'isolate': secret,
            'error': 'Bad state: $secret',
          }.entries) {
            check(
              value[entry.key] == entry.value,
              '${entry.key} restored: $name',
            );
          }
          check(
            jsonEncode(value['unicode']) == jsonEncode(unicode.codeUnits),
            'exact UTF-16 including NUL, emoji and lone surrogates: $name',
          );
          for (final key in ['immutable', 'mutable', 'typed']) {
            check(
              jsonEncode(value[key]) == jsonEncode(byteValues),
              '$key bytes restored: $name',
            );
          }
          check(
            value['readonly'] == true &&
                value['same_const'] == true &&
                value['same_string'] == true,
            'cached readonly values: $name',
          );
          check(
            jsonEncode(value['changed']) ==
                    jsonEncode([42, ...byteValues.skip(1), 99]) &&
                jsonEncode(value['typed_changed']) ==
                    jsonEncode([17, ...byteValues.skip(1)]),
            'fresh mutable lists and typed data: $name',
          );
          check(
            jsonEncode(value['other_numbers']) == '[-1,256,65536]' &&
                jsonEncode(value['nested']) == '["NESTED_KEEP"]',
            'unsupported constant contexts unchanged: $name',
          );
          check(
            jsonEncode(value['long']) == jsonEncode([...byteValues, 77]),
            'large non-lowered byte literals restored: $name',
          );
          final binary = File(result.artifacts.single.path).readAsBytesSync();
          for (final text in [
            secret,
            dependencySecret,
            globalSecret,
            localSecret,
          ]) {
            check(
              !containsBytes(binary, ascii.encode(text)) &&
                  !containsBytes(
                    binary,
                    text.codeUnits.expand((c) => [c & 255, c >> 8]).toList(),
                  ),
              'protected plaintext absent in optimized executable: $name/$text',
            );
          }
          check(
            !containsBytes(
              binary,
              unicode.codeUnits.expand((c) => [c & 255, c >> 8]).toList(),
            ),
            'protected UTF-16 plaintext absent in optimized executable: $name',
          );
        }
      }
    }
    check(
      encoded.every((data) => jsonEncode(data) == jsonEncode(encoded.first)),
      'fixed seed produces repeatable ciphertext across targets/modes',
    );
    final defaults = await build(
      BuildRequest(
        inputFile: source.path,
        outputName: 'default-app',
        outputDirectory: p.join(out, 'default-options'),
        reportProgress: false,
      ),
      resources: resources,
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
      pipeline: KernelPipeline(
        stages: [
          KernelTransform(
            name: 'default-constant-obfuscation',
            transform: (ir, context) => ConstantObfuscator().transform(ir),
          ),
        ],
      ),
    );
    final defaultRun = await Process.run(defaults.artifacts.single.path, []);
    check(
      defaultRun.exitCode == 0 &&
          jsonDecode(defaultRun.stdout)['secret'] == secret,
      'default secure random source and all non-SDK libraries execute',
    );
    final driver = File(p.join(out, 'driver.dart'))
      ..writeAsStringSync(r'''
import 'dart:convert';
import 'dart:io';
import 'package:dm/build.dart';
import 'package:dm_constant_obfuscation/dm_constant_obfuscation.dart';
Future<void> main(List<String> args) async {
  final resources = Resources.directory(args[0]);
  try {
    final pass = ConstantObfuscator();
    final result = await build(BuildRequest(inputFile: args[1], outputName: 'consumer',
      outputDirectory: args[2], reportProgress: false), resources: resources,
      behavior: MainBehavior(), emitter: ExecutableEmitter(),
      pipeline: KernelPipeline(stages: [KernelTransform(name: 'aot-constant-obfuscation',
        transform: (ir, context) => pass.transform(ir))]));
    final run = await Process.run(result.artifacts.single.path, []);
    if (run.exitCode != 0 || jsonDecode(run.stdout)['secret'] != args[3]) {
      throw StateError('AOT obfuscation driver failed: ${run.stdout} ${run.stderr}');
    }
    print('CONSTANT_AOT_DRIVER_PASS');
  } finally {resources.close();}
}
''');
    final linkResources = Resources.directory(
      Directory(args['resources']).absolute.path,
    );
    final backend = readJson(
      linkResources.path('sdk.json'),
    )['native_commands']['dm_gen_snapshot_macos_release'];
    final archive = linkResources.path(backend['archive']);
    check(
      hashFile(archive) == backend['sha256'],
      'AOT compiler backend input matches resource identity',
    );
    final builtDriver = await build(
      BuildRequest(
        inputFile: driver.path,
        outputName: 'driver',
        packages: (await Isolate.packageConfig)!.toFilePath(),
        nativeLibraries: [archive],
        exportSymbols: ['dm_gen_snapshot_macos_release'],
        retainAnalysis: false,
        outputDirectory: p.join(out, 'aot-driver'),
        reportProgress: false,
      ),
      resources: resources,
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
    );
    final driverRun = await Process.run(builtDriver.artifacts.single.path, [
      resources.root,
      source.path,
      p.join(out, 'aot-consumer'),
      secret,
    ]);
    check(
      driverRun.exitCode == 0 &&
          driverRun.stdout == 'CONSTANT_AOT_DRIVER_PASS\n',
      'independent package works inside an AOT-compiled compiler driver: ${driverRun.stderr}',
    );
    final untouched = Component();
    ConstantObfuscationReport? emptyReport;
    ConstantObfuscator(onReport: (value) => emptyReport = value)
        .transform(untouched);
    check(
      untouched.libraries.isEmpty && emptyReport!.cachedValues == 0,
      'no generated helpers without eligible constants',
    );
    saveJson(p.join(out, 'verification.json'), {
      'complete': true,
      'targets': targets,
      'device_execution': false,
      'reports': reports,
      'checks': checks,
    });
    print('DM_CONSTANT_OBFUSCATION_PASS ${checks.length} checks');
  } finally {
    resources.close();
  }
}

class _Strings extends RecursiveVisitor {
  final values = <String>[];

  @override
  void visitStringLiteral(StringLiteral node) {
    values.add(node.value);
  }

  @override
  void visitStringConstant(StringConstant node) {
    values.add(node.value);
  }
}

class _BytePayloads extends RecursiveVisitor {
  final values = <List<int>>[];

  @override
  void visitListConstant(ListConstant node) {
    if (node.entries.every((e) => e is IntConstant)) {
      values.add(node.entries.cast<IntConstant>().map((e) => e.value).toList());
    }
    super.visitListConstant(node);
  }

  @override
  void visitStaticInvocation(StaticInvocation node) {
    if (node.target.enclosingClass?.name == '_GrowableList' &&
        node.target.name.text.startsWith('_literal') &&
        node.arguments.positional.every((e) => e is IntLiteral)) {
      values.add(
        node.arguments.positional
            .cast<IntLiteral>()
            .map((e) => e.value)
            .toList(),
      );
    }
    super.visitStaticInvocation(node);
  }

  @override
  void visitListLiteral(ListLiteral node) {
    if (node.expressions.every((e) => e is IntLiteral))
      values.add(
        node.expressions.cast<IntLiteral>().map((e) => e.value).toList(),
      );
    super.visitListLiteral(node);
  }
}
