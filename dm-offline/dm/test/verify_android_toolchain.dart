// Exercise Android discovery and missing-tool diagnostics in child processes.
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).absolute.path;
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new output under build/');
  Directory(out).createSync(recursive: true);
  const llvm = 'toolchains/llvm/prebuilt/darwin-x86_64/bin';

  String fixture(String name, String revision, {bool complete = true}) {
    final root = p.join(out, name);
    (File(p.join(root, 'source.properties'))
          ..parent.createSync(recursive: true))
        .writeAsStringSync('Pkg.Revision = $revision\n');
    for (final name in [
      'clang',
      'clang++',
      'llvm-ar',
      'llvm-nm',
      'llvm-strip',
      if (complete) 'llvm-objcopy',
    ]) {
      (File(
        p.join(root, llvm, name),
      )..parent.createSync(recursive: true)).writeAsStringSync('fixture');
    }
    return root;
  }

  final first = fixture('first', '29.0.0'),
      second = fixture('second', '30.0.0');
  final sdk = p.join(out, 'sdk');
  fixture('sdk/ndk/9.0.0', '9.0.0');
  fixture('sdk/ndk/29.0.0', '29.0.0');
  final latest = fixture('sdk/ndk/30.0.0', '30.0.0');
  fixture('sdk/ndk/99.0.0', '99.0.0', complete: false);
  final home = p.join(out, 'home');
  final defaultNdk = fixture('home/Library/Android/sdk/ndk/29.0.0', '29.0.0');
  final probe = File(p.join(out, 'probe.dart'))
    ..writeAsStringSync('''
import 'dart:io';
import 'package:dm/src/android_toolchain.dart';
void main() {
  try { print(findAndroidNdk()); }
  on FormatException catch (error) { stderr.writeln(error.message); exitCode = 1; }
}
''');
  final checks = <Map<String, dynamic>>[];

  Future<void> check(
    String name,
    Map<String, String> environment,
    String expected, {
    bool missing = false,
    List<String>? command,
  }) async {
    final result = await Process.run(
      dm,
      command ??
          [
            'dart',
            'run',
            '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}',
            probe.path,
          ],
      environment: {
        'ANDROID_NDK_HOME': '',
        'ANDROID_NDK_ROOT': '',
        'ANDROID_HOME': '',
        'ANDROID_SDK_ROOT': '',
        'HOME': p.join(out, 'empty-home'),
        ...environment,
      },
    );
    final text = '${result.stdout}${result.stderr}';
    File(p.join(out, '$name.log')).writeAsStringSync(text);
    final passed =
        (missing ? result.exitCode != 0 : result.exitCode == 0) &&
        text.contains(expected) &&
        (!missing ||
            (text.contains('SDK Manager') &&
                text.contains('Searched:') &&
                text.contains('ANDROID_NDK_HOME')));
    checks.add({'case': name, 'passed': passed});
    if (!passed) fail('Android discovery failed: $name: $text');
  }

  await check('ndk-home', {
    'ANDROID_NDK_HOME': first,
    'ANDROID_NDK_ROOT': second,
  }, first);
  await check('ndk-root-fallback', {
    'ANDROID_NDK_HOME': '/missing',
    'ANDROID_NDK_ROOT': second,
  }, second);
  await check('sdk-home', {'ANDROID_HOME': sdk}, latest);
  await check('sdk-root-fallback', {
    'ANDROID_HOME': '/missing',
    'ANDROID_SDK_ROOT': sdk,
  }, latest);
  await check('incomplete-ndk-fallback', {
    'ANDROID_NDK_HOME': p.join(sdk, 'ndk/99.0.0'),
    'ANDROID_HOME': sdk,
  }, latest);
  await check('default-installation', {'HOME': home}, defaultNdk);
  await check('invalid-environments-default-fallback', {
    'HOME': home,
    'ANDROID_HOME': '/missing',
    'ANDROID_SDK_ROOT': '/missing',
    'ANDROID_NDK_HOME': '/missing',
    'ANDROID_NDK_ROOT': '/missing',
  }, defaultNdk);
  await check('no-sdk', {}, 'Android NDK not found', missing: true);
  final project = p.join(out, 'project');
  Directory(p.join(project, '.dart_tool')).createSync(recursive: true);
  saveJson(p.join(project, 'pubspec.yaml'), {
    'name': 'toolchain_check',
    'environment': {'sdk': '^3.14.0'},
    'executables': {'app': 'app'},
  });
  (File(
    p.join(project, 'bin/app.dart'),
  )..parent.createSync(recursive: true)).writeAsStringSync('void main() {}');
  saveJson(p.join(project, '.dart_tool/package_config.json'), {
    'configVersion': 2,
    'packages': [
      {
        'name': 'toolchain_check',
        'rootUri': '../',
        'packageUri': 'lib/',
        'languageVersion': '3.14',
      },
    ],
  });
  await check(
    'cli-missing-sdk',
    {},
    'Android NDK not found',
    missing: true,
    command: [
      'run',
      'build',
      '-C',
      project,
      '-target',
      'android-arm64',
      '-o',
      p.join(out, 'missing-build'),
    ],
  );
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'checks': checks,
  });
  print('DM_ANDROID_TOOLCHAIN_PASS ${checks.length} checks');
}
