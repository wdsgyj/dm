import 'dart:convert';
import 'dart:io' as io;

import 'package:file/local.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/cache.dart';
import 'package:flutter_tools/src/flutter_cache.dart';
import 'package:process/process.dart';

// Inspect the real FM artifact groups without downloading or modifying stamps.
Future<void> main(List<String> arguments) async {
  final root = arguments.single;
  const fs = LocalFileSystem();
  const platform = LocalPlatform();
  Cache.flutterRoot = root;
  final cache = Cache.test(
    rootOverride: fs.directory(root),
    fileSystem: fs,
    platform: platform,
    processManager: const LocalProcessManager(),
  );
  final artifacts = <EngineCachedArtifact>[
    FlutterSdk(cache, platform: platform),
    FontSubsetArtifacts(cache, platform: platform),
    AndroidGenSnapshotArtifacts(cache, platform: platform),
    IOSEngineArtifacts(cache, platform: platform),
    AndroidInternalBuildArtifacts(cache),
  ];
  final report = <String, Object?>{};
  var complete = true;
  for (final artifact in artifacts) {
    final current = await artifact.isUpToDate(fs);
    complete &= current;
    report[artifact.stampName] = <String, Object?>{
      'up_to_date': current,
      'required_binary_directories': artifact.getBinaryDirs(),
      'missing_binary_directories': <String>[
        for (final entry in artifact.getBinaryDirs())
          if (!artifact.location.childDirectory(entry.first).existsSync())
            entry.first,
      ],
      'stamp': cache.getStampFor(artifact.stampName),
      'expected_version': artifact.version,
    };
  }
  io.stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
  io.exitCode = complete ? 0 : 1;
}
