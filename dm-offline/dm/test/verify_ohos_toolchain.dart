// Exercise discovery in child processes, including a host with no default SDK.
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

import 'support.dart';

Future<Map<String, dynamic>> verifyOhosToolchain(
  String dm,
  String output,
  String project,
) async {
  Directory(output).createSync(recursive: true);
  final probe = File(p.join(output, 'probe.dart'))
    ..writeAsStringSync("""
import 'dart:io';
import 'package:dm/src/ohos_toolchain.dart';
void main(List<String> args) {
  try { print(findOhosNativeSdk(args.isEmpty ? null : args.single)); }
  on FormatException catch (error) { stderr.writeln(error.message); exitCode = 1; }
}
""");

  String fixture(String name) {
    final root = p.join(output, name);
    for (final file in [
      'llvm/bin/clang',
      'llvm/bin/clang++',
      'llvm/bin/llvm-ar',
      'llvm/bin/llvm-nm',
      'sysroot/usr/lib/aarch64-linux-ohos/libc.so',
    ]) {
      (File(p.join(root, file))..parent.createSync(recursive: true))
          .writeAsStringSync('discovery fixture');
    }
    return root;
  }

  final native = fixture('native'), ndk = fixture('other/native');
  const defaultSdk =
      '/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native';
  final sandbox = File(p.join(output, 'no-default-sdk.sb'))
    ..writeAsStringSync(
      '(version 1)\n(allow default)\n(deny network*)\n(deny file-read* (subpath "$defaultSdk"))\n',
    );
  final checks = <Map<String, dynamic>>[];

  Future<void> check(
    String name,
    Map<String, String> environment,
    String expected, {
    bool missing = false,
    bool hideDefault = true,
    String? explicit,
  }) async {
    final command = [
      if (hideDefault) ...['/usr/bin/sandbox-exec', '-f', sandbox.path],
      dm,
      'dart',
      'run',
      '--packages=${p.join(buildRoot, 'workspace/.dart_tool/package_config.json')}',
      probe.path,
      if (explicit != null) explicit,
    ];
    final result = await Process.run(
      command.first,
      command.skip(1).toList(),
      environment: {
        'OHOS_NATIVE_HOME': '',
        'OHOS_NDK_HOME': '',
        ...environment,
      },
    );
    final text = '${result.stdout}${result.stderr}';
    File(p.join(output, '$name.log')).writeAsStringSync(text);
    final passed =
        result.exitCode == (missing ? 1 : 0) &&
        text.contains(expected) &&
        (!missing ||
            text.contains('DevEco Studio SDK Manager') &&
                text.contains('OHOS_NATIVE_HOME'));
    checks.add({'case': name, 'passed': passed});
    if (!passed) fail('OHOS discovery failed: $name: $text');
  }

  await check('native-environment', {
    'OHOS_NATIVE_HOME': native,
    'OHOS_NDK_HOME': ndk,
  }, native);
  await check('ndk-environment', {'OHOS_NDK_HOME': p.dirname(ndk)}, ndk);
  await check('invalid-native-fallback', {
    'OHOS_NATIVE_HOME': p.join(output, 'missing'),
    'OHOS_NDK_HOME': ndk,
  }, ndk);
  await check(
    'explicit-override',
    {'OHOS_NATIVE_HOME': native},
    ndk,
    explicit: ndk,
  );
  await check(
    'invalid-explicit',
    {'OHOS_NATIVE_HOME': native},
    'OHOS native SDK invalid',
    explicit: p.join(output, 'missing'),
    missing: true,
  );
  await check('no-sdk', {}, 'OHOS native SDK not found', missing: true);
  await check(
    'invalid-environments',
    {
      'OHOS_NATIVE_HOME': p.join(output, 'missing'),
      'OHOS_NDK_HOME': p.join(output, 'also-missing'),
    },
    'OHOS native SDK not found',
    missing: true,
  );
  if (File(p.join(defaultSdk, 'llvm/bin/clang')).existsSync()) {
    await check('default-installation', {}, defaultSdk, hideDefault: false);
    await check(
      'invalid-environments-default-fallback',
      {
        'OHOS_NATIVE_HOME': p.join(output, 'missing'),
        'OHOS_NDK_HOME': p.join(output, 'also-missing'),
      },
      defaultSdk,
      hideDefault: false,
    );
  }
  final missing = await Process.run(
    '/usr/bin/sandbox-exec',
    [
      '-f',
      sandbox.path,
      dm,
      'run',
      'build',
      '-C',
      project,
      '-target',
      'ohos-arm64',
      '-buildmode',
      'c-archive',
      '-o',
      p.join(output, 'missing-sdk-build'),
    ],
    environment: {
      'OHOS_NATIVE_HOME': p.join(output, 'missing'),
      'OHOS_NDK_HOME': '',
    },
  );
  final message = '${missing.stdout}${missing.stderr}';
  File(p.join(output, 'cli-missing-sdk.log')).writeAsStringSync(message);
  final rejected =
      missing.exitCode != 0 &&
      message.contains('OHOS native SDK not found') &&
      message.contains('DevEco Studio SDK Manager') &&
      message.contains('Searched:');
  checks.add({'case': 'cli-missing-sdk', 'passed': rejected});
  if (!rejected) fail('OHOS CLI did not report missing SDK: $message');
  final report = {'complete': true, 'checks': checks};
  saveJson(p.join(output, 'verification.json'), report);
  print('DM_OHOS_TOOLCHAIN_PASS ${checks.length} checks');
  return report;
}
