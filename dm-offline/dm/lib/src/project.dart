import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'util.dart';

// Only original-tool adapters import this factory. The exported Project API
// keeps its hook policy and does not expose a caller-selectable bypass.
Project sourceProjectForOriginalTool(String input, {String? packageConfig}) =>
    Project._source(input, packageConfig: packageConfig, checkHooks: false);

class Project {
  final String root;
  late final Map pubspec;
  late final String name;
  late final String packages;
  late final Map<String, Uri> packageRoots;

  Project(String directory, {String? packageConfig})
    : root = Directory(directory).absolute.path {
    final file = File(p.join(root, 'pubspec.yaml'));
    if (!file.existsSync()) fail('pubspec.yaml missing: $root');
    final parsed = loadYaml(file.readAsStringSync());
    if (parsed is! Map) fail('pubspec.yaml must be a mapping');
    pubspec = parsed;
    name = filename(pubspec['name'], 'pubspec name');
    String? config = packageConfig == null
        ? null
        : File(packageConfig).absolute.path;
    var current = root;
    while (config == null) {
      final visible = p.join(current, 'package_config.json');
      final candidate = File(visible).existsSync()
          ? visible
          : p.join(current, '.dart_tool', 'package_config.json');
      if (File(candidate).existsSync()) {
        config = candidate;
        break;
      }
      final parent = p.dirname(current);
      if (parent == current) break;
      current = parent;
    }
    if (config == null)
      fail('Run dart pub get first: package_config.json missing for $root');
    packages = config;
    final uri = File(packages).uri;
    final entries = readJson(packages)['packages'] as List;
    packageRoots = {
      for (final e in entries)
        e['name'] as String: Uri.directory(
          uri.resolve(e['rootUri']).toFilePath(),
        ).resolve(e['packageUri'] ?? 'lib/'),
    };
    final own = entries.where((e) => e['name'] == name).firstOrNull;
    if (own == null ||
        !p.equals(
          p.normalize(uri.resolve(own['rootUri']).toFilePath()),
          p.normalize(root),
        )) {
      fail(
        'package_config.json does not describe this project; run dart pub get in $root',
      );
    }
    // pub get does not execute code asset hooks. Reject rather than omit assets.
    for (final e in entries) {
      final packageRoot = uri.resolve(e['rootUri']).toFilePath();
      if (File(p.join(packageRoot, 'hook', 'build.dart')).existsSync() ||
          File(p.join(packageRoot, 'hook', 'link.dart')).existsSync()) {
        fail(
          'Native Assets hooks are not supported yet: ${e['name']}. Package FFI libraries explicitly instead.',
        );
      }
    }
  }

  /// API-only source/Kernel builds need no pubspec or executables declaration.
  Project.source(String input, {String? packageConfig})
    : this._source(input, packageConfig: packageConfig);

  Project._source(String input, {String? packageConfig, bool checkHooks = true})
    : root = File(input).absolute.parent.path {
    if (!File(input).existsSync()) fail('Input does not exist: $input');
    name = artifactFilename(p.basenameWithoutExtension(input));
    pubspec = const {};
    var current = root;
    String? config = packageConfig == null
        ? null
        : File(packageConfig).absolute.path;
    while (config == null) {
      for (final candidate in [
        p.join(current, '.dart_tool/package_config.json'),
        p.join(current, 'package_config.json'),
      ]) {
        if (File(candidate).existsSync()) {
          config = candidate;
          break;
        }
      }
      final parent = p.dirname(current);
      if (config != null || parent == current) break;
      current = parent;
    }
    packages = config ?? '';
    packageRoots = {};
    if (checkHooks && config != null) {
      final uri = File(config).uri;
      for (final e in readJson(config)['packages'] as List) {
        final packageRoot = uri.resolve(e['rootUri']).toFilePath();
        if (File(p.join(packageRoot, 'hook/build.dart')).existsSync() ||
            File(p.join(packageRoot, 'hook/link.dart')).existsSync())
          fail('Native Assets hooks are not supported: ${e['name']}');
      }
    }
  }

  String library(Object? raw) {
    if (raw is! String || raw.isEmpty)
      fail('library must be a project path or package: URI');
    final uri = Uri.parse(raw);
    Uri file;
    if (uri.scheme == 'package') {
      final segments = uri.pathSegments;
      final base = packageRoots[segments.first];
      if (base == null || segments.length < 2 || segments.contains('..'))
        fail('Unresolved package URI: $raw');
      file = base.resolve(segments.skip(1).join('/'));
    } else {
      if (uri.hasScheme || p.isAbsolute(raw))
        fail('library must be a relative project path or package URI');
      final path = p.normalize(p.join(root, raw));
      if (!p.isWithin(root, path)) fail('library escapes project: $raw');
      file = File(path).uri;
    }
    if (!File.fromUri(file).existsSync()) fail('Library does not exist: $raw');
    return uri.scheme == 'package' ? raw : file.toString();
  }

  List<Map<String, dynamic>> bindings() {
    final dm = pubspec['dart_mobile'];
    if (dm is! Map) fail('dart_mobile.libraries is required in library mode');
    requireKeys(dm, {'libraries'}, 'dart_mobile');
    final libraries = dm['libraries'];
    if (libraries is! List || libraries.isEmpty)
      fail('dart_mobile.libraries must be a nonempty array');
    final result = <Map<String, dynamic>>[];
    final routes = <String>{};
    for (final raw in libraries) {
      if (raw is! Map) fail('Each library must be a mapping');
      requireKeys(raw, {'library', 'exports'}, 'library');
      final uri = library(raw['library']);
      final exports = raw['exports'];
      if (exports is! Map || exports.isEmpty)
        fail('exports must be a nonempty mapping');
      for (final entry in exports.entries) {
        final route = entry.key;
        if (route is! String ||
            !RegExp(r'^[A-Za-z][A-Za-z0-9_.-]{0,63}$').hasMatch(route) ||
            route.startsWith('__dm_'))
          fail('Invalid route: $route');
        if (!routes.add(route)) fail('Duplicate route: $route');
        final spec = entry.value;
        if (spec is! Map) fail('Export $route must be a mapping');
        requireKeys(spec, {
          'class',
          'function',
        }, 'export $route (signatures are inferred)');
        result.add({
          'route': route,
          'library': uri,
          'function': identifier(spec['function'], 'function'),
          if (spec.containsKey('class'))
            'class': identifier(spec['class'], 'class'),
        });
      }
    }
    return result;
  }

  Map<String, String> executables() {
    final entries = pubspec['executables'];
    if (entries is! Map || entries.isEmpty)
      fail('-buildmode exe requires a nonempty executables mapping');
    return {
      for (final entry in entries.entries)
        filename(entry.key, 'executable name'): library(
          'bin/${filename(entry.value ?? entry.key, 'executable script')}.dart',
        ),
    };
  }
}
