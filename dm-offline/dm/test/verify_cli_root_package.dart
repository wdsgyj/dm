// R10: root-package controls the upstream hooks graph, independently of the
// source-only compiler's Project. Exercise real assets and bin/lib boundaries.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dart2native/sdk.dart' as sdk;
import 'package:dartdev/src/native_assets.dart';
import 'package:dm/src/util.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync()) {
    fail('Use a new directory in build/');
  }
  Directory(out).createSync(recursive: true);
  final checks = <Map<String, Object?>>[];

  void save(bool complete) => saveJson(p.join(out, 'verification.json'), {
    'complete': complete,
    'dm_sha256': hashFile(dm),
    'baseline':
        'Locked upstream DartNativeAssetsBuilder/package graph and '
        'build cli bin/lib rules; no independent upstream SDK binary',
    'sandbox': 'network and independent SDK helpers denied',
    'checks': checks,
  });

  void check(String name, bool passed, [Object? evidence]) {
    checks.add({'name': name, 'passed': passed, 'evidence': evidence});
    save(false);
    if (!passed) fail('R10 check failed: $name\n$evidence');
  }

  void write(String root, String relative, String source) {
    final file = File(p.join(root, relative))
      ..parent.createSync(recursive: true);
    file.writeAsStringSync(source);
  }

  final environment = {
    'HOME': p.join(out, 'home'),
    'PUB_CACHE': p.join(out, 'pub-cache'),
    'DART_DATA_HOME': p.join(out, 'data'),
    'TMPDIR': p.join(out, 'tmp/'),
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_VM_OPTIONS': '',
  };
  Directory(environment['HOME']!).createSync();
  Directory(environment['TMPDIR']!).createSync();
  final sandbox = p.join(out, 'offline.sb');
  write(out, 'offline.sb', r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dartvm|gen_snapshot[^/]*|wasm-opt)$"))
''');

  Future<String> run(
    List<String> argv, {
    required String cwd,
    int expected = 0,
    String? contains,
  }) async {
    final process = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox, ...argv],
      workingDirectory: cwd,
      environment: environment,
    );
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(minutes: 4),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final output = '${await stdoutFuture}${await stderrFuture}';
    final log = '${checks.length}.log';
    write(out, log, output);
    check(
      'process: ${argv.join(' ')}',
      code == expected && (contains == null || output.contains(contains)),
      {'exit_code': code, 'expected': expected, 'log': log},
    );
    return output;
  }

  final workspace = p.join(out, 'workspace with spaces');
  final roots = {
    'r10_a': p.join(workspace, 'root A'),
    'r10_b': p.join(workspace, 'root B'),
  };
  final assets = {
    for (final name in [
      'common',
      'asset_a',
      'asset_b',
      'dev_a',
      'dev_b',
      'unrelated',
    ])
      'r10_$name': p.join(out, 'packages', name),
  };

  Map<String, Object> local(String name) => {'path': assets[name]!};

  final overrides = <String, Object>{
    for (final name
        in (readJson(
                  p.join(projectRoot, 'pubspec.yaml'),
                )['dependency_overrides']
                as Map)
            .keys
            .cast<String>())
      name: {'path': p.join(buildRoot, 'vendor', name)},
  };
  write(
    workspace,
    'pubspec.yaml',
    jsonEncode({
      'name': 'r10_workspace',
      'environment': {'sdk': '^3.14.0'},
      'workspace': ['root A', 'root B'],
      'dev_dependencies': {'r10_unrelated': local('r10_unrelated')},
      'dependency_overrides': overrides,
    }),
  );
  for (final entry in assets.entries) {
    write(
      entry.value,
      'pubspec.yaml',
      jsonEncode({
        'name': entry.key,
        'environment': {'sdk': '^3.14.0'},
        'dependencies': {
          'hooks': 'any',
          'code_assets': 'any',
          if (entry.key == 'r10_asset_a' || entry.key == 'r10_asset_b')
            'r10_common': local('r10_common'),
        },
      }),
    );
    write(entry.value, 'lib/native.dart', '''
import 'dart:ffi';
@Native<Int32 Function()>(assetId: 'package:${entry.key}/native.dart', symbol: 'r10_value')
external int nativeValue();
''');
    write(entry.value, 'hook/build.dart', r'''
