// Assemble only a successfully bootstrapped and independently verified tool.
import 'dart:io';

import 'package:dm_build/layout.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';
import 'package:dm/src/sdk_platforms.dart';
import 'package:dm/src/tool_wrappers.dart';

Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('sdk', mandatory: true)
    ..addOption('bootstrap', mandatory: true)
    ..addOption(
      'product',
      mandatory: true,
      help: 'SDK directory built by tool/sdk_layout.dart.',
    )
    ..addOption('verification', mandatory: true)
    ..addOption(
      'native-root',
      help: 'Root of the native source build whose records match these resources.',
    )
    ..addOption(
      'offline-project',
      help: 'Offline source bundle used to prove this bootstrap.',
    )
    ..addMultiOption(
      'additional-verification',
      help: 'Additional acceptance directory for the same executable (repeatable).',
    )
    ..addMultiOption(
      'app-check',
      help: 'Executed application acceptance directory (repeatable).',
    )
    ..addOption(
      'evidence-out',
      help: 'Verification records outside the SDK; defaults to <out>-evidence.',
    )
    ..addOption('out', mandatory: true);
  final options = parser.parse(args);
  final sourceLayout = OfflineLayout.fromScript(Platform.script);
  final root = sourceLayout.project;
  final nativeRoot = options['native-root'] == null
      ? p.join(sourceLayout.output, 'native')
      : Directory(options['native-root']).absolute.path;
  final sdk = readJson(
    p.join(Directory(options['sdk']).absolute.path, 'sdk.json'),
  );
  final productSdk = readJson(
    p.join(Directory(options['product']).absolute.path, 'sdk.json'),
  );
  requireFullSdkPlatforms(sdk);
  requireFullSdkPlatforms(productSdk);
  if (sdk['dart_revision'] != productSdk['dart_revision'] ||
      sdk['core_sha256'] != productSdk['core_sha256'])
    fail('SDK product/source metadata mismatch');
  for (final target in (sdk['runtimes'] as Map).entries) {
    for (final mode in (target.value as Map).entries) {
      if (productSdk['runtimes'][target.key][mode.key]['sha256'] !=
          mode.value['sha256'])
        fail('SDK product/runtime mismatch');
    }
  }
  final bootstrap = Directory(options['bootstrap']).absolute.path;
  final verification = Directory(options['verification']).absolute.path;
  final out = Directory(options['out']).absolute.path;
  final evidence = Directory(options['evidence-out'] ?? '$out-evidence')
      .absolute
      .path;
  if (p.equals(out, evidence) ||
      p.isWithin(out, evidence) ||
      Directory(evidence).existsSync())
    fail('Use a new evidence directory outside the SDK');
  final product = Directory(options['product']).absolute.path;
  final executable = p.join(product, 'bin/dm');
  final layout = readJson(p.join(product, 'layout.json'));
  final bootstrapExecutable = p.join(bootstrap, 'stages/stage2/dm');
  final bootstrapInfo = readJson(p.join(bootstrap, 'metadata/bootstrap.json'));
  final checks = readJson(p.join(verification, 'verification.json'));
  final executableHash = hashFile(executable);
  if (bootstrapInfo['complete'] != true ||
      checks['complete'] != true ||
      bootstrapInfo['stage2_sha256'] != hashFile(bootstrapExecutable) ||
      layout['bootstrap_dm_sha256'] != bootstrapInfo['stage2_sha256'] ||
      layout['dm_sha256'] != executableHash ||
      layout['layout'] != 'sdk-directory' ||
      checks['dm_sha256'] != executableHash ||
      !(checks['checks'] as List).every((e) => e['passed'] == true))
    fail('Bootstrap/verification does not prove this executable');
  final offlineProject = options['offline-project'] as String?;
  if (offlineProject != null &&
      (hashFile(p.join(offlineProject, 'required/sources.lock.json')) !=
              bootstrapInfo['source_lock_sha256'] ||
          hashFile(p.join(offlineProject, 'required/tools/bootstrap/dm')) !=
              bootstrapInfo['seed_sha256'])) {
    fail(
      'Offline source lock or bootstrap seed does not match the verified bootstrap',
    );
  }
  if (Directory(out).existsSync()) fail('Package output already exists: $out');
  Directory(out).createSync(recursive: true);

  void copy(String source, String relative) {
    final target = File(
      relative.startsWith('evidence/')
          ? p.join(evidence, relative.substring(9))
          : p.join(out, relative),
    );
    target.parent.createSync(recursive: true);
    File(source).copySync(target.path);
  }

  for (final entry in (layout['files'] as Map).entries) {
    final source = p.join(product, entry.key as String);
    if (hashFile(source) != entry.value)
      fail('SDK product changed after layout verification: $source');
    copy(source, entry.key as String);
  }
  // layout.json proves the intermediate product; the final package uses package.json.
  copy(p.join(product, 'layout.json'), 'evidence/product-layout.json');
  final productEvidence = layout['evidence_directory'];
  if (productEvidence is String) {
    final directory = Directory(p.normalize(p.join(product, productEvidence)));
    if (p.equals(directory.path, product) ||
        p.isWithin(product, directory.path))
      fail('Product evidence must be outside the SDK');
    for (final file in directory.listSync(recursive: true).whereType<File>()) {
      copy(
        file.path,
        p.join('evidence', p.relative(file.path, from: directory.path)),
      );
    }
  }
  await Process.run('/bin/chmod', ['755', p.join(out, 'bin/dm')]);
  await writeToolWrappers(p.join(out, 'bin'));
  final upstreamRecords = Directory(p.join(nativeRoot, 'toolchains/upstream'));
  for (final file
      in (upstreamRecords.existsSync()
              ? upstreamRecords.listSync(recursive: true)
              : <FileSystemEntity>[])
          .whereType<File>()) {
    final relative = p.relative(
      file.path,
      from: p.join(nativeRoot, 'toolchains/upstream'),
    );
    if (relative.split(p.separator).length >= 3 &&
        (relative.endsWith('.json') || relative.endsWith('.log'))) {
      copy(file.path, p.join('evidence/upstream', relative));
    }
  }
  final nativeRecords = Directory(p.join(nativeRoot, 'toolchains/inprocess'));
  for (final file
      in (nativeRecords.existsSync()
              ? nativeRecords.listSync(recursive: true)
              : <FileSystemEntity>[])
          .whereType<File>()) {
    if (file.path.endsWith('.json')) {
      copy(
        file.path,
        p.join(
          'evidence/native',
          p.relative(
            file.path,
            from: p.join(nativeRoot, 'toolchains/inprocess'),
          ),
        ),
      );
    }
  }
  copy(p.join(bootstrap, 'metadata/bootstrap.json'), 'evidence/bootstrap.json');
  if (offlineProject != null) {
    for (final name in [
      'required/offline.json',
      'required/sources.lock.json',
      'required/host-tools.json',
      'dm/README.md',
    ]) {
      copy(p.join(offlineProject, name), 'evidence/offline/$name');
    }
  }
  for (final name in [
    'source-build.json',
    'ohos-source-build.json',
    'core-rebuild.json',
    'host-tools.actual.json',
  ]) {
    final file = File(p.join(bootstrap, 'metadata', name));
    if (file.existsSync()) copy(file.path, 'evidence/$name');
  }
  final bootstrapLogs = Directory(p.join(bootstrap, 'logs/bootstrap'));
  for (final file
      in (bootstrapLogs.existsSync()
              ? bootstrapLogs.listSync()
              : <FileSystemEntity>[])
          .whereType<File>()) {
    copy(file.path, p.join('evidence/bootstrap', p.basename(file.path)));
  }
  for (final file in Directory(
    verification,
  ).listSync(recursive: true).whereType<File>()) {
    final relative = p.relative(file.path, from: verification);
    if (p.basename(relative).endsWith('.log') ||
        p.basename(relative).endsWith('.json') ||
        p.basename(relative).endsWith('.dwarf') ||
        relative.endsWith('.dmsym') ||
        relative.endsWith('.txt')) {
      copy(file.path, p.join('evidence/acceptance', relative));
    }
  }
  final additionalEvidence = <String>[];
  for (final path in (options['additional-verification'] as List<String>)) {
    final directory = Directory(path).absolute.path;
    final info = readJson(p.join(directory, 'verification.json'));
    if (info['complete'] != true ||
        info['dm_sha256'] != executableHash ||
        !(info['checks'] as List).every((e) => e['passed'] == true)) {
      fail('Additional acceptance does not prove this executable: $directory');
    }
    final label = p.basename(directory);
    if (label == 'acceptance' || additionalEvidence.contains(label))
      fail('Duplicate acceptance label: $label');
    additionalEvidence.add(label);
    for (final file in Directory(
      directory,
    ).listSync(recursive: true).whereType<File>()) {
      final relative = p.relative(file.path, from: directory);
      if (relative.endsWith('.log') ||
          relative.endsWith('.json') ||
          relative.endsWith('.dwarf') ||
          relative.endsWith('.dmsym') ||
          relative.endsWith('.txt')) {
        copy(file.path, p.join('evidence', label, relative));
      }
    }
  }
  final appEvidence = <Map<String, dynamic>>[];
  for (final path in (options['app-check'] as List<String>)) {
    final directory = Directory(path).absolute.path;
    final info = readJson(p.join(directory, 'app-check.json'));
    if (info['executed'] != true ||
        info['passed'] != true ||
        info['dm_sha256'] != executableHash) {
      fail('App acceptance does not prove this executable: $directory');
    }
    final mode = info['runtime_mode'] ?? 'release';
    final label = '${info['target']}-$mode';
    appEvidence.add({
      'target': info['target'],
      'runtime_mode': mode,
      'passed': true,
    });
    for (final file in Directory(
      directory,
    ).listSync(recursive: true).whereType<File>()) {
      final relative = p.relative(file.path, from: directory);
      if (relative.endsWith('.log') ||
          relative.endsWith('.json') ||
          relative.endsWith('.txt')) {
        copy(file.path, p.join('evidence/apps', label, relative));
      }
    }
  }
  final sources = <String, String>{};
  for (final directory in [
    'bin',
    'lib',
    'native',
    'tool',
    'test',
    'packages',
  ]) {
    for (final file in Directory(
      p.join(root, directory),
    ).listSync(recursive: true, followLinks: false).whereType<File>()) {
      final relative = p.relative(file.path, from: root);
      if (relative.contains('/out/') ||
          relative.contains('/build/') ||
          relative.endsWith('/pubspec.lock') ||
          relative.contains('/.dart_tool/') ||
          relative.contains('/__pycache__/') ||
          p.basename(relative) == '.DS_Store')
        continue;
      sources[relative] = hashFile(file.path);
    }
  }
  copy(
    p.join(sourceLayout.required, 'metadata/upstream.json'),
    'evidence/source-lock.json',
  );
  final files = <String, String>{};
  for (final file in Directory(
    out,
  ).listSync(recursive: true).whereType<File>()) {
    files[p.relative(file.path, from: out)] = hashFile(file.path);
  }
  saveJson(p.join(out, 'package.json'), {
    'schema': 3,
    'layout': 'sdk-directory',
    'bootstrap_dm_sha256': bootstrapInfo['stage2_sha256'],
    'dm_sha256': executableHash,
    'dart_revision': bootstrapInfo['dart_revision'],
    'runtime_build_id': bootstrapInfo['runtime_build_id'],
    'sources': sources,
    'files': files,
    'app_checks': appEvidence,
    'evidence_directory': p.relative(evidence, from: out),
    'additional_verifications': additionalEvidence
        .map(
          (label) => p.join(
            p.relative(evidence, from: out),
            label,
            'verification.json',
          ),
        )
        .toList(),
    'limitations': [
      'macOS arm64 build host; Xcode/NDK and pre-resolved Dart packages required',
      'iOS physical-device execution/signing is pending; physical device currently offline',
      'Native Assets hooks and loading a different AOT program are unsupported',
    ],
  });
  final evidenceFiles = <String, String>{};
  for (final file in Directory(
    evidence,
  ).listSync(recursive: true).whereType<File>()) {
    evidenceFiles[p.relative(file.path, from: evidence)] = hashFile(file.path);
  }
  saveJson(p.join(evidence, 'evidence.json'), {
    'dm_sha256': executableHash,
    'files': evidenceFiles,
  });
  print('DM_PACKAGE_PASS $out');
}
