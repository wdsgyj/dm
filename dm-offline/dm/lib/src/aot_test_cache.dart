import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'aot_test_runner.dart';
import 'build_options.dart' show hostTarget;
import 'resources.dart';
import 'util.dart';

/// One writer owns the output for the entire run, including suite execution.
/// Keep the lock file: removing it could let another process lock a new inode.
class AotTestOutput {
  final Directory root;
  final RandomAccessFile lock;

  Directory get current => Directory(p.join(root.path, 'current'));

  Directory get suites => Directory(p.join(root.path, 'suites'));

  AotTestOutput._(this.root, this.lock);

  static Future<AotTestOutput> open(Directory root, String project) async {
    final lock = await File(p.join(root.path, 'test.lock'))
        .open(mode: FileMode.append);
    try {
      try {
        await lock.lock(FileLock.exclusive);
      } on FileSystemException {
        stderr.writeln('dmr test: waiting for the cache lock in ${root.path}');
        await lock.lock(FileLock.blockingExclusive);
      }
      final output = AotTestOutput._(root, lock);
      final ownerFile = File(p.join(root.path, 'dmr-test.json'));
      Map<String, dynamic>? owner;
      if (ownerFile.existsSync()) owner = readJson(ownerFile.path);
      if (owner != null && owner['schema'] != 1) {
        throw const FormatException(
          'Unsupported dmr test cache layout. Choose another -o directory.',
        );
      }
      if (owner == null &&
          (output.current.existsSync() || output.suites.existsSync())) {
        throw const FormatException(
          'Output contains unowned current/suites directories. Choose another -o directory.',
        );
      }
      _remove(output.current.path);
      if (owner != null && owner['project'] != project)
        _remove(output.suites.path);
      output.current.createSync(recursive: true);
      output.suites.createSync(recursive: true);
      saveJson(ownerFile.path, {'schema': 1, 'project': project});
      // Migrate only directories positively identified as our previous layout.
      for (final directory
          in root.listSync(followLinks: false).whereType<Directory>()) {
        if (!p.basename(directory.path).startsWith('run-')) continue;
        final record = _readRecord(p.join(directory.path, 'run.json'));
        if (record?['test_execution'] == 'aot' &&
            record?['controller_execution'] == 'jit') {
          directory.deleteSync(recursive: true);
        }
      }
      // Filtered runs keep other existing suites; deleted tests lose their cache.
      for (final directory
          in output.suites
              .listSync(followLinks: false)
              .whereType<Directory>()) {
        final record = _readRecord(p.join(directory.path, 'suite.json'));
        final uri = Uri.tryParse(record?['uri'] as String? ?? '');
        if (uri == null ||
            uri.scheme != 'file' ||
            !File.fromUri(uri).existsSync()) {
          directory.deleteSync(recursive: true);
        }
      }
      return output;
    } catch (_) {
      await lock.close();
      rethrow;
    }
  }

  Map<String, int> cacheStatistics(String runId) {
    var hits = 0, builds = 0;
    for (final directory
        in suites.listSync(followLinks: false).whereType<Directory>()) {
      final record = _readRecord(p.join(directory.path, 'cache-use.json'));
      if (record?['run_id'] != runId) continue;
      if (record?['status'] == 'hit') hits++;
      if (record?['status'] == 'build') builds++;
    }
    return {'cache_hits': hits, 'cache_builds': builds};
  }

  Future<void> close() async {
    // Temporary compiler and package:test files never accumulate between runs.
    _remove(p.join(current.path, 'tmp'));
    await lock.close();
  }
}

void _remove(String path) {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.directory)
    Directory(path).deleteSync(recursive: true);
  if (type == FileSystemEntityType.link) Link(path).deleteSync();
  if (type == FileSystemEntityType.file) File(path).deleteSync();
}

Map<String, dynamic>? _readRecord(String path) {
  try {
    return readJson(path);
  } on FileSystemException {
    return null;
  } on FormatException {
    return null;
  } on TypeError {
    return null;
  }
}

Future<String> _digest(String path) async =>
    (await sha256.bind(File(path).openRead()).first).toString();

/// Fingerprint actual compiler/runtime data, not just their paths or timestamps.
/// Compute once per invocation; reporter, name/tag filters and -v do not rebuild.
Future<String> aotTestCompilerFingerprint(String mode) async {
  final resources = Resources.open();
  try {
    final sdk = readJson(resources.path('sdk.json'));
    final runtime = sdk['runtimes'][hostTarget][mode] as Map;
    final paths = [
      Platform.resolvedExecutable,
      resources.path('sdk.json'),
      resources.path(
        'platform/vm_platform${mode == 'release' ? '_product' : ''}.dill',
      ),
      resources.path(runtime['archive'] as String),
      resources.path('include/internal/dm_session.h'),
      resources.path('standalone.c'),
    ];
    final inputs = <String, Object?>{
      'schema': 1,
      'target': hostTarget,
      'mode': mode,
      'runner': aotTestRunnerSource,
      'environment': {
        for (final name in [
          'DEVELOPER_DIR',
          'SDKROOT',
          'MACOSX_DEPLOYMENT_TARGET',
        ])
          name: Platform.environment[name],
      },
      'files': [
        for (final path in paths) [path, await _digest(path)],
      ],
    };
    // A toolchain upgrade or xcode-select change must invalidate native links.
    final toolchain = <Object?>[];
    for (final args in [
      ['--sdk', 'macosx', '--show-sdk-path'],
      ['--sdk', 'macosx', '--show-sdk-version'],
      ['--sdk', 'macosx', 'clang++', '--version'],
    ]) {
      final result = await Process.run('/usr/bin/xcrun', args);
      toolchain.add([args, result.exitCode, result.stdout, result.stderr]);
    }
    inputs['toolchain'] = toolchain;
    return sha256.convert(utf8.encode(jsonEncode(inputs))).toString();
  } finally {
    resources.close();
  }
}

