// Retained materials must identify the final image and survive work cleanup.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/build.dart';
import 'package:dm/src/build_analysis.dart';
import 'package:dm/src/dart_symbols.dart';
import 'package:dm/src/util.dart';

Future<void> main(List<String> arguments) async {
  final options =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('resources')
            ..addOption('out', mandatory: true)
            ..addFlag('cross', negatable: false))
          .parse(arguments);
  final out = Directory(options['out']).absolute.path;
  Directory(out).createSync(recursive: true);
  final dm = File(options['dm']).absolute.path;
  final resources = options['resources'] == null
      ? Resources.open(executablePath: dm)
      : Resources.directory(Directory(options['resources']).absolute.path);
  final checks = <String>[];

  void check(bool passed, String name) {
    if (!passed) fail('Build analysis check failed: $name');
    checks.add(name);
  }

  Future<String> run(List<String> command) async {
    final result = await Process.run(command.first, command.skip(1).toList());
    final text = '${result.stdout}${result.stderr}';
    File(p.join(out, 'process-${checks.length}.log')).writeAsStringSync(text);
    if (result.exitCode != 0) fail('$command\n$text');
    return text;
  }

  for (final flags in [
    ['-Wl,-map,custom map'],
    ['-Xlinker', '-map', '-Xlinker', 'custom map'],
    ['-Wl,--Map=custom map'],
    ['-Wl,-Map,custom map'],
  ]) {
    check(explicitLinkMap(flags) == 'custom map', 'explicit link map $flags');
  }
  for (final flag in [
    '--print-instructions-sizes-to=elsewhere',
    '--print_instructions_sizes_to=elsewhere',
  ]) {
    var rejected = false;
    try {
      BuildRequest(snapshotFlags: [flag]).validate();
    } on FormatException {
      rejected = true;
    }
    check(rejected, 'managed backend analysis flag: $flag');
  }
  final source = File(p.join(out, 'hello.dart'))
    ..writeAsStringSync("void main() { print('ANALYSIS_PASS'); }\n");

  void verify(BuildArtifact artifact, String root, {required bool executable}) {
    final manifest = readJson(artifact.manifestPath);
    final indexPath = p.join(root, 'analysis/hello/index.json');
    final index = readJson(indexPath);
    check(
      index['artifact_sha256'] == hashFile(artifact.path) &&
          index['artifact_bytes'] == File(artifact.path).lengthSync(),
      'final artifact identity: $root',
    );
    check(
      p.equals(
        p.normalize(
          p.join(p.dirname(indexPath), index['build_output_directory']),
        ),
        root,
      ),
      'explicit output path base: $root',
    );
    final hashes = (manifest['analysis_files'] as Map).cast<String, String>();
    check(
      hashes.isNotEmpty &&
          jsonEncode(hashes) == jsonEncode(artifact.analysisFiles),
      'API analysis files: $root',
    );
    for (final entry in hashes.entries) {
      check(
        hashFile(p.join(root, entry.key)) == entry.value,
        'analysis hash: ${entry.key}',
      );
    }
    for (final group in (manifest['symbol_files'] as Map).values) {
      for (final entry in (group as Map).entries) {
        check(
          hashFile(p.join(root, entry.key)) == entry.value,
          'symbol hash: ${entry.key}',
        );
      }
    }
    for (final relative
        in (manifest['symbol_files']['dart'] as Map).keys.cast<String>()) {
      check(relative.endsWith('.dmsym'), 'bundled Dart symbols: $root');
      final bundle = DartSymbolBundle.fromFile(p.join(root, relative));
      check(
        bundle.manifest['artifact_sha256'] == hashFile(artifact.path) &&
            bundle.manifest['program_id'] == manifest['program_id'] &&
            bundle.manifest['target'] == manifest['target'] &&
            bundle.manifest['runtime_mode'] == manifest['runtime_mode'],
        'symbol bundle identity: $root',
      );
      check(
        (bundle.obfuscationBytes != null) == manifest['obfuscate'],
        'symbol map presence: $root',
      );
    }
    final analysis = p.dirname(indexPath);
    final sizes = jsonDecode(
      File(p.join(analysis, 'instructions.json')).readAsStringSync(),
    ) as List;
    check(
      sizes.isNotEmpty && sizes.every((v) => v['s'] is int && v['n'] is String),
      'AOT instruction sizes: $root',
    );
    check(
      File(p.join(analysis, 'symbols.txt'))
          .readAsStringSync()
          .contains('dm_program_get'),
      'native symbol attribution: $root',
    );
    final inputs = readJson(p.join(analysis, 'inputs.json'));
    check(
      (inputs['archives'] as List).any(
        (v) => v['role'] == 'runtime' && (v['members'] as List).isNotEmpty,
      ),
      'runtime provenance: $root',
    );
    check(
      !Directory(p.join(root, 'work')).existsSync(),
      'successful work cleanup: $root',
    );
    if (executable) {
      final map = File(p.join(analysis, 'link.map')).readAsStringSync();
      final aot = (inputs['generated_objects'] as List).singleWhere(
        (v) => v['role'] == 'dart-aot',
      );
      check(
        map.contains(aot['archive_member']) && map.contains('host.o'),
        'final link object attribution: $root',
      );
      check(
        (manifest['native_debug_files'] as Map).keys.every(
              (v) => v.startsWith('symbols/native/'),
            ) &&
            (manifest['native_debug_files'] as Map).isNotEmpty,
        'native symbol isolation: $root',
      );
    } else {
      check(
        index['link_map'] == null &&
            !File(p.join(analysis, 'link.map')).existsSync() &&
            File(p.join(analysis, 'archive-members.txt')).existsSync(),
        'archive has no final-link map: $root',
      );
    }
    check(Directory(p.join(root, 'logs')).existsSync(), 'log isolation: $root');
    check(
      File(p.join(root, 'logs/hello-analysis-symbols.log')).lengthSync() < 4096,
      'symbol tables are not duplicated into logs: $root',
    );
    check(
      Directory(analysis)
          .listSync()
          .every((f) => !f.path.endsWith('.log') && !f.path.endsWith('.o')),
      'durable materials exclude transient objects/logs: $root',
    );
  }

  try {
    final targets = options['cross']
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
        for (final executable in [false, if (!target.startsWith('ios')) true]) {
          final root = p.join(
            out,
            target,
            mode.name,
            executable ? 'exe' : 'archive',
          );
          final result = await build(
            BuildRequest(
              inputFile: source.path,
              outputName: 'hello',
              target: target,
              runtimeMode: mode,
              outputDirectory: root,
              reportProgress: false,
            ),
            behavior: MainBehavior(),
            emitter: executable ? ExecutableEmitter() : ArchiveEmitter(),
            resources: resources,
          );
          verify(result.artifacts.single, root, executable: executable);
          if (target == 'macos-arm64' && executable) {
            check(
              (await run([result.artifacts.single.path]))
                  .contains('ANALYSIS_PASS'),
              'run $mode image',
            );
            final uuid = await run([
              '/usr/bin/xcrun',
              'dwarfdump',
              '--uuid',
              result.artifacts.single.path,
            ]);
            final dsym = await run([
              '/usr/bin/xcrun',
              'dwarfdump',
              '--uuid',
              p.join(root, 'symbols/native/hello.dSYM'),
            ]);
            check(
              uuid.split(' ')[1] == dsym.split(' ')[1],
              'matching native symbol UUID: $mode',
            );
          } else if (executable) {
            final inputs = readJson(p.join(root, 'analysis/hello/inputs.json'));
            final readelf = p.join(
              p.dirname(inputs['tools']['cc']),
              'llvm-readelf',
            );
            final image = await run([
              readelf,
              '-n',
              result.artifacts.single.path,
            ]);
            final debug = await run([
              readelf,
              '-n',
              p.join(root, 'symbols/native/hello.sym'),
            ]);
            final buildId = RegExp(r'Build ID: ([0-9a-f]+)');
            check(
              buildId.firstMatch(image)?.group(1) != null &&
                  buildId.firstMatch(image)?.group(1) ==
                      buildId.firstMatch(debug)?.group(1),
              'matching native symbol ELF build ID: $target/$mode',
            );
          }
        }
      }
    }
    final project = p.join(out, 'project');
    Directory(p.join(project, 'bin')).createSync(recursive: true);
    source.copySync(p.join(project, 'bin/hello.dart'));
    saveJson(p.join(project, 'pubspec.yaml'), {
      'name': 'analysis_test',
      'executables': {'hello': 'hello'},
    });
    saveJson(p.join(project, 'package_config.json'), {
      'configVersion': 2,
      'packages': [
        {
          'name': 'analysis_test',
          'rootUri': './',
          'packageUri': 'lib/',
          'languageVersion': '3.14',
        },
      ],
    });
    final root = p.join(out, 'output 空格,comma');
    final customMap = p.join(out, 'custom.map');
    final command = [
      dm,
      'run',
      'build',
      '-C',
      project,
      '-o',
      root,
      if (options['resources'] != null) ...['-sdk', resources.root],
      '-obfuscate',
      '-ldflags',
      '-Xlinker -map -Xlinker "$customMap"',
    ];
    final text = await run(command);
    check(
      text.contains('Analysis materials:') &&
          text.contains('Temporary work:') &&
          text.contains('Logs:'),
      'CLI explains output paths',
    );
    final index = readJson(p.join(root, 'analysis/hello/index.json'));
    check(
      hashFile(customMap) == hashFile(p.join(root, 'analysis/hello/link.map')),
      'preserve explicit user map',
    );
    check(
      (index['dart_debug_files'] as Map).keys.every(
            (v) => v.startsWith('symbols/dart/'),
          ) &&
          (index['dart_debug_files'] as Map).length == 1,
      'default Dart symbol isolation',
    );
    final marker = File(p.join(root, 'analysis/hello/stale-marker'))
      ..writeAsStringSync('stale');
    await run(command);
    check(!marker.existsSync(), 'rebuild replaces old analysis');
    await run([
      ...command.where((arg) => arg != '-obfuscate'),
      '-no-obfuscate',
      '-debug-info',
      p.join(root, 'symbols/dart'),
    ]);
    final cliUnobfuscated = readJson(p.join(root, 'analysis/hello/index.json'));
    check(
      (cliUnobfuscated['dart_debug_files'] as Map).length == 1 &&
          (cliUnobfuscated['dart_debug_files'] as Map).keys.single.endsWith(
            '.dmsym',
          ),
      'compiled CLI excludes stale obfuscation maps after disabling obfuscation',
    );
    final disabled = p.join(out, 'disabled');
    final result = await build(
      BuildRequest(
        inputFile: source.path,
        outputDirectory: disabled,
        retainAnalysis: false,
        reportProgress: false,
      ),
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
      resources: resources,
    );
    check(
      !Directory(p.join(disabled, 'analysis')).existsSync() &&
          result.artifacts.single.analysisFiles.isEmpty,
      'API can opt out of analysis',
    );
    final external = p.join(out, 'external-dart-symbols');
    final explicitRoot = p.join(out, 'explicit-debug');
    final explicit = await build(
      BuildRequest(
        inputFile: source.path,
        outputName: 'hello',
        outputDirectory: explicitRoot,
        debugInfo: external,
        obfuscate: true,
        reportProgress: false,
      ),
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
      resources: resources,
    );
    verify(explicit.artifacts.single, explicitRoot, executable: true);
    final explicitIndex = readJson(
      p.join(explicitRoot, 'analysis/hello/index.json'),
    );
    check(
      (explicitIndex['dart_debug_files'] as Map).keys.every(
        (v) => v.startsWith('../external-dart-symbols/'),
      ),
      'explicit external Dart symbols retain valid relative references',
    );
    File(p.join(external, 'hello-macos-arm64-release.unrelated'))
        .writeAsStringSync('not generated by this build');
    await build(
      BuildRequest(
        inputFile: source.path,
        outputName: 'hello',
        outputDirectory: explicitRoot,
        debugInfo: external,
        obfuscate: false,
        reportProgress: false,
      ),
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
      resources: resources,
    );
    final onlyDwarf = DartSymbolBundle.fromFile(
      p.join(external, 'hello-macos-arm64-release.dmsym'),
    );
    check(
      onlyDwarf.obfuscationBytes == null &&
          onlyDwarf.manifest['obfuscate'] == false,
      'unobfuscated rebuild removes map inside the replacement bundle',
    );
    final unobfuscated = readJson(
      p.join(explicitRoot, 'analysis/hello/index.json'),
    );
    check(
      (unobfuscated['dart_debug_files'] as Map).length == 1 &&
          (unobfuscated['dart_debug_files'] as Map).keys.single.endsWith(
            '.dmsym',
          ),
      'only symbols emitted by this build are indexed; stale maps and unrelated files excluded',
    );
    final invalid = File(p.join(out, 'invalid.dart'))
      ..writeAsStringSync('void main( {');
    var failed = false;
    try {
      await build(
        BuildRequest(
          inputFile: invalid.path,
          outputName: 'hello',
          outputDirectory: explicitRoot,
          reportProgress: false,
        ),
        behavior: MainBehavior(),
        emitter: ExecutableEmitter(),
        resources: resources,
      );
    } on FormatException {
      failed = true;
    }
    check(
      failed &&
          !File(p.join(explicitRoot, 'analysis/hello/index.json'))
              .existsSync() &&
          Directory(p.join(explicitRoot, 'work/hello')).existsSync(),
      'failed rebuild retains work and removes stale successful analysis index',
    );
    saveJson(p.join(out, 'verification.json'), {
      'complete': true,
      'targets': targets,
      'checks': checks,
    });
    print('DM_BUILD_ANALYSIS_PASS ${checks.length} checks');
  } finally {
    resources.close();
  }
}
