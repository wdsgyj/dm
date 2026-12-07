import 'util.dart';

/// The full SDK contract. The minimal bootstrap deliberately uses a subset.
const sdkRuntimeTargets = [
  'macos-arm64',
  'android-arm64',
  'ios-arm64',
  'ios-simulator-arm64',
  'ohos-arm64',
];

const sdkSnapshotPlatforms = ['macos', 'android', 'ios', 'linux'];

const sdkRuntimeModes = ['release', 'profile'];

void requireFullSdkPlatforms(Map<String, dynamic> sdk) {
  final runtimes = sdk['runtimes'] as Map? ?? {};
  final commands = sdk['native_commands'] as Map? ?? {};
  final missing = <String>[];
  for (final target in sdkRuntimeTargets) {
    for (final mode in sdkRuntimeModes) {
      if ((runtimes[target] as Map?)?[mode] == null) {
        missing.add('runtime $target/$mode');
      }
    }
  }
  for (final platform in sdkSnapshotPlatforms) {
    for (final mode in sdkRuntimeModes) {
      final symbol = 'dm_gen_snapshot_${platform}_$mode';
      if (commands[symbol]?['target'] != '$platform-arm64' ||
          commands[symbol]?['runtime_mode'] != mode ||
          commands[symbol]?['cli_symbol'] !=
              'dm_gen_snapshot_cli_${platform}_$mode') {
        missing.add('snapshot backend $platform-arm64/$mode');
      }
    }
  }
  if (missing.isNotEmpty)
    fail('Full SDK is missing required platforms: ${missing.join(', ')}');
}
