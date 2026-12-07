// Build platform applications solely for SDK acceptance; no product wrappers.
import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/compiler.dart';
import 'package:dm/src/util.dart';

import 'support.dart';

Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('dm', mandatory: true)
    ..addOption('out', mandatory: true)
    ..addOption(
      'target',
      mandatory: true,
      allowed: ['android-arm64', 'ios-simulator-arm64'],
    )
    ..addOption(
      'runtime-mode',
      defaultsTo: 'release',
      allowed: ['release', 'profile'],
    )
    ..addOption('ios-simulator')
    ..addOption('android-device');
  final options = parser.parse(args);
  final root = Directory.fromUri(Platform.script.resolve('../')).path;
  final out = Directory(options['out']).absolute.path;
  if (Directory(out).existsSync())
    fail('App check output already exists: $out');
  Directory(out).createSync(recursive: true);
  final dm = File(options['dm']).absolute.path;
  final fixtures = await prepareFixtures(dm, out);
  final runner = Runner(p.join(out, 'logs'));
  final target = options['target'] as String;
  final mode = options['runtime-mode'] as String;
  final android = target == 'android-arm64';
  final native = p.join(root, 'native/test');
  final library = p.join(out, 'library');
  await runner.run([
    dm,
    'run',
    'build',
    '-buildmode',
    'c-archive',
    '-C',
    p.join(fixtures, 'business'),
    '-target',
    target,
    '-mode',
    mode,
    '-o',
    library,
  ], 'compile.log');
  final manifest = readJson(p.join(library, 'business.manifest.json'));
  String cc, cxx;
  List<String> flags;
  String? androidSdk;
  if (android) {
    androidSdk =
        Platform.environment['ANDROID_HOME'] ??
        Platform.environment['ANDROID_SDK_ROOT'] ??
        p.join(Platform.environment['HOME']!, 'Library/Android/sdk');
    final ndk =
        Platform.environment['ANDROID_NDK_HOME'] ??
        Platform.environment['ANDROID_NDK_ROOT'] ??
        p.join(androidSdk, 'ndk/29.0.14206865');
    cc = p.join(ndk, 'toolchains/llvm/prebuilt/darwin-x86_64/bin/clang');
    cxx = '$cc++';
    flags = ['--target=${targets[target]!.$2}', '-fPIC'];
  } else {
    cc = (await runner.run([
      '/usr/bin/xcrun',
      '--sdk',
      'iphonesimulator',
      '--find',
      'clang',
    ], 'clang.log')).trim();
    cxx = '$cc++';
    flags = [
      '-target',
      targets[target]!.$2,
      '-isysroot',
      (await runner.run([
        '/usr/bin/xcrun',
        '--sdk',
        'iphonesimulator',
        '--show-sdk-path',
      ], 'sysroot.log')).trim(),
    ];
  }
  final checks = p.join(out, 'checks.o');
  await runner.run([
    cc,
    ...flags,
    '-std=c11',
    '-Wall',
    '-Wextra',
    '-Werror',
    '-Dmain=dm_checks_main',
    '-I$library',
    '-c',
    p.join(root, 'native/test/checks.c'),
    '-o',
    checks,
  ], 'checks-compile.log');
  final host = p.join(out, 'host.o');
  await runner.run([
    cc,
    ...flags,
    '-Wall',
    '-Wextra',
    '-Werror',
    if (!android) ...['-fobjc-arc', '-Wno-deprecated-declarations'],
    '-c',
    p.join(native, android ? 'android_app.c' : 'ios_app.m'),
    '-o',
    host,
  ], 'host-compile.log');
  const appId = 'org.dartmobile.checks';
  String artifact;
  bool executed = false;
  if (!android) {
    final app = Directory(p.join(out, 'DmChecks.app'))..createSync();
    final executable = p.join(app.path, 'DmChecks');
    await runner.run([
      cxx,
      ...flags,
      host,
      checks,
      p.join(library, 'libbusiness.a'),
      ...(manifest['system_link_flags'] as List).cast<String>(),
      '-framework',
      'UIKit',
      '-o',
      executable,
    ], 'link.log');
    File(p.join(app.path, 'Info.plist'))
        .writeAsStringSync('''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$appId</string>
<key>CFBundleExecutable</key><string>DmChecks</string>
<key>CFBundleName</key><string>DmChecks</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>15.0</string>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict>
<key>UIApplicationSupportsMultipleScenes</key><false/>
<key>UISceneConfigurations</key><dict>
<key>UIWindowSceneSessionRoleApplication</key><array><dict>
<key>UISceneConfigurationName</key><string>Default</string>
<key>UISceneDelegateClassName</key><string>DmChecksSceneDelegate</string>
</dict></array></dict></dict>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
</dict></plist>
''');
    await runner.run([
      '/usr/bin/codesign',
      '--force',
      '--sign',
      '-',
      app.path,
    ], 'sign.log');
    artifact = app.path;
    final simulator = options['ios-simulator'] as String?;
    if (simulator != null) {
      await runner.run([
        '/usr/bin/xcrun',
        'simctl',
        'install',
        simulator,
        app.path,
      ], 'install.log');
      final data = (await runner.run([
        '/usr/bin/xcrun',
        'simctl',
        'get_app_container',
        simulator,
        appId,
        'data',
      ], 'container.log')).trim();
      final result = File(p.join(data, 'Documents/result.txt'));
      if (result.existsSync()) result.deleteSync();
      await runner.run([
        '/usr/bin/xcrun',
        'simctl',
        'launch',
        '--terminate-running-process',
        simulator,
        appId,
      ], 'launch.log');
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (!result.existsSync() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      if (!result.existsSync() ||
          result.readAsStringSync().trim() != 'DM_APP_CHECKS=0')
        fail('iOS App sandbox C checks failed or timed out: $data');
      result.copySync(p.join(out, 'result.txt'));
      File(p.join(data, 'Documents/checks.log'))
          .copySync(p.join(out, 'checks.log'));
      executed = true;
    }
  } else {
    final sdk = androidSdk!;
    final buildTools =
        Directory(p.join(sdk, 'build-tools'))
            .listSync()
            .whereType<Directory>()
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    final build = buildTools.last.path;
    final staging = Directory(p.join(out, 'apk/lib/arm64-v8a'))
      ..createSync(recursive: true);
    final shared = p.join(staging.path, 'libdmchecks.so');
    await runner.run([
      cxx,
      ...flags,
      '-shared',
      host,
      checks,
      p.join(library, 'libbusiness.a'),
      ...(manifest['system_link_flags'] as List).cast<String>(),
      '-landroid',
      '-Wl,--exclude-libs,ALL',
      '-o',
      shared,
    ], 'link.log');
    final unsigned = p.join(out, 'unsigned.apk');
    await runner.run([
      p.join(build, 'aapt2'),
      'link',
      '-I',
      p.join(sdk, 'platforms/android-36/android.jar'),
      '--manifest',
      p.join(native, 'AndroidManifest.xml'),
      '--min-sdk-version',
      '24',
      '--target-sdk-version',
      '36',
      '--version-code',
      '1',
      '--version-name',
      '1.0',
      '-o',
      unsigned,
    ], 'resources.log');
    await runner.run(
      ['/usr/bin/zip', '-q', unsigned, 'lib/arm64-v8a/libdmchecks.so'],
      'zip.log',
      cwd: p.join(out, 'apk'),
    );
    final aligned = p.join(out, 'aligned.apk');
    await runner.run([
      p.join(build, 'zipalign'),
      '-P',
      '16',
      '4',
      unsigned,
      aligned,
    ], 'align.log');
    final java =
        Platform.environment['JAVA_HOME'] ??
        '/Applications/Android Studio.app/Contents/jbr/Contents/Home';
    final key = p.join(out, 'test.keystore');
    await runner.run([
      p.join(java, 'bin/keytool'),
      '-genkeypair',
      '-keystore',
      key,
      '-storepass',
      'android',
      '-keypass',
      'android',
      '-alias',
      'dmtest',
      '-keyalg',
      'RSA',
      '-validity',
      '3650',
      '-dname',
      'CN=Dart Mobile Acceptance',
    ], 'key.log');
    artifact = p.join(out, 'dm-checks.apk');
    // apksigner is a Java launcher; invoke its JAR using a fixed JRE path.
    await runner.run([
      p.join(java, 'bin/java'),
      '-jar',
      p.join(build, 'lib/apksigner.jar'),
      'sign',
      '--ks',
      key,
      '--ks-pass',
      'pass:android',
      '--key-pass',
      'pass:android',
      '--out',
      artifact,
      aligned,
    ], 'sign.log');
    await runner.run([
      p.join(java, 'bin/java'),
      '-jar',
      p.join(build, 'lib/apksigner.jar'),
      'verify',
      artifact,
    ], 'verify-signature.log');
    final device = options['android-device'] as String?;
    if (device != null) {
      final adb = [p.join(sdk, 'platform-tools/adb'), '-s', device];
      final installed = await runner.run([
        ...adb,
        'shell',
        'pm',
        'list',
        'packages',
        appId,
      ], 'installed.log');
      if (installed
          .split('\n')
          .any((line) => line.trim() == 'package:$appId')) {
        await runner.run([
          ...adb,
          'uninstall',
          appId,
        ], 'uninstall-test-app.log');
      }
      await runner.run([...adb, 'install', '-r', artifact], 'install.log');
      await runner.run([
        ...adb,
        'shell',
        'am',
        'force-stop',
        appId,
      ], 'stop.log');
      await runner.run([
        ...adb,
        'shell',
        'run-as',
        appId,
        'rm',
        '-f',
        'files/result.txt',
      ], 'clear-result.log');
      await runner.run([
        ...adb,
        'shell',
        'am',
        'start',
        '-n',
        '$appId/android.app.NativeActivity',
      ], 'launch.log');
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      String result = '';
      do {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        final poll = await Process.run(adb.first, [
          ...adb.skip(1),
          'shell',
          'run-as',
          appId,
          'cat',
          'files/result.txt',
        ]);
        if (poll.exitCode == 0) result = poll.stdout as String;
      } while (!result.contains('DM_APP_CHECKS=') &&
          DateTime.now().isBefore(deadline));
      if (result.trim() != 'DM_APP_CHECKS=0')
        fail('Android App sandbox checks failed or timed out');
      File(p.join(out, 'result.txt')).writeAsStringSync(result);
      await runner.run([
        ...adb,
        'shell',
        'run-as',
        appId,
        'cat',
        'files/checks.log',
      ], 'checks.log');
      executed = true;
    }
  }
  saveJson(p.join(out, 'app-check.json'), {
    'target': target,
    'runtime_mode': mode,
    'artifact': artifact,
    'executed': executed,
    'passed': executed,
    'dm_sha256': hashFile(dm),
    'commands': runner.commands,
  });
  print('DM_APP_${executed ? 'CHECK_PASS' : 'BUILD_PASS'} $artifact');
}