import 'dart:io';
import 'package:hooks/hooks.dart';
import 'package:code_assets/code_assets.dart';
Future<void> main(List<String> args) => build(args, (input, output) async {
  File.fromUri(input.packageRoot.resolve('BUILD_RAN')).writeAsStringSync('yes');
  if (!input.config.buildCodeAssets) return;
  final source = input.outputDirectory.resolve('native.c');
  File.fromUri(source).writeAsStringSync('int r10_value(void) { return 42; }\n');
  final library = input.outputDirectory.resolve('lib${input.packageName}.dylib');
  final result = await Process.run('/usr/bin/xcrun', ['clang', '-dynamiclib',
    source.toFilePath(), '-o', library.toFilePath()]);
  if (result.exitCode != 0) throw StateError('${result.stdout}${result.stderr}');
  output.assets.code.add(CodeAsset(package: input.packageName, name: 'native.dart',
    file: library, linkMode: DynamicLoadingBundled()), routing: ToLinkHook(input.packageName));
});
''');
    write(entry.value, 'hook/link.dart', r'''
import 'dart:io';
import 'package:hooks/hooks.dart';
Future<void> main(List<String> args) => link(args, (input, output) async {
  File.fromUri(input.packageRoot.resolve('LINK_RAN')).writeAsStringSync('yes');
  output.assets.addEncodedAssets(input.assets.encodedAssets);
});
''');
  }
  const source = '''
