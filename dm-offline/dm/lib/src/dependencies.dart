import 'dart:io';

import 'package:analyzer/src/dart/analysis/experiments.dart';
import 'package:path/path.dart' as p;
import 'package:vm/kernel_front_end.dart' as frontend;

import 'util.dart';

/// Auxiliary outputs are owned by the final artifact, not by either temporary
/// frontend pass. A multi-program build suffixes explicit paths with its name.
class FrontendOutputs {
  final List<String> flags;
  final String? depfile, depfileTarget, recordedUses;

  FrontendOutputs(List<String> input, String name, bool multiple)
    : flags = _withoutOutputs(input),
      depfile = _path(input, 'depfile', name, multiple),
      depfileTarget =
          frontend.createCompilerArgParser().parse(input)['depfile-target']
              as String?,
      recordedUses = _path(input, 'recorded-usages-file', name, multiple) {
    if (recordedUses != null) {
      final experiments =
          frontend.createCompilerArgParser().parse(input)['enable-experiment']
              as List<String>? ??
          [];
      if (!experiments.expand((e) => e.split(',')).contains('record-use') &&
          !(ExperimentalFeatures.record_use.isEnabledByDefault &&
              ExperimentalFeatures.record_use.channels.contains('stable')))
        fail('recorded uses requires --enable-experiment=record-use');
    }
  }

  static String? _path(
    List<String> flags,
    String option,
    String name,
    bool multiple,
  ) {
    final value =
        frontend.createCompilerArgParser().parse(flags)[option] as String?;
    if (value == null) return null;
    var path = File(value).absolute.path;
    if (multiple)
      path = p.join(
        p.dirname(path),
        '${p.basenameWithoutExtension(path)}-$name${p.extension(path)}',
      );
    File(path).parent.createSync(recursive: true);
    return path;
  }

  static List<String> _withoutOutputs(List<String> flags) {
    const managed = ['--depfile', '--depfile-target', '--recorded-usages-file'];
    final result = <String>[];
    for (var i = 0; i < flags.length; ++i) {
      final flag = flags[i];
      if (managed.contains(flag)) {
        ++i;
        continue;
      }
      if (managed.any((name) => flag.startsWith('$name='))) continue;
      result.add(flag);
    }
    return result;
  }

  List<String> finalFlags(String work) => [
    if (depfile != null) '--depfile=${p.join(work, 'frontend.d')}',
    if (recordedUses != null) '--recorded-usages-file=$recordedUses',
  ];

  void finish(String artifact, String work, Iterable<String> extra) {
    if (depfile == null) return;
    final raw = File(p.join(work, 'frontend.d'));
    final dependencies = <String>{};
    if (raw.existsSync()) {
      final text = raw.readAsStringSync();
      final colon = text.indexOf(': ');
      if (colon >= 0) {
        final token = StringBuffer();
        final input = text.substring(colon + 2);

        void flush() {
          if (token.isNotEmpty) {
            dependencies.add(token.toString());
            token.clear();
          }
        }

        for (var i = 0; i < input.length; ++i) {
          if (input[i] == '\\' && i + 1 < input.length) {
            token.write(input[++i]);
          } else if (input[i] == ' ' || input[i] == '\n') {
            flush();
          } else {
            token.write(input[i]);
          }
        }
        flush();
      }
    }
    dependencies.addAll(
      extra.where((path) => path.isNotEmpty && File(path).existsSync()),
    );
    dependencies.removeWhere(
      (path) => p.equals(path, work) || p.isWithin(work, path),
    );
    final sorted = dependencies.toList()..sort();

    String escape(String value) => value
        .replaceAll(r'$', r'$$')
        .replaceAll('\\', '\\\\')
        .replaceAll(' ', r'\ ')
        .replaceAll('#', r'\#')
        .replaceAll(':', r'\:');

    File(depfile!).writeAsStringSync(
      '${escape(depfileTarget ?? artifact)}: ${sorted.map(escape).join(' ')}\n',
    );
  }
}
