// Export this self-contained maintenance project, excluding every build output.
import 'dart:io';

import 'package:dm_build/layout.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

Future<void> main(List<String> arguments) async {
  final args = (ArgParser()..addOption('out', mandatory: true)).parse(
    arguments,
  );
  final layout = OfflineLayout.fromScript(Platform.script);
  final project = layout.root.path;
  final out = p.normalize(Directory(args['out']).absolute.path);
  if (Directory(out).existsSync() ||
      p.equals(out, project) ||
      p.isWithin(out, project))
    fail('Use a new output directory');
  final old = readJson(p.join(project, 'required/offline.json'));
  const editable = ['dm', 'required/patches', 'required/metadata'];

  bool generated(String relative) =>
      relative
          .split(p.separator)
          .any(
            (part) =>
                [
                  'out',
                  'build',
                  '.work',
                  '__pycache__',
                  '.DS_Store',
                  '.dart_tool',
                ].contains(part) ||
                part.startsWith('._'),
          ) ||
      (relative.startsWith('dm/test/') &&
          (relative.contains('/.dart_tool/') ||
              p.basename(relative) == 'pubspec.lock'));

  final selected = <String>{};
  for (final entry in (old['files'] as Map).entries) {
    final relative = entry.key as String;
    if (generated(relative)) continue;
    final file = File(p.join(project, relative));
    final isEditable =
        relative == 'build.sh' ||
        editable.any((folder) => relative.startsWith('$folder/'));
    if (isEditable && !file.existsSync()) continue;
    if (!isEditable && hashFile(file.path) != entry.value)
      fail('Locked input changed: $relative');
    selected.add(relative);
  }
  for (final folder in editable) {
    for (final file in Directory(
      p.join(project, folder),
    ).listSync(recursive: true, followLinks: false).whereType<File>()) {
      final relative = p.relative(file.path, from: project);
      if (!generated(relative)) selected.add(relative);
    }
  }
  Directory(out).createSync(recursive: true);
  final files = <String, String>{};
  for (final relative in selected.toList()..sort()) {
    final target = File(p.join(out, relative))
      ..parent.createSync(recursive: true);
    File(p.join(project, relative)).copySync(target.path);
    files[relative] = hashFile(target.path);
  }
  for (final relative in [
    'build.sh',
    'required/tools/bootstrap/dm',
    'required/tools/gn',
  ]) {
    final result = await Process.run('/bin/chmod', [
      '755',
      p.join(out, relative),
    ]);
    if (result.exitCode != 0)
      fail('Cannot set executable permission: $relative');
  }
  saveJson(p.join(out, 'required/offline.json'), {...old, 'files': files});
  print('DM_OFFLINE_PROJECT_PASS $out');
}