import 'dart:isolate';
import 'package:r10_common/native.dart';
Future<void> main() async {
  print('R10_NATIVE=\${nativeValue()} CHILD=\${await Isolate.run(nativeValue)}');
}
''';
  for (final entry in roots.entries) {
    final suffix = entry.key == 'r10_a' ? 'a' : 'b';
    write(
      entry.value,
      'pubspec.yaml',
      jsonEncode({
        'name': entry.key,
        'environment': {'sdk': '^3.14.0'},
        'resolution': 'workspace',
        'dependencies': {'r10_asset_$suffix': local('r10_asset_$suffix')},
        'dev_dependencies': {'r10_dev_$suffix': local('r10_dev_$suffix')},
      }),
    );
    write(entry.value, 'lib/main.dart', source);
    write(entry.value, 'test/main.dart', source);
  }
  // Upstream path.canonicalize is lexical. A symlink spelling under bin/lib
  // excludes dev hooks; the physical external spelling includes them.
  final externalBin = p.join(out, 'external bin');
  write(externalBin, 'main.dart', source);
  Link(p.join(roots['r10_a']!, 'bin')).createSync(externalBin);
  final externalLib = p.join(out, 'external lib');
  write(externalLib, 'main.dart', source);
  Directory(p.join(roots['r10_b']!, 'lib')).deleteSync(recursive: true);
  Link(p.join(roots['r10_b']!, 'lib')).createSync(externalLib);
  write(roots['r10_b']!, 'bin/main.dart', source);
  final outside = p.join(out, 'outside entry.dart');
  write(out, 'outside entry.dart', source);
  await run([dm, 'dart', 'pub', 'get', '--offline'], cwd: workspace);
  final config = File(p.join(workspace, '.dart_tool/package_config.json')).uri;
  final packages = (await DartNativeAssetsBuilder.loadPackageConfig(config))!;

  Future<void> buildCase(
    String name,
    String target, {
    String? root,
    required String selected,
    required bool includeDev,
  }) async {
    final suffix = selected == 'r10_a' ? 'a' : 'b';
    final expected = [
      'r10_common',
      'r10_asset_$suffix',
      if (includeDev) 'r10_dev_$suffix',
    ]..sort();
    final previousSdk = sdk.embeddedSdk;
    sdk.embeddedSdk = sdk.Sdk.forDirectory(p.dirname(p.dirname(dm)));
    try {
      final builder = DartNativeAssetsBuilder(
        packageConfigUri: config,
        packageConfig: packages,
        runPackageName: selected,
        includeDevDependencies: includeDev,
        verbose: false,
        dataAssetsExperimentEnabled: false,
      );
      final graph = await builder.packagesWithBuildHooks()
        ..sort();
      check(
        '$name: upstream graph',
        graph.join(',') == expected.join(','),
        graph,
      );
    } finally {
      sdk.embeddedSdk = previousSdk;
    }
    // Force fresh hook execution so marker assertions cannot pass from cache.
    final cache = Directory(p.join(workspace, '.dart_tool/hooks_runner'));
    if (cache.existsSync()) cache.deleteSync(recursive: true);
    for (final dir in assets.values) {
      for (final marker in ['BUILD_RAN', 'LINK_RAN']) {
        final file = File(p.join(dir, marker));
        if (file.existsSync()) file.deleteSync();
      }
    }
    final output = p.join(out, name);
    await run([
      dm,
      'dart',
      'build',
      'cli',
      '--target=$target',
      '--packages=${config.toFilePath()}',
      if (root != null) '--root-package=$root',
      '-o',
      output,
    ], cwd: roots['r10_b']!);
    for (final marker in ['BUILD_RAN', 'LINK_RAN']) {
      final actual = [
        for (final e in assets.entries)
          if (File(p.join(e.value, marker)).existsSync()) e.key,
      ]..sort();
      check(
        '$name: $marker selects only root graph',
        actual.join(',') == expected.join(','),
        actual,
      );
    }
    final libraries =
        Directory(p.join(output, 'bundle/lib'))
            .listSync()
            .whereType<File>()
            .map((f) => p.basename(f.path))
            .toList()
          ..sort();
    final wanted = expected.map((e) => 'lib$e.dylib').toList()..sort();
    check(
      '$name: exact bundled assets',
      libraries.join(',') == wanted.join(','),
      libraries,
    );
    final executable = p.join(
      output,
      'bundle/bin',
      // Match the original command's executableName from sourceUri.path,
      // including URI escapes in a source filename containing spaces.
      p.basenameWithoutExtension(File(target).absolute.uri.path),
    );
    await run([executable], cwd: '/', contains: 'R10_NATIVE=42 CHILD=42');
    // Reuse one destination for relocation; do not accumulate duplicate bundles.
    final movedPath = p.join(out, 'relocated');
    final moved = Directory(movedPath);
    if (moved.existsSync()) moved.deleteSync(recursive: true);
    Directory(output).renameSync(movedPath);
    await run(
      [p.join(movedPath, 'bundle/bin', p.basename(executable))],
      cwd: '/',
      contains: 'R10_NATIVE=42 CHILD=42',
    );
  }

  await buildCase(
    'inferred-symlink-bin',
    p.join(roots['r10_a']!, 'bin/main.dart'),
    selected: 'r10_a',
    includeDev: false,
  );
  await buildCase(
    'explicit-symlink-bin',
    p.join(externalBin, 'main.dart'),
    root: 'r10_a',
    selected: 'r10_a',
    includeDev: true,
  );
  await buildCase(
    'explicit-symlink-lib',
    p.join(externalLib, 'main.dart'),
    root: 'r10_b',
    selected: 'r10_b',
    includeDev: true,
  );
  await buildCase(
    'inferred-symlink-lib',
    p.join(roots['r10_b']!, 'lib/main.dart'),
    selected: 'r10_b',
    includeDev: false,
  );
  await buildCase(
    'normal-bin',
    p.join(roots['r10_b']!, 'bin/main.dart'),
    selected: 'r10_b',
    includeDev: false,
  );
  await buildCase(
    'non-bin-entry',
    p.join(roots['r10_a']!, 'test/main.dart'),
    selected: 'r10_a',
    includeDev: true,
  );
  await buildCase(
    'outside-root-a',
    outside,
    root: 'r10_a',
    selected: 'r10_a',
    includeDev: true,
  );
  await buildCase(
    'outside-root-b',
    outside,
    root: 'r10_b',
    selected: 'r10_b',
    includeDev: true,
  );
  // Explicit root takes priority over the package which owns the source URI.
  await buildCase(
    'explicit-root-overrides-owner',
    p.join(roots['r10_b']!, 'bin/main.dart'),
    root: 'r10_a',
    selected: 'r10_a',
    includeDev: true,
  );
  await run(
    [
      dm,
      'dart',
      'build',
      'cli',
      '--target=$outside',
      '--packages=${config.toFilePath()}',
      '-o',
      p.join(out, 'missing-root'),
    ],
    cwd: roots['r10_b']!,
    expected: 255,
    contains: '--root-package',
  );
  save(true);
  print('DM_CLI_ROOT_PACKAGE_PASS ${checks.length} checks');
}
