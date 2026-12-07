import 'dart:io';

import 'package:path/path.dart' as p;

import 'util.dart';

const androidLlvmDirectory = 'toolchains/llvm/prebuilt/darwin-x86_64/bin';

/// Discover a complete host-owned NDK. Invalid or empty environment values
/// fall through to the other configured and default installation directories.
String findAndroidNdk() {
  final candidates = <String>[
    for (final name in ['ANDROID_NDK_HOME', 'ANDROID_NDK_ROOT'])
      if ((Platform.environment[name] ?? '').trim().isNotEmpty)
        Platform.environment[name]!,
  ];
  final sdkRoots = <String>{
    for (final name in ['ANDROID_HOME', 'ANDROID_SDK_ROOT'])
      if ((Platform.environment[name] ?? '').trim().isNotEmpty)
        Platform.environment[name]!,
    if ((Platform.environment['HOME'] ?? '').isNotEmpty)
      p.join(Platform.environment['HOME']!, 'Library/Android/sdk'),
  };
  final searched = <String>[...candidates];

  List<int> revision(String path) {
    final file = File(p.join(path, 'source.properties'));
    if (!file.existsSync()) return const [];
    final value = RegExp(
      r'^Pkg\.Revision\s*=\s*([\d.]+)',
      multiLine: true,
    ).firstMatch(file.readAsStringSync())?.group(1);
    return value?.split('.').map(int.parse).toList() ?? const [];
  }

  int compare(String a, String b) {
    final left = revision(a), right = revision(b);
    for (var i = 0; i < left.length || i < right.length; i++) {
      final order = (i < right.length ? right[i] : 0).compareTo(
        i < left.length ? left[i] : 0,
      );
      if (order != 0) return order;
    }
    return b.compareTo(a);
  }

  for (final sdk in sdkRoots) {
    final directory = Directory(p.join(sdk, 'ndk'));
    searched.add(directory.path);
    if (directory.existsSync()) {
      final installed =
          directory
              .listSync()
              .whereType<Directory>()
              .map((dir) => dir.path)
              .toList()
            ..sort(compare);
      candidates.addAll(installed);
    }
  }
  for (final candidate in candidates) {
    final root = p.normalize(p.absolute(candidate));
    if ([
      'source.properties',
      for (final tool in [
        'clang',
        'clang++',
        'llvm-ar',
        'llvm-nm',
        'llvm-strip',
        'llvm-objcopy',
      ])
        '$androidLlvmDirectory/$tool',
    ].every((file) => File(p.join(root, file)).existsSync()))
      return root;
  }
  fail(
    'Android NDK not found. Install NDK (Side by side) in Android Studio SDK Manager → SDK Tools. '
    'For a custom installation, set ANDROID_NDK_HOME/ANDROID_NDK_ROOT or ANDROID_HOME/ANDROID_SDK_ROOT. '
    'Searched: ${searched.join(', ')}.',
  );
}
