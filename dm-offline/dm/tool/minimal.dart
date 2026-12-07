// Build the macOS-only bootstrap seed using an existing genuinely linked dm.
import 'dart:io';

import 'package:dm_build/layout.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/resources.dart';
import 'package:dm/src/util.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption(
              'sdk',
              help: 'Bootstrap link inputs when dm is an SDK product.',
            )
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final out = p.normalize(Directory(args['out']).absolute.path);
  if (Directory(out).existsSync()) fail('Output already exists: $out');
  Directory(out).createSync(recursive: true);
  final seed = File(args['dm']).absolute.path;
  final source = Resources.open(development: args['sdk'], executablePath: seed);
  try {
    if (source.sdkLayout)
      fail(
        'Creating a bootstrap seed requires bootstrap link inputs; pass --sdk <bootstrap resource directory>.',
      );
    final sdk = readJson(source.path('sdk.json'));
    sdk['runtimes'] = {
      'macos-arm64': {'release': sdk['runtimes']['macos-arm64']['release']},
    };
    sdk['native_commands'] = {
      'dm_gen_snapshot_macos_release':
          sdk['native_commands']['dm_gen_snapshot_macos_release'],
    };
    sdk['profile'] = 'bootstrap-macos-arm64';
    final minimal = Resources(p.join(out, 'resources'));
    Directory(minimal.root).createSync();
    final allowed = <String>{
      'standalone.c',
      'include/internal/dm_session.h',
      'include/dm_api.h',
      'dart-sdk/version',
      'platform/vm_platform_product.dill',
      sdk['runtimes']['macos-arm64']['release']['archive'],
      sdk['native_commands']['dm_gen_snapshot_macos_release']['archive'],
    };
    for (final file in Directory(
      source.root,
    ).listSync(recursive: true).whereType<File>()) {
      final relative = p.relative(file.path, from: source.root);
      if (!allowed.contains(relative) &&
          !relative.startsWith('licenses/') &&
          !relative.startsWith('include/') &&
          !(relative.startsWith('dart-sdk/lib/') &&
              !relative.endsWith('.dill')))
        continue;
      final destination = File(minimal.path(relative))
        ..parent.createSync(recursive: true);
      file.copySync(destination.path);
    }
    saveJson(minimal.path('sdk.json'), sdk);
    final bootstrap = p.join(out, 'project');
    Directory(p.join(bootstrap, 'bin')).createSync(recursive: true);
    File(p.join(bootstrap, 'bin/dm.dart')).writeAsStringSync(
      "import 'package:dm/src/minimal.dart' as bootstrap;\nFuture<void> main(List<String> args) => bootstrap.main(args);\n",
    );
    saveJson(p.join(bootstrap, 'pubspec.yaml'), {
      'name': 'dm_bootstrap',
      'environment': {'sdk': '^3.14.0'},
      'executables': {'dm': 'dm'},
    });
    final config = File(
      p.join(
        OfflineLayout.fromScript(Platform.script).workspace,
        '.dart_tool/package_config.json',
      ),
    );
    final packages = readJson(config.path);
    for (final package in packages['packages'] as List) {
      package['rootUri'] = config.uri.resolve(package['rootUri']).toString();
    }
    packages['packages'].add({
      'name': 'dm_bootstrap',
      'rootUri': Directory(bootstrap).uri.toString(),
      'packageUri': 'lib/',
      'languageVersion': '3.14',
    });

    saveJson(p.join(bootstrap, 'package_config.json'), packages);
    final runner = Runner(p.join(out, 'logs'));
    await runner.run([
      seed,
      'run',
      'build',
      '-C',
      bootstrap,
      '-target',
      'macos-arm64',
      '-o',
      p.join(out, 'bin'),
      '-buildmode',
      'exe',
      '-bundle-sdk',
      '-sdk',
      minimal.root,
    ], 'build.log');
    final binary = p.join(out, 'bin/dm');
    await runner.run([binary, '--version'], 'version.log');
    saveJson(p.join(out, 'minimal.json'), {
      'schema': 1,
      'profile': 'bootstrap-macos-arm64',
      'sha256': hashFile(binary),
      'bytes': File(binary).lengthSync(),
      'native_modules': sdk['native_commands'],
      'commands': runner.commands,
    });
    print('DM_MINIMAL_PASS $binary');
  } finally {
    source.close();
  }
}
