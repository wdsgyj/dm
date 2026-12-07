import 'dart:io';

import 'package:dm_build/layout.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

// Test entry points live directly in test/. Fixtures are copied to the selected
// output directory before Pub or a compiler can create any generated files.
final sourceLayout = OfflineLayout.fromScript(Platform.script);

final projectRoot = sourceLayout.project;

final buildRoot = sourceLayout.output;

Future<String> prepareFixtures(String dm, String output) async {
  final destination = p.join(output, 'fixtures');
  final source = p.join(projectRoot, 'test/fixtures');
  for (final file in Directory(
    source,
  ).listSync(recursive: true, followLinks: false).whereType<File>()) {
    final relative = p.relative(file.path, from: source);
    if (relative
            .split(p.separator)
            .any(
              (part) => [
                '.dart_tool',
                'out',
                'build',
                '__pycache__',
                '.DS_Store',
              ].contains(part),
            ) ||
        p.basename(relative) == 'pubspec.lock')
      continue;
    final target = File(p.join(destination, relative))
      ..parent.createSync(recursive: true);
    file.copySync(target.path);
  }
  for (final name in ['app', 'business', 'ffi']) {
    final result = await Process.run(dm, [
      'dart',
      'pub',
      'get',
      '--offline',
    ], workingDirectory: p.join(destination, name));
    if (result.exitCode != 0)
      fail(
        'Cannot prepare test fixture $name: ${result.stdout}${result.stderr}',
      );
  }
  return destination;
}
