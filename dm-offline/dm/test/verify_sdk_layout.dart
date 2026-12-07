// Prove directory-based SDK lookup, relocation and read-only SDK operation.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';
import 'package:dm/src/dart_symbols.dart';
import 'package:dm/src/sdk_platforms.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('sdk', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final sdk = Directory(args['sdk']).absolute.path;
  final out = Directory(args['out']).absolute.path;
  if (Directory(out).existsSync() || p.isWithin(sdk, out))
    fail('Use a new output directory outside the SDK');
  Directory(out).createSync(recursive: true);
  final hash = hashFile(p.join(sdk, 'bin/dm'));
  final info = readJson(p.join(sdk, 'sdk.json'));
  requireFullSdkPlatforms(info);
  // A package may not silently drop a runtime or an in-process backend.
  for (final omission in ['runtime', 'backend']) {
    final incomplete = jsonDecode(jsonEncode(info)) as Map<String, dynamic>;
    if (omission == 'runtime') {
      (incomplete['runtimes'] as Map).remove('ohos-arm64');
    } else {
      (incomplete['native_commands'] as Map).remove(
        'dm_gen_snapshot_linux_profile',
      );
    }
    var rejected = false;
    try {
      requireFullSdkPlatforms(incomplete);
    } on FormatException {
      rejected = true;
    }
    if (!rejected) fail('Full SDK accepted missing OHOS $omission');
  }
  if (info['layout'] != 'sdk-directory' ||
      info['bootstrap_archives'] != false ||
      Directory(p.join(sdk, 'native')).existsSync())
    fail('Unexpected bootstrap resources in SDK');
  final checks = <Map<String, dynamic>>[];
  final relocated = p.join(out, 'Relocated SDK with spaces');
  final moved = Directory(sdk).renameSync(relocated);
  try {
    final dm = p.join(relocated, 'bin/dm');
    final sandbox = p.join(out, 'readonly-sdk.sb');
    File(sandbox).writeAsStringSync('''(version 1)
(allow default)
(deny network*)
(deny file-read* (subpath ${quote(sdk)}))
(deny file-write* (subpath ${quote(relocated)}))
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)\$"))
''');

    Future<String> run(
      List<String> command, {
      int expected = 0,
      String? contains,
      bool sandboxed = true,
    }) async {
      final actual = sandboxed
          ? ['/usr/bin/sandbox-exec', '-f', sandbox, ...command]
          : command;
      final result = await Process.run(
        actual.first,
        actual.skip(1).toList(),
        workingDirectory: out,
      );
      final output = '${result.stdout}${result.stderr}';
      final passed =
          result.exitCode == expected &&
          (contains == null || output.contains(contains));
      final log = '${checks.length.toString().padLeft(3, '0')}.log';
      File(p.join(out, log)).writeAsStringSync(output);
      checks.add({
        'command': actual,
        'exit_code': result.exitCode,
        'passed': passed,
        'log': log,
      });
      if (!passed) fail('SDK directory check failed: $command\n$output');
      return output;
    }

    final sections = await run(['/usr/bin/xcrun', 'otool', '-l', dm]);
    for (final target in sdkRuntimeTargets) {
      for (final mode in sdkRuntimeModes) {
        await run([
          dm,
          'run',
          'gen_snapshot',
          '--target=$target',
          '--runtime-mode=$mode',
          '--version',
        ], contains: 'Dart');
      }
    }
    if (sections.contains('__dm_resources'))
      fail('SDK dm embeds duplicate build resources');
    final uuid = await run(['/usr/bin/xcrun', 'dwarfdump', '--uuid', dm]);
    final symbolUuid = await run([
      '/usr/bin/xcrun',
      'dwarfdump',
      '--uuid',
      p.join(relocated, 'symbols/dm.dSYM'),
    ]);
    if (uuid.split(' ')[1] != symbolUuid.split(' ')[1])
      fail('dm native symbol UUID mismatch');
    final layout = readJson(p.join(relocated, 'layout.json'));
    const relative = 'symbols/dart/dm-macos-arm64-release.dmsym';
    final file = File(p.join(relocated, relative));
    if (!file.existsSync() || hashFile(file.path) != layout['files'][relative])
      fail('Missing or mismatched dm Dart symbol bundle');
    final bundle = DartSymbolBundle.fromFile(file.path);
    final map = jsonDecode(utf8.decode(bundle.obfuscationBytes!));
    if (map is! List || map.isEmpty) fail('Invalid dm obfuscation map');
    if (bundle.manifest['artifact_sha256'] != hashFile(dm))
      fail('dm symbol bundle does not match executable');
    final dwarf = File(p.join(out, 'dm-lookup.dwarf'))
      ..writeAsBytesSync(bundle.dwarfBytes);
    await run([
      '/usr/bin/xcrun',
      'dwarfdump',
      '--debug-info',
      '--recurse-depth=0',
      dwarf.path,
    ], contains: 'DW_TAG_compile_unit');
    final link = p.join(out, 'dm-via-symlink');
    Link(link).createSync(dm);
    await run([link, '--version'], contains: '3.14.2');
    await run([
      link,
      'dart',
      'language-server',
      '--help',
    ], contains: '--protocol');
    await run([
      link,
      'dartaotruntime',
      p.join(relocated, 'bin/snapshots/mcp_server.dart.snapshot'),
      '--version',
    ], contains: '1.2.2');
    File(p.join(out, 'pubspec.yaml')).writeAsStringSync(
      'name: sdk_directory_check\nenvironment:\n  sdk: ^3.14.0\n',
    );
    await run([
      '/bin/sh',
      p.join(relocated, 'bin/dart'),
      'pub',
      'get',
      '--offline',
    ], contains: 'Got dependencies!');
    final source = p.join(out, 'readonly.dart');
    File(source)
        .writeAsStringSync("void main() { print('SDK_READONLY_RUN_PASS'); }\n");
    await run([link, 'dart', 'run', source], contains: 'SDK_READONLY_RUN_PASS');
    await run([dm, 'dart', 'analyze', source], contains: 'No issues found!');
    await run(
      [
        dm,
        'run',
        'build',
        '-C',
        out,
        '-target',
        'macos-arm64',
        '-o',
        p.join(out, 'program'),
        '-buildmode',
        'exe',
      ],
      expected: 1,
      contains: 'executables',
    );
    final library = File(p.join(out, 'lib/sdk_directory_check.dart'))
      ..parent.createSync();
    library.writeAsStringSync(
      "import 'dart:math';\n/// Adds two values.\nint add(int a, int b) => a + b;\n",
    );
    await run([link, 'dart', 'fix', '--dry-run'], contains: 'unused_import');
    await run([
      link,
      'dart',
      'doc',
      '--output',
      p.join(out, 'docs'),
    ], contains: 'Success!');
    if (!File(p.join(out, 'docs/static-assets/docs.dart.js')).existsSync())
      fail('Relocated SDK lost dartdoc resources');
    await run([
      link,
      'dart',
      'create',
      '--no-pub',
      p.join(out, 'created_project'),
    ], contains: 'Created project');
    // A copied SDK product is intentionally not a self-contained bootstrap.
    final detached = File(dm).copySync(p.join(out, 'detached-dm')).path;
    await Process.run('/bin/chmod', ['755', detached]);
    await run(
      [detached, 'dart', 'pub', '--version'],
      expected: 1,
      contains: 'SDK data not found beside bin/dm',
    );
    for (final entry in (info['runtimes'] as Map).entries) {
      for (final mode in (entry.value as Map).entries) {
        if (hashFile(p.join(relocated, mode.value['archive'])) !=
            mode.value['sha256'])
          fail('Runtime archive changed during read-only operation');
      }
    }
  } finally {
    moved.renameSync(sdk);
  }
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': hash,
    'layout': 'sdk-directory',
    'dm_bytes': File(p.join(sdk, 'bin/dm')).lengthSync(),
    'checks': checks,
    'native_archives_embedded': false,
    'relocated_sdk_read_only': true,
  });
  print('DM_SDK_DIRECTORY_PASS ${checks.length} checks');
}
