// R04: exercise upstream hooks with a real C dylib and relocatable bundles.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dm/build.dart';
import 'package:dm/src/util.dart';
import 'package:dartdev/src/native_assets.dart';
import 'package:dart2native/sdk.dart' as sdk;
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
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new directory in build/');
  Directory(out).createSync(recursive: true);
  final checks = <Map<String, dynamic>>[];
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
  // Original hooks invoke the SDK's shell launchers. They dispatch the same dm
  // binary; no separate Dart VM/compiler executable may run.
  final sandbox = File(p.join(out, 'offline.sb'))
    ..writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dartvm|gen_snapshot[^/]*|wasm-opt)$"))
''');

  void record(String name, Object? evidence) {
    checks.add({'name': name, 'passed': true, 'evidence': evidence});
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': hashFile(dm),
      'baseline': 'Locked upstream DartNativeAssetsBuilder/graph + original command source; no independent SDK binary',
      'checks': checks,
    });
  }

  Future<String> run(
    List<String> argv, {
    String? cwd,
    int expected = 0,
    String? contains,
  }) async {
    final process = await Process.start(
      '/usr/bin/sandbox-exec',
      ['-f', sandbox.path, ...argv],
      workingDirectory: cwd ?? out,
      environment: environment,
    );
    final output = process.stdout.transform(utf8.decoder).join();
    final errors = process.stderr.transform(utf8.decoder).join();
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(minutes: 4),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final text = '${await output}${await errors}';
    final log = '${checks.length}.log';
    File(p.join(out, log)).writeAsStringSync(text);
    if (code != expected || (contains != null && !text.contains(contains))) {
      fail(
        'Native assets check failed ($code, expected $expected): $argv\n$text',
      );
    }
    record(argv.join(' '), {
      'exit_code': code,
      'log': log,
      'contains': contains,
    });
    return text;
  }

  Future<String> dart(
    List<String> argv, {
    required String cwd,
    int expected = 0,
    String? contains,
  }) => run(
    [dm, 'dart', ...argv],
    cwd: cwd,
    expected: expected,
    contains: contains,
  );

  void write(String dir, String name, String source) {
    final file = File(p.join(dir, name))..parent.createSync(recursive: true);
    file.writeAsStringSync(source);
  }

  final overrides = <String, Object>{};
  final maintained = readJson(p.join(projectRoot, 'pubspec.yaml'));
  for (final name
      in (maintained['dependency_overrides'] as Map).keys.cast<String>()) {
    overrides[name] = {'path': p.join(buildRoot, 'vendor', name)};
  }

  void package(
    String dir,
    String name, {
    Map<String, Object> dependencies = const {},
    Map<String, Object> dev = const {},
  }) {
    write(
      dir,
      'pubspec.yaml',
      jsonEncode({
        'name': name,
        'version': '1.0.0',
        'environment': {'sdk': '^3.14.0'},
        'dependencies': dependencies,
        'dev_dependencies': dev,
        'dependency_overrides': overrides,
        'executables': {'r04-tool': 'main'},
      }),
    );
  }

  final asset = p.join(out, 'asset package');
  package(
    asset,
    'r04_asset',
    dependencies: {'hooks': 'any', 'code_assets': 'any', 'data_assets': 'any'},
  );
  write(asset, 'lib/native.dart', r'''
import 'dart:ffi';
@Native<Int32 Function()>(assetId: 'package:r04_asset/native.dart', symbol: 'r04_value')
external int nativeValue();
''');
  write(asset, 'hook/build.dart', r'''
import 'dart:io';
import 'package:hooks/hooks.dart';
import 'package:code_assets/code_assets.dart';
import 'package:data_assets/data_assets.dart';
Future<void> main(List<String> args) => build(args, (input, output) async {
  File.fromUri(input.packageRoot.resolve('BUILD_RAN')).writeAsStringSync('yes');
  final failure = File.fromUri(input.packageRoot.resolve('FAIL_BUILD'));
  output.dependencies.add(failure.uri);
  if (failure.existsSync()) throw StateError('R04_BUILD_FAILURE');
  if (input.config.buildCodeAssets) {
    final source = input.outputDirectory.resolve('native.c');
    File.fromUri(source).writeAsStringSync('int r04_value(void) { return 42; }\n');
    final static = File.fromUri(input.packageRoot.resolve('STATIC'));
    output.dependencies.add(static.uri);
    final library = input.outputDirectory.resolve(static.existsSync() ? 'libr04.a' : 'libr04.dylib');
    final object = input.outputDirectory.resolve('native.o');
    final result = await Process.run('/usr/bin/xcrun', ['clang', static.existsSync() ? '-c' : '-dynamiclib', source.toFilePath(), '-o', static.existsSync() ? object.toFilePath() : library.toFilePath()]);
    if (result.exitCode != 0) throw StateError('${result.stdout}${result.stderr}');
    if (static.existsSync()) {
      final archive = await Process.run('/usr/bin/xcrun', ['ar', 'rcs', library.toFilePath(), object.toFilePath()]);
      if (archive.exitCode != 0) throw StateError('${archive.stdout}${archive.stderr}');
    }
    output.assets.code.add(CodeAsset(package: input.packageName, name: 'native.dart',
      file: library, linkMode: static.existsSync() ? StaticLinking() : DynamicLoadingBundled()),
      routing: input.config.linkingEnabled ? ToLinkHook(input.packageName) : const ToAppBundle());
  }
  if (input.config.buildDataAssets) {
    final file = input.outputDirectory.resolve('message.txt');
    File.fromUri(file).writeAsStringSync('R04_DATA');
    output.assets.data.add(DataAsset(package: input.packageName, name: 'message', file: file));
  }
});
''');
  write(asset, 'hook/link.dart', r'''
