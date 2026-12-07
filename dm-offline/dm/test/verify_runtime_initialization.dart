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
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final out = Directory(args['out']).absolute.path;
  Directory(out).createSync(recursive: true);
  final resources = Resources.directory(
    Directory(args['resources']).absolute.path,
  );
  final source = File(p.join(out, 'main.dart'));
  File(p.join(projectRoot, 'test/fixtures/runtime_initialization.dart'))
      .copySync(source.path);
  final binaries = <Map<String, String>>[];
  try {
    for (final mode in RuntimeMode.values) {
      for (final custom in [false, true]) {
        final folder = p.join(
          out,
          '${mode.name}-${custom ? 'embedded' : 'standalone'}',
        );
        final result = await build(
          BuildRequest(
            inputFile: source.path,
            outputDirectory: folder,
            outputName: 'init-test',
            runtimeMode: mode,
            obfuscate: false,
            retainAnalysis: false,
          ),
          behavior: MainBehavior(),
          emitter: custom
              ? ExecutableEmitter(
                  hostSource: p.join(
                    projectRoot,
                    'native/test/initialization_host.c',
                  ),
                )
              : ExecutableEmitter(),
          resources: resources,
        );
        binaries.add({
          'mode': mode.name,
          'host': custom ? 'embedded' : 'standalone',
          'path': result.artifacts.single.path,
        });
        // Native symbol/debug diagnostics are not needed by these behavior tests.
        for (final file in Directory(folder).listSync()) {
          if (file is Directory && file.path.endsWith('.dSYM'))
            file.deleteSync(recursive: true);
        }
        final symbols = Directory(p.join(folder, 'symbols'));
        if (symbols.existsSync()) symbols.deleteSync(recursive: true);
      }
    }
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
    await build(
      BuildRequest(
        projectDirectory: business,
        outputDirectory: p.join(out, 'business'),
        buildMode: BuildMode.cArchive,
        retainAnalysis: false,
      ),
      behavior: ExportBehavior(),
      emitter: ArchiveEmitter(),
      resources: resources,
    );
    final symbols = Directory(p.join(out, 'business/symbols'));
    if (symbols.existsSync()) symbols.deleteSync(recursive: true);
    saveJson(p.join(out, 'binaries.json'), binaries);
    final result = await Process.run('python3', [
      '-B',
      p.join(projectRoot, 'test/verify_runtime_initialization.py'),
      '--resources',
      resources.root,
      '--out',
      out,
    ]);
    stdout.write(result.stdout);
    stderr.write(result.stderr);
    if (result.exitCode != 0) fail('Runtime initialization regression failed');
  } finally {
    resources.close();
  }
}
