// CLI selection must reach the real frontend, backend and final artifact.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dm/build.dart';
import 'package:dm/src/build_options.dart';
import 'package:dm/src/pipeline_extensions.dart';
import 'package:dm/src/util.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

const marker = 'DM_PIPELINE_OPTION_SECRET_b716a43d_92e8';

Future<void> main(List<String> arguments) async {
  final options =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(options['dm']).absolute.path;
  final out = Directory(options['out']).absolute;
  if (!p.isWithin(buildRoot, out.path) || out.existsSync())
    fail('Use a new output directory under build/');
  out.createSync(recursive: true);
  final checks = <Map<String, dynamic>>[];

  void check(bool passed, String name) {
    checks.add({'name': name, 'passed': passed});
    saveJson(p.join(out.path, 'verification.json'), {
      'complete': false,
      'checks': checks,
    });
    if (!passed) fail('Pipeline option check failed: $name');
  }

  Map<String, bool> parse(List<String> args) => resolvePipelineExtensions(
    BuildRequest.fromArguments(parseBuildOptions(args)).pipelineExtensions,
  );

  check(!parse([])['constant-obfuscation']!, 'default disabled');
  check(
    parse(['-pipeline', 'constant-obfuscation'])['constant-obfuscation']!,
    'bare name enables',
  );
  check(
    parse(['-pipeline=+constant-obfuscation'])['constant-obfuscation']!,
    'equals and explicit enable',
  );
  check(
    !parse([
      '-pipeline',
      '+constant-obfuscation,-constant-obfuscation',
    ])['constant-obfuscation']!,
    'comma order',
  );
  check(
    parse([
      '-pipeline',
      '-constant-obfuscation',
      '-pipeline',
      '+constant-obfuscation',
    ])['constant-obfuscation']!,
    'repeat order',
  );
  final selections = <String>['+constant-obfuscation'];
  final request = BuildRequest(pipelineExtensions: selections);
  selections.clear();
  check(request.pipelineExtensions.length == 1, 'request copies selectors');
  check(
    configuredKernelPipeline(
          request.pipelineExtensions,
          additional: KernelPipeline(
            stages: [
              KernelTransform(name: 'custom', transform: (ir, context) => ir),
            ],
          ),
        ).stages.map((s) => s.name).join(',') ==
        'constant-obfuscation,custom',
    'built-ins precede API stages',
  );
  var duplicateRejected = false;
  try {
    configuredKernelPipeline(
      request.pipelineExtensions,
      additional: KernelPipeline(
        stages: [
          KernelTransform(
            name: 'constant-obfuscation',
            transform: (ir, context) => ir,
          ),
        ],
      ),
    );
  } on ArgumentError {
    duplicateRejected = true;
  }
  check(duplicateRejected, 'stage name collisions rejected');

  Future<String> run(List<String> args, {int expected = 0}) async {
    final result = await Process.run(dm, args, workingDirectory: out.path);
    final text = '${result.stdout}${result.stderr}';
    File(p.join(out.path, '${checks.length}.log')).writeAsStringSync(text);
    check(
      result.exitCode == expected,
      'exit $expected: ${args.take(4).join(' ')}',
    );
    return text;
  }

  for (final command in ['build', 'test']) {
    final help = await run(['run', 'help', command]);
    check(
      help.contains('-pipeline') && help.contains('constant-obfuscation'),
      '$command help lists extension',
    );
    for (final invalid in [
      '',
      '+',
      'missing',
      '-missing',
      'constant-obfuscation,',
      'constant-obfuscation,,constant-obfuscation',
    ]) {
      final text = await run([
        'run',
        command,
        '-pipeline=$invalid',
      ], expected: command == 'build' ? 1 : 64);
      check(
        text.contains('pipeline') && !text.contains('No pubspec'),
        '$command rejects invalid selection before project access',
      );
    }
  }
  check(
    !Directory(p.join(out.path, 'build')).existsSync(),
    'help/errors create no build output',
  );

  final project = Directory(p.join(out.path, 'project'))..createSync();
  saveJson(p.join(project.path, 'pubspec.yaml'), {
    'name': 'pipeline_options',
    'environment': {'sdk': '^3.14.0'},
    'executables': {'app': 'app'},
    'dart_mobile': {
      'libraries': [
        {
          'library': 'bin/app.dart',
          'exports': {
            'value': {'function': 'value'},
          },
        },
      ],
    },
  });
  final sourceText =
      """
import 'dependency.dart';
class Tag { final String value; const Tag(this.value); }
class Owner { final String value = 'FIELD_KEEP'; const Owner(); }
class WithInit { final String value; const WithInit() : value = 'INIT_KEEP'; }
@Tag('TYPE_ALIAS_KEEP')
typedef Alias = int;
@Tag('ANNOTATION_KEEP')
String value() => '$marker';
String defaultValue([String value = 'DEFAULT_KEEP']) => value;
String choose(String value) { switch (value) { case 'SWITCH_KEEP': return value; default: return ''; } }
List<int> immutable() => const <int>[1,2,255];
List<int> mutable() => <int>[1,2,255];
List<int> outOfRange() => const <int>[-1,256];
Object nested() => const {'key': ['NESTED_KEEP']};
Object record() => const ('RECORD_KEEP', named: 'NAMED_KEEP');
int unsupported() => 42;
void main() => print(value());
""";
  final source = File(p.join(project.path, 'bin/app.dart'))
    ..parent.createSync()
    ..writeAsStringSync(sourceText);
  final dependency = File(p.join(project.path, 'bin/dependency.dart'))
    ..writeAsStringSync("String dependency() => 'DEPENDENCY_MARKER';\n");

  int lineOf(String text) =>
      sourceText.split('\n').indexWhere((line) => line.contains(text)) + 1;

  void checkReport(String root, String program, String label) {
    final base = p.join(root, 'pipeline/dm_constant_obfuscation', program);
    final reportFile = File(p.join(base, 'report.json'));
    check(
      reportFile.existsSync(),
      '$label report in package/program directory',
    );
    final report = readJson(reportFile.path);
    final entries = (report['entries'] as List).cast<Map<String, dynamic>>();
    final sourceEntries = entries
        .where((entry) => entry['file'] == source.uri.toString())
        .toList();

    bool at(String text, String reason, {String? status}) => sourceEntries.any(
      (entry) =>
          entry['line'] == lineOf(text) &&
          entry['reason'] == reason &&
          (status == null || entry['status'] == status),
    );

    check(
      at('String value()', 'runtime_recovery', status: 'converted'),
      '$label exact original source line',
    );
    for (final (text, reason) in [
      ('class Owner', 'const_instance_field'),
      ('class WithInit', 'const_constructor'),
      ("@Tag('TYPE_ALIAS_KEEP')", 'annotation'),
      ('@Tag', 'annotation'),
      ('String defaultValue', 'parameter_default'),
      ('String choose', 'switch_label'),
      ('outOfRange', 'byte_out_of_range'),
      ('Object nested', 'nested_constant'),
      ('Object record', 'nested_constant'),
      ('int unsupported', 'unsupported_type'),
    ]) {
      check(
        at(text, reason, status: 'skipped'),
        '$label source line and reason: $reason/$text',
      );
    }
    check(
      sourceEntries.any(
        (entry) =>
            entry['line'] == lineOf('Object nested') &&
            entry['location_precision'] == 'enclosing' &&
            (entry['constant_path'] as String).isNotEmpty,
      ),
      '$label nested constants use enclosing location',
    );
    check(
      entries.any(
        (entry) =>
            entry['file'] == dependency.uri.toString() &&
            entry['line'] == 1 &&
            entry['status'] == 'converted',
      ),
      '$label dependency source location',
    );
    final summary = report['summary'] as Map<String, dynamic>;
    final converted = entries
        .where((entry) => entry['status'] == 'converted')
        .length;
    final candidates = entries
        .where(
          (entry) =>
              entry['kind'] == 'string' ||
              (entry['kind'] as String).endsWith('bytes'),
        )
        .length;
    check(
      summary['total'] == entries.length &&
          summary['converted'] == converted &&
          summary['skipped'] == entries.length - converted &&
          summary['target_constants'] == candidates &&
          (summary['converted_percent'] - 100 * converted / entries.length)
                  .abs() <
              0.000001 &&
          (summary['target_converted_percent'] - 100 * converted / candidates)
                  .abs() <
              0.000001 &&
          converted ==
              report['strings'] +
                  report['immutable_bytes'] +
                  report['mutable_bytes'],
      '$label coverage arithmetic matches original occurrences',
    );
    check(
      entries.every(
        (entry) => <String>{
          'string',
          'mutable_bytes',
          'immutable_bytes',
          'int',
          'double',
          'bool',
          'null',
          'symbol',
          'type',
          'tear_off',
          'instantiation',
          'instance',
          'list',
          'set',
          'map',
          'record',
          'unevaluated',
          'other',
        }.contains(entry['kind']),
      ),
      '$label stable kinds independent of tool name obfuscation',
    );
    check(
      !reportFile.readAsStringSync().contains(marker) &&
          !reportFile.readAsStringSync().contains('DEFAULT_KEEP'),
      '$label no plaintext values in audit',
    );
    final text = File(p.join(base, 'report.txt')).readAsStringSync();
    check(
      text.contains('已转换') &&
          text.contains('未转换') &&
          text.contains('参数默认值') &&
          text.contains('%'),
      '$label readable report with reasons and percentages',
    );
    final manifest = readJson(p.join(root, '$program.manifest.json'));
    final files = manifest['pipeline_files'] as Map<String, dynamic>;
    check(
      files.length == 2 &&
          files.entries.every(
            (entry) =>
                entry.key.startsWith(
                  'pipeline/dm_constant_obfuscation/$program/',
                ) &&
                hashFile(p.join(root, entry.key)) == entry.value,
          ),
      '$label manifest indexes matching reports',
    );
  }

  // No Pub dependency: provide the project's resolved package configuration.
  Directory(p.join(project.path, '.dart_tool')).createSync();
  saveJson(p.join(project.path, '.dart_tool/package_config.json'), {
    'configVersion': 2,
    'packages': [
      {
        'name': 'pipeline_options',
        'rootUri': '../',
        'packageUri': 'lib/',
        'languageVersion': '3.14',
      },
    ],
  });
  for (final mode in ['release', 'profile']) {
    for (final enabled in [false, true]) {
      final root = p.join(out.path, '$mode-$enabled');
      final output = await run([
        'run',
        'b',
        '-C',
        project.path,
        '-o',
        root,
        '-mode',
        mode,
        '-v',
        '-no-obfuscate',
        if (enabled) ...['-pipeline=+constant-obfuscation'],
      ]);
      final expectedStages = enabled ? ['constant-obfuscation'] : <String>[];
      final manifest = readJson(p.join(root, 'app.manifest.json'));
      check(
        jsonEncode(manifest['kernel_transforms']) == jsonEncode(expectedStages),
        '$mode/$enabled final manifest',
      );
      check(
        manifest['build_options']['pipeline_extensions']['constant-obfuscation'] ==
            enabled,
        '$mode/$enabled effective state',
      );
      check(
        (readJson(
                  p.join(root, 'logs/app-signatures.log.json'),
                )['kernel_transforms']
                as List)
            .isEmpty,
        '$mode/$enabled probe unchanged',
      );
      check(
        jsonEncode(
              readJson(
                p.join(root, 'logs/app-kernel.log.json'),
              )['kernel_transforms'],
            ) ==
            jsonEncode(expectedStages),
        '$mode/$enabled frontend log',
      );
      check(
        output.contains('Pipeline extensions:') &&
            (!enabled ||
                output.contains('[Kernel transform constant-obfuscation]')),
        '$mode/$enabled summary and verbose stage',
      );
      if (enabled) {
        checkReport(root, 'app', '$mode/$enabled');
      } else {
        check(
          !Directory(p.join(root, 'pipeline')).existsSync() &&
              (manifest['pipeline_files'] as Map).isEmpty,
          '$mode/$enabled no unused pipeline directory',
        );
      }
      final app = File(p.join(root, 'app'));
      final result = await Process.run(app.path, []);
      check(
        result.exitCode == 0 && result.stdout == '$marker\n',
        '$mode/$enabled executable behavior',
      );
      final binary = latin1.decode(app.readAsBytesSync());
      check(
        binary.contains(marker) == !enabled,
        '$mode/$enabled actual plaintext presence',
      );
    }
  }
  final archiveRoot = p.join(out.path, 'archive');
  await run([
    'run',
    'build',
    '-C',
    project.path,
    '-o',
    archiveRoot,
    '-buildmode',
    'c-archive',
    '-pipeline=+constant-obfuscation',
  ]);
  final archiveManifest = readJson(
    p.join(archiveRoot, 'pipeline_options.manifest.json'),
  );
  check(
    (archiveManifest['kernel_transforms'] as List).single ==
        'constant-obfuscation',
    'archive uses same selected stage',
  );
  checkReport(archiveRoot, 'pipeline_options', 'archive');
  final explicitOff = p.join(out.path, 'explicit-off');
  await run([
    'run',
    'build',
    '-C',
    project.path,
    '-o',
    explicitOff,
    '-pipeline=+constant-obfuscation',
    '-pipeline=-constant-obfuscation',
  ]);
  check(
    (readJson(p.join(explicitOff, 'app.manifest.json'))['kernel_transforms']
            as List)
        .isEmpty,
    'last disable actually prevents rewrite',
  );
  // Same output, same program: replace old reports, including disabled stages.
  final reuseRoot = p.join(out.path, 'release-true');
  final stale = File(
    p.join(reuseRoot, 'pipeline/dm_constant_obfuscation/app/stale.txt'),
  )..writeAsStringSync('old');
  final unrelated =
      File(p.join(reuseRoot, 'pipeline/custom_package/other/keep.txt'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('other program');
  await run([
    'run',
    'build',
    '-C',
    project.path,
    '-o',
    reuseRoot,
    '-no-obfuscate',
    '-pipeline=+constant-obfuscation',
  ]);
  check(
    !stale.existsSync() && unrelated.existsSync(),
    'rebuild replaces only current program pipeline materials',
  );
  await run([
    'run',
    'build',
    '-C',
    project.path,
    '-o',
    reuseRoot,
    '-no-obfuscate',
  ]);
  check(
    !Directory(p.join(reuseRoot, 'pipeline/dm_constant_obfuscation/app'))
            .existsSync() &&
        unrelated.existsSync(),
    'disabling stage removes stale reports while preserving other programs',
  );
  final pubspec = readJson(p.join(project.path, 'pubspec.yaml'));
  pubspec['executables']['second'] = 'app';
  saveJson(p.join(project.path, 'pubspec.yaml'), pubspec);
  final multiple = p.join(out.path, 'multiple');
  await run([
    'run',
    'build',
    '-C',
    project.path,
    '-o',
    multiple,
    '-no-obfuscate',
    '-pipeline=+constant-obfuscation',
  ]);
  checkReport(multiple, 'app', 'multi/app');
  checkReport(multiple, 'second', 'multi/second');
  saveJson(p.join(out.path, 'verification.json'), {
    'complete': true,
    'checks': checks,
  });
  print('DM_PIPELINE_OPTIONS_PASS ${checks.length} checks');
}