import 'dart:io';
import 'package:hooks/hooks.dart';
Future<void> main(List<String> args) => link(args, (input, output) async {
  File.fromUri(input.packageRoot.resolve('LINK_RAN')).writeAsStringSync('yes');
  final failure = File.fromUri(input.packageRoot.resolve('FAIL_LINK'));
  output.dependencies.add(failure.uri);
  if (failure.existsSync()) throw StateError('R04_LINK_FAILURE');
  output.assets.addEncodedAssets(input.assets.encodedAssets);
});
''');
  final app = p.join(out, 'app with spaces');
  package(
    app,
    'r04_app',
    dependencies: {
      'r04_asset': {'path': asset},
    },
    dev: {'test': 'any'},
  );
  const mainSource =
      "import 'dart:isolate'; import 'package:r04_asset/native.dart'; Future<void> main() async { print('R04_NATIVE=\${nativeValue()} CHILD=\${await Isolate.run(nativeValue)}'); }\n";
  write(app, 'bin/main.dart', mainSource);
  write(app, 'bin/second.dart', mainSource);
  write(
    app,
    'test/native_test.dart',
    "import 'package:test/test.dart'; import 'package:r04_asset/native.dart'; void main() { test('native asset in test isolate', () { expect(nativeValue(), 42); }); }\n",
  );
  await dart(['pub', 'get', '--offline'], cwd: app);
  final configUri = File(p.join(app, '.dart_tool/package_config.json')).uri;
  final packages = (await DartNativeAssetsBuilder.loadPackageConfig(
    configUri,
  ))!;
  sdk.embeddedSdk = sdk.Sdk.forDirectory(p.dirname(p.dirname(dm)));
  try {
    final builder = DartNativeAssetsBuilder(
      packageConfigUri: configUri,
      packageConfig: packages,
      runPackageName: 'r04_app',
      includeDevDependencies: false,
      verbose: false,
      dataAssetsExperimentEnabled: false,
    );
    final hooked = await builder.packagesWithBuildHooks();
    if (!hooked.contains('r04_asset'))
      fail('Upstream graph did not select dependency hook: $hooked');
    record('upstream graph selects transitive build hook', hooked);
  } finally {
    sdk.embeddedSdk = null;
  }

  await dart(
    ['run', 'bin/main.dart'],
    cwd: app,
    contains: 'R04_NATIVE=42 CHILD=42',
  );
  await dart(
    ['run', 'r04_app:main'],
    cwd: app,
    contains: 'R04_NATIVE=42 CHILD=42',
  );
  await dart(
    ['test', '-r', 'expanded', 'test/native_test.dart'],
    cwd: app,
    contains: 'All tests passed',
  );
  if (!File(p.join(asset, 'BUILD_RAN')).existsSync())
    fail('Build hook did not execute');
  if (File(p.join(asset, 'LINK_RAN')).existsSync())
    fail('JIT must not execute AOT link hooks');
  record('JIT runs build hooks without AOT link hooks', true);
  // compile kernel/JIT must compile hooks themselves and arbitrary source.
  final pure = p.join(app, 'bin/pure.dart');
  write(app, 'bin/pure.dart', "void main() { print('R04_PURE'); }\n");
  for (final kind in ['kernel', 'jit-snapshot']) {
    final output = p.join(out, '$kind output');
    await dart(['compile', kind, '-o', output, pure], cwd: app);
    await run([dm, 'dartvm', output], contains: 'R04_PURE');
  }
  for (final kind in ['exe', 'aot-snapshot']) {
    await dart(
      ['compile', kind, '-o', p.join(out, kind), pure],
      cwd: app,
      expected: 255,
      contains: "'dart compile' does not support build hooks",
    );
  }
  // Upstream's build-hook restriction only covers bin entrypoints.
  final nonBin = p.join(app, 'standalone.dart');
  write(app, 'standalone.dart', "void main() { print('R04_NON_BIN'); }\n");
  for (final kind in ['exe', 'aot-snapshot']) {
    final output = p.join(out, 'non-bin-$kind');
    await dart(['compile', kind, '-o', output, nonBin], cwd: app);
    await run(
      kind == 'exe' ? [output] : [dm, 'dartaotruntime', output],
      contains: 'R04_NON_BIN',
    );
  }
  final bundle = p.join(out, 'cli bundle');
  await dart([
    'build',
    'cli',
    '--target=bin/main.dart',
    '-o',
    bundle,
  ], cwd: app);
  if (!File(p.join(asset, 'LINK_RAN')).existsSync())
    fail('AOT link hook did not execute');
  await run([
    p.join(bundle, 'bundle/bin/main'),
  ], contains: 'R04_NATIVE=42 CHILD=42');
  final moved = Directory(bundle).renameSync(p.join(out, 'relocated bundle'));
  await run(
    [p.join(moved.path, 'bundle/bin/main')],
    cwd: '/',
    contains: 'R04_NATIVE=42 CHILD=42',
  );
  record('bundle executes after relocation and cwd change', true);
  // Explicit root package retains hooks when entrypoint is outside the graph.
  final external = p.join(out, 'outside.dart');
  write(out, 'outside.dart', mainSource);
  await dart([
    'build',
    'cli',
    '--target=$external',
    '--root-package=r04_app',
    '--packages=${configUri.toFilePath()}',
    '-o',
    bundle,
  ], cwd: app);
  await run([
    p.join(bundle, 'bundle/bin/outside'),
  ], contains: 'R04_NATIVE=42 CHILD=42');
  await dart([
    'build',
    'cli',
    '--target=bin/main.dart',
    '--target=bin/second.dart',
    '-o',
    bundle,
  ], cwd: app);
  await run([
    p.join(bundle, 'bundle/bin/second'),
  ], contains: 'R04_NATIVE=42 CHILD=42');
  if (File(p.join(bundle, 'bundle/bin/main')).existsSync())
    fail('Repeated --target must retain the upstream last value');
  record('repeated --target keeps upstream last-wins semantics', true);
  await dart(
    [
      '--enable-experiment=data-assets',
      'build',
      'cli',
      '--target=bin/main.dart',
      '-o',
      bundle,
    ],
    cwd: app,
    expected: 254,
    contains: 'Unavailable experiment: data-assets',
  );
  record('data assets retains locked stable channel experiment gate', true);
  // The original installer creates its own helper root and intentionally does
  // not inherit dependency_overrides from the installed package. Give it an
  // entirely local path graph without changing any maintained vendor source.
  final copied = <String>{};

  String installDependency(String name) {
    final target = p.join(out, 'install dependencies', name);
    if (!copied.add(name)) return target;
    final original = p.join(buildRoot, 'vendor', name);
    final spec = readJson(p.join(original, 'pubspec.yaml'));
    final deps = <String, Object>{};
    for (final dependency
        in (spec['dependencies'] as Map? ?? {}).keys.cast<String>()) {
      deps[dependency] = {'path': installDependency(dependency)};
    }
    spec['dependencies'] = deps;
    spec.remove('dev_dependencies');
    spec.remove('dependency_overrides');
    spec.remove('resolution');
    spec.remove('workspace');
    write(target, 'pubspec.yaml', jsonEncode(spec));
    for (final file in Directory(
      p.join(original, 'lib'),
    ).listSync(recursive: true).whereType<File>()) {
      final destination = File(
        p.join(
          target,
          'lib',
          p.relative(file.path, from: p.join(original, 'lib')),
        ),
      );
      destination.parent.createSync(recursive: true);
      file.copySync(destination.path);
    }
    return target;
  }

  final assetSpec = readJson(p.join(asset, 'pubspec.yaml'));
  assetSpec['dependencies'] = {
    for (final name in ['hooks', 'code_assets', 'data_assets'])
      name: {'path': installDependency(name)},
  };
  saveJson(p.join(asset, 'pubspec.yaml'), assetSpec);
  final appSpec = readJson(p.join(app, 'pubspec.yaml'));
  appSpec['executables'] = {'r04-tool': 'main', 'r04-second': 'second'};
  saveJson(p.join(app, 'pubspec.yaml'), appSpec);
  await dart(['pub', 'get', '--offline'], cwd: app);
  await dart(['install', app], cwd: app);
  await run(
    [p.join(environment['DART_DATA_HOME']!, 'install/bin/r04-tool')],
    cwd: '/',
    contains: 'R04_NATIVE=42 CHILD=42',
  );
  await run(
    [p.join(environment['DART_DATA_HOME']!, 'install/bin/r04-second')],
    cwd: '/',
    contains: 'R04_NATIVE=42 CHILD=42',
  );
  record(
    'installer builds multiple executables with shared linked assets',
    true,
  );
  await dart(['uninstall', 'r04_app'], cwd: app);

  // Same resolved graph, unrelated hook package: upstream AOT traverses only
  // dependencies of the selected root, not every package_config entry.
  final unrelated = p.join(out, 'unrelated');
  package(unrelated, 'r04_unrelated');
  write(unrelated, 'hook/build.dart', "throw 'MUST_NOT_RUN';\n");
  write(unrelated, 'hook/link.dart', "throw 'MUST_NOT_RUN';\n");
  final clean = p.join(out, 'clean');
  package(
    clean,
    'r04_clean',
    dev: {
      'r04_unrelated': {'path': unrelated},
    },
  );
  write(clean, 'bin/main.dart', "void main() { print('R04_CLEAN'); }\n");
  await dart(['pub', 'get', '--offline'], cwd: clean);
  for (final kind in ['exe', 'aot-snapshot', 'kernel', 'jit-snapshot']) {
    final output = p.join(out, 'clean-$kind');
    await dart([
      'compile',
      kind,
      '-o',
      output,
      p.join(clean, 'bin/main.dart'),
    ], cwd: clean);
    await run(
      kind == 'exe'
          ? [output]
          : [dm, kind == 'aot-snapshot' ? 'dartaotruntime' : 'dartvm', output],
      contains: 'R04_CLEAN',
    );
  }
  // Upstream ignores a link-only package in run (no build hook discovery).
  final linkOnly = p.join(out, 'link only');
  package(linkOnly, 'r04_link_only');
  write(linkOnly, 'bin/main.dart', "void main() { print('R04_LINK_ONLY'); }\n");
  write(linkOnly, 'hook/link.dart', "throw 'MUST_NOT_RUN';\n");
  await dart(['pub', 'get', '--offline'], cwd: linkOnly);
  await dart(
    ['run', 'bin/main.dart'],
    cwd: linkOnly,
    contains: 'R04_LINK_ONLY',
  );
  final failure = File(p.join(asset, 'FAIL_BUILD'))..writeAsStringSync('yes');
  await dart(
    ['run', 'bin/main.dart'],
    cwd: app,
    expected: 255,
    contains: 'R04_BUILD_FAILURE',
  );
  await dart(
    ['build', 'cli', '--target=bin/main.dart', '-o', bundle],
    cwd: app,
    expected: 255,
    contains: 'R04_BUILD_FAILURE',
  );
  failure.deleteSync();
  final linkFailure = File(p.join(asset, 'FAIL_LINK'))
    ..writeAsStringSync('yes');
  await dart(
    ['build', 'cli', '--target=bin/main.dart', '-o', bundle],
    cwd: app,
    expected: 255,
    contains: 'R04_LINK_FAILURE',
  );
  linkFailure.deleteSync();
  final staticFlag = File(p.join(asset, 'STATIC'))..writeAsStringSync('yes');
  await dart(
    ['build', 'cli', '--target=bin/main.dart', '-o', bundle],
    cwd: app,
    expected: 255,
    contains: 'has a link mode "static"',
  );
  staticFlag.deleteSync();
  // Public project/source constructors still reject all hooks, including ones
  // outside the selected executable's dependency graph.
  for (final construct in <Project Function()>[
    () => Project(app),
    () => Project.source(pure, packageConfig: configUri.toFilePath()),
    () => Project(linkOnly),
  ]) {
    var rejected = false;
    try {
      construct();
    } catch (error) {
      rejected = '$error'.contains('Native Assets hooks');
    }
    if (!rejected) fail('dm product hook policy was weakened');
    record('dm product rejects hooks', true);
  }
  final resources = Resources.open(executablePath: dm);
  try {
    var rejected = false;
    try {
      await build(
        BuildRequest(
          inputFile: pure,
          packages: configUri.toFilePath(),
          outputDirectory: p.join(out, 'product'),
        ),
        behavior: MainBehavior(),
        emitter: ExecutableEmitter(),
        resources: resources,
      );
    } catch (error) {
      rejected = '$error'.contains('Native Assets hooks');
    }
    if (!rejected) fail('Public build() accepted hooks');
    record('public build API retains hook restriction', true);
  } finally {
    resources.close();
  }
  await run(
    [dm, 'run', 'build', '-C', app],
    expected: 1,
    contains: 'Native Assets hooks',
  );
  Directory(environment['TMPDIR']!).deleteSync(recursive: true);
  final report = readJson(p.join(out, 'verification.json'))
    ..['complete'] = true;
  saveJson(p.join(out, 'verification.json'), report);
  print('DM_NATIVE_ASSETS_PASS ${checks.length} checks');
}
