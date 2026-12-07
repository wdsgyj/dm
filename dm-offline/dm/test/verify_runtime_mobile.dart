// Build mobile probes against a selected candidate, never against the old dist.
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/build.dart';
import 'package:dm/src/util.dart';

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('resources', mandatory: true)
            ..addOption('out', mandatory: true)
            ..addOption('android-device', mandatory: true)
            ..addOption('ios-simulator', mandatory: true))
          .parse(arguments);
  final out = Directory(args['out']).absolute.path;
  Directory(out).createSync(recursive: true);
  final resources = Resources.directory(
    Directory(args['resources']).absolute.path,
  );
  try {
    final source = File(p.join(out, 'main.dart'));
    File(p.join(projectRoot, 'test/fixtures/runtime_initialization.dart'))
        .copySync(source.path);
    final business = p.join(out, 'business-project');
    final fixture = p.join(projectRoot, 'test/fixtures/business');
    for (final file in Directory(
      fixture,
    ).listSync(recursive: true).whereType<File>()) {
      final target = File(
        p.join(business, p.relative(file.path, from: fixture)),
      );
      target.parent.createSync(recursive: true);
      file.copySync(target.path);
    }
    saveJson(p.join(business, 'package_config.json'), {
      'configVersion': 2,
      'packages': [
        {
          'name': 'business',
          'rootUri': './',
          'packageUri': 'lib/',
          'languageVersion': '3.14',
        },
      ],
    });
    final builds = <Map<String, String>>[];
    for (final target in ['android-arm64', 'ios-simulator-arm64']) {
      for (final mode in RuntimeMode.values) {
        final folder = p.join(out, target, mode.name);
        final main = (await build(
          BuildRequest(
            inputFile: source.path,
            target: target,
            buildMode: BuildMode.cArchive,
            runtimeMode: mode,
            outputName: 'init',
            outputDirectory: p.join(folder, 'main'),
            obfuscate: false,
            retainAnalysis: false,
          ),
          behavior: MainBehavior(),
          emitter: ArchiveEmitter(),
          resources: resources,
        )).artifacts.single.path;
        final library = (await build(
          BuildRequest(
            projectDirectory: business,
            target: target,
            buildMode: BuildMode.cArchive,
            runtimeMode: mode,
            outputDirectory: p.join(folder, 'business'),
            obfuscate: false,
            retainAnalysis: false,
          ),
          behavior: ExportBehavior(),
          emitter: ArchiveEmitter(),
          resources: resources,
        )).artifacts.single.path;
        builds.add({
          'target': target,
          'mode': mode.name,
          'main': main,
          'business': library,
        });
      }
    }
    saveJson(p.join(out, 'builds.json'), builds);
    final result = await Process.run('python3', [
      '-B',
      p.join(projectRoot, 'test/verify_runtime_mobile.py'),
      '--resources',
      resources.root,
      '--out',
      out,
      '--android-device',
      args['android-device'],
      '--ios-simulator',
      args['ios-simulator'],
    ]);
    stdout.write(result.stdout);
    stderr.write(result.stderr);
    if (result.exitCode != 0) fail('Mobile runtime regression failed');
  } finally {
    resources.close();
  }
}