/// Parse the public builder's Ninja depfile, including escaped paths and $$.
Set<String> _dependencies(String text) {
  var separator = -1;
  for (var i = 0; i < text.length; i++) {
    if (text[i] == r'\') {
      i++;
      continue;
    }
    if (text[i] == ':') {
      separator = i;
      break;
    }
  }
  if (separator < 0) throw const FormatException('Missing dependency rule');
  final result = <String>{};
  final token = StringBuffer();

  void flush() {
    if (token.isNotEmpty) {
      result.add(token.toString());
      token.clear();
    }
  }

  for (var i = separator + 1; i < text.length; i++) {
    final c = text[i];
    if (c == r'\' && i + 1 < text.length) {
      token.write(text[++i]);
    } else if (c == r'$' && i + 1 < text.length && text[i + 1] == r'$') {
      token.write(c);
      i++;
    } else if (c == ' ' || c == '\n' || c == '\r' || c == '\t') {
      flush();
    } else {
      token.write(c);
    }
  }
  flush();
  return result;
}

Future<bool> _matches(Map files) async {
  for (final entry in files.entries) {
    final path = entry.key as String;
    if (entry.value == null) {
      if (File(path).existsSync()) return false;
    } else {
      if (!File(path).existsSync() || await _digest(path) != entry.value)
        return false;
    }
  }
  return true;
}

Future<int> withAotTestCache(
  Map<String, dynamic> config,
  String input,
  String output,
  Future<int> Function() compile,
) async {
  final directory = p.dirname(input);
  final cacheFile = File(p.join(directory, 'cache.json'));
  final key = sha256
      .convert(
        utf8.encode(
          jsonEncode({
            'compiler': config['compiler_fingerprint'],
            'pipeline_extensions': config['pipeline_extensions'],
            'project': config['project'],
            'packages': config['packages'],
            'bootstrap': await _digest(input),
          }),
        ),
      )
      .toString();
  final cached = _readRecord(cacheFile.path);
  var hit = false;
  try {
    hit =
        cached?['schema'] == 1 &&
        cached?['key'] == key &&
        await _matches(cached!['inputs'] as Map) &&
        await _matches(cached['outputs'] as Map);
  } on FileSystemException {
    hit = false;
  } on TypeError {
    hit = false;
  }
  saveJson(p.join(directory, 'cache-use.json'), {
    'run_id': config['run_id'],
    'status': hit ? 'hit' : 'build',
  });
  if (hit) {
    stdout.writeln('[aot test cache] hit: $input');
    return 0;
  }
  stdout.writeln('[aot test cache] build: $input');
  // A failed rebuild must never leave a valid record or execute old machine code.
  if (cacheFile.existsSync()) cacheFile.deleteSync();
  _remove(output);
  final started = DateTime.now();
  final code = await compile();
  if (code != 0) return code;
  final dependencies = _dependencies(
    File(p.join(output, 'dependencies.d')).readAsStringSync(),
  );
  dependencies.addAll([input, config['packages'] as String]);
  // Track package metadata and absent hook files too, so newly added hooks are
  // rejected by the compiler instead of silently bypassing its validation.
  final packageConfig = File(config['packages'] as String);
  final packages = readJson(packageConfig.path)['packages'] as List;
  for (final package in packages.cast<Map>()) {
    final root = packageConfig.uri.resolve(package['rootUri'] as String);
    for (final relative in [
      'pubspec.yaml',
      'hook/build.dart',
      'hook/link.dart',
    ]) {
      dependencies.add(root.resolve(relative).toFilePath());
    }
  }
  for (final root in [
    config['project'] as String,
    p.dirname(packageConfig.parent.path),
  ]) {
    dependencies.addAll([
      p.join(root, 'pubspec.yaml'),
      p.join(root, 'pubspec.lock'),
    ]);
  }
  final inputs = <String, String?>{};
  for (final path in dependencies.toList()..sort()) {
    final file = File(path);
    if (file.existsSync() && file.lastModifiedSync().isAfter(started)) {
      stdout.writeln(
        '[aot test cache] inputs changed during build; not cached',
      );
      return 0;
    }
    inputs[path] = file.existsSync() ? await _digest(path) : null;
  }
  final outputs = <String, String>{};
  // Includes machine code, native symbols and manifests; corruption rebuilds.
  for (final file in Directory(
    output,
  ).listSync(recursive: true).whereType<File>()) {
    outputs[file.path] = await _digest(file.path);
  }
  saveJson(cacheFile.path, {
    'schema': 1,
    'key': key,
    'inputs': inputs,
    'outputs': outputs,
  });
  return 0;
}
