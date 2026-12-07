import 'dart:io';

import 'package:path/path.dart' as p;

import 'util.dart';

/// Resolve a host-owned SDK. An explicit path never falls back to another SDK.
String findOhosNativeSdk([String? explicit]) {
  final candidates = explicit != null
      ? [explicit]
      : [
          for (final name in ['OHOS_NATIVE_HOME', 'OHOS_NDK_HOME'])
            if ((Platform.environment[name] ?? '').trim().isNotEmpty)
              Platform.environment[name]!,
          '/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native',
        ];
  for (final candidate in candidates) {
    for (final suffix in ['', 'native', 'openharmony/native']) {
      final root = p.normalize(p.absolute(p.join(candidate, suffix)));
      if ([
        'llvm/bin/clang',
        'llvm/bin/clang++',
        'llvm/bin/llvm-ar',
        'llvm/bin/llvm-nm',
        'sysroot/usr/lib/aarch64-linux-ohos/libc.so',
      ].every((file) => File(p.join(root, file)).existsSync()))
        return root;
    }
  }
  fail(
    'OHOS native SDK ${explicit == null ? 'not found' : 'invalid: $explicit'}. '
    'Install the Native SDK in DevEco Studio SDK Manager; for a custom installation, '
    'set OHOS_NATIVE_HOME or OHOS_NDK_HOME. Searched: ${candidates.join(', ')}.',
  );
}
