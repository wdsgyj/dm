import 'dart:io';

/// Locations in the relocatable offline source project, independent of cwd.
class OfflineLayout {
  final Directory root;

  OfflineLayout(String path) : root = Directory(path).absolute;

  factory OfflineLayout.fromScript(Uri script) {
    var directory = File.fromUri(script).parent;
    while (true) {
      if (File.fromUri(directory.uri.resolve('build.sh')).existsSync() &&
          Directory.fromUri(directory.uri.resolve('required')).existsSync() &&
          File.fromUri(directory.uri.resolve('dm/pubspec.yaml')).existsSync()) {
        return OfflineLayout(directory.path);
      }
      final parent = directory.parent;
      if (parent.path == directory.path) {
        throw StateError('Cannot locate the dm offline project from $script');
      }
      directory = parent;
    }
  }

  String get project => root.uri.resolve('dm').toFilePath();

  String get required => root.uri.resolve('required').toFilePath();

  String get workspace => root.uri.resolve('build/workspace').toFilePath();

  String get output => root.uri.resolve('build').toFilePath();
}
