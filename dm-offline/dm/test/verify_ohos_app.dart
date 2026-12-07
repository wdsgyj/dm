// Run the linked OHOS fixtures in an ordinary application sandbox, not hdc sh.
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

import 'support.dart';

Future<Map<String, dynamic>> verifyOhosApp({
  required String artifacts,
  required String output,
  required String native,
  required String hdc,
  required String device,
  String? studio,
  bool extensionApi = false,
}) async {
  studio ??=
      Platform.environment['DEVECO_HOME'] ??
      '/Applications/DevEco-Studio.app/Contents';
  final tools = p.join(studio, 'tools');
  final node = p.join(tools, 'node/bin');
  final env = {
    ...Platform.environment,
    'DEVECO_HOME': studio,
    'NODE_HOME': p.join(tools, 'node'),
    'JAVA_HOME': p.join(studio, 'jbr/Contents/Home'),
    'DEVECO_SDK_HOME': p.join(studio, 'sdk'),
    'PATH':
        '$node:${p.join(tools, 'ohpm/bin')}:${Platform.environment['PATH']}',
  };
  final app = p.join(output, 'app');
  final logs = Directory(p.join(output, 'logs'))..createSync(recursive: true);
  for (final relative in [
    'tools/ohpm/bin/ohpm',
    'tools/hvigor/bin/hvigorw',
    'tools/node/bin/node',
    'jbr/Contents/Home/bin/java',
  ]) {
    if (!File(p.join(studio, relative)).existsSync())
      fail(
        'OHOS application tests need DevEco Studio: missing $relative in $studio; set DEVECO_HOME to its Contents directory.',
      );
  }
  var sequence = 0;

  Future<String> run(List<String> command, {String? cwd}) async {
    final result = await Process.run(
      command.first,
      command.skip(1).toList(),
      workingDirectory: cwd,
      environment: env,
    ).timeout(const Duration(minutes: 3));
    final text = '${result.stdout}${result.stderr}';
    final name = '${sequence++}.log';
    File(p.join(logs.path, name)).writeAsStringSync(text);
    File(p.join(logs.path, '$name.command'))
        .writeAsStringSync('${command.map(quote).join(' ')}\n');
    if (result.exitCode != 0) fail('OHOS app command failed ($name): $text');
    return text;
  }

  Future<String> shell(List<String> command) =>
      run([hdc, '-t', device, 'shell', ...command]);

  final arch = (await shell(['uname', '-m'])).trim();
  if (arch != 'aarch64')
    fail('OHOS application tests require an ARM64 device; got $arch');
  final software = (await shell([
    'param',
    'get',
    'const.product.software.version',
  ])).trim();
  final enforcement = (await shell(['getenforce'])).trim();
  final fixture = Directory(p.join(projectRoot, 'test/fixtures/ohos-app'));
  for (final source
      in fixture
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()) {
    final copy = File(p.join(app, p.relative(source.path, from: fixture.path)));
    copy.parent.createSync(recursive: true);
    source.copySync(copy.path);
  }
  final libs = Directory(p.join(app, 'entry/libs/arm64-v8a'))
    ..createSync(recursive: true);
  for (final mode in ['release', 'profile']) {
    if (extensionApi) {
      File(p.join(artifacts, 'ohos-arm64', mode, 'libextension-test.so'))
          .copySync(p.join(libs.path, 'libdm_${mode}_extension.so'));
      continue;
    }
    for (final kind in ['api', 'ffi']) {
      File(p.join(artifacts, '$mode-$kind/libhost.so'))
          .copySync(p.join(libs.path, 'libdm_${mode}_$kind.so'));
    }
  }
  final llvm = p.join(native, 'llvm/bin');
  await run([
    p.join(llvm, 'clang++'),
    '--target=aarch64-linux-ohos',
    '--sysroot=${p.join(native, 'sysroot')}',
    '-shared',
    '-fPIC',
    '-O2',
    '-Wall',
    '-Wextra',
    '-Werror',
    p.join(projectRoot, 'native/test/ohos_app.cpp'),
    '-lace_napi.z',
    '-lhilog_ndk.z',
    '-ldl',
    '-o',
    p.join(libs.path, 'libdm_ohos_test.so'),
  ]);
  File(p.join(native, 'llvm/lib/aarch64-linux-ohos/libc++_shared.so'))
      .copySync(p.join(libs.path, 'libc++_shared.so'));
  // Test tooling comes from the host's DevEco installation. Only local type
  // packages are installed; deny network so this path stays reproducibly offline.
  const denyNetwork = [
    'sandbox-exec',
    '-p',
    '(version 1)(allow default)(deny network*)',
  ];
  await run([
    ...denyNetwork,
    p.join(tools, 'ohpm/bin/ohpm'),
    'install',
    '--all',
  ], cwd: app);
  await run([
    ...denyNetwork,
    p.join(tools, 'hvigor/bin/hvigorw'),
    '--mode',
    'module',
    '-p',
    'product=default',
    '-p',
    'module=entry@default',
    '-p',
    'buildMode=release',
    'assembleHap',
    '--no-daemon',
  ], cwd: app);
  final hap = File(
    p.join(
      app,
      'entry/build/default/outputs/default/entry-default-unsigned.hap',
    ),
  );
  final saved = hap.copySync(p.join(output, 'dm-ohos-test.hap'));
  const bundle = 'org.dartmobile.aot.test';
  final result = <String, dynamic>{
    'complete': false,
    'device': device,
    'device_kind': software.toLowerCase().contains('emulator')
        ? 'simulator'
        : 'unspecified',
    'architecture': arch,
    'software': software,
    'selinux': enforcement,
    'execution_context': 'application',
    'public_extension_api': extensionApi,
    'bundle': bundle,
    'hap_sha256': hashFile(saved.path),
    'security_policy_modified': false,
    'cases': <Map<String, dynamic>>[],
  };
  final report = p.join(output, 'verification.json');
  saveJson(report, result);
  var installed = false;
  try {
    final install = await run([hdc, '-t', device, 'install', '-r', saved.path]);
    if (!install.contains('install bundle successfully'))
      fail('OHOS test HAP installation failed: $install');
    installed = true;
    final metadata = await shell(['bm', 'dump', '-n', bundle]);
    if (!metadata.contains('"debug": false') ||
        !metadata.contains('ohos.permission.INTERNET'))
      fail('Unexpected test application metadata');
    final cases = extensionApi
        ? [
            for (final mode in ['release', 'profile'])
              for (final variant in ['0-0', '1-0', '2-0', '3-0', '0-1', '0-2'])
                '$mode-extension-$variant',
          ]
        : [
            'release-api',
            'release-ffi',
            'profile-api',
            'profile-ffi',
            'profile-service',
          ];
    for (final name in cases) {
      await shell(['aa', 'force-stop', bundle]);
      final runId = DateTime.now().microsecondsSinceEpoch.toString();
      final start = await shell([
        'aa',
        'start',
        '-a',
        'TestAbility',
        '-b',
        bundle,
        '--ps',
        'testCase',
        name,
        '--ps',
        'runId',
        runId,
      ]);
      if (!start.contains('start ability successfully'))
        fail('OHOS ability launch failed: $start');
      var text = '';
      final deadline = DateTime.now().add(const Duration(seconds: 45));
      String? pid;
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final log = await shell(['hilog', '-x', '-T', 'DmOhosTest']);
        for (final line in log.split('\n')) {
          if (line.contains('BEGIN $runId $name')) {
            pid = RegExp(r'\s(\d+)\s+\d+\s+[IWEF]\s+')
                .firstMatch(line)
                ?.group(1);
          }
        }
        final lines = log.split('\n');
        final begin = lines.indexWhere(
          (line) => line.contains('BEGIN $runId $name'),
        );
        if (pid != null && begin >= 0)
          text = lines
              .skip(begin)
              .where(
                (line) =>
                    RegExp('\\s$pid\\s+\\d+\\s+[IWEF]\\s+').hasMatch(line),
              )
              .join('\n');
        if (text.contains('END $runId $name') ||
            text.contains('ERROR $runId $name'))
          break;
      }
      File(p.join(output, '$name.log')).writeAsStringSync('$text\n');
      final passed =
          text.contains('END $runId $name exit=0') &&
          text.contains('normal_hap:') &&
          text.contains(
            extensionApi
                ? 'DM_EXTENSION_OK'
                : name.endsWith('-ffi')
                ? 'IOS_FFI_PASS'
                : 'MULTILIB_PASS',
          ) &&
          (name != 'profile-service' || text.contains('VM_SERVICE_RPC_PASS'));
      (result['cases'] as List).add({
        'case': name,
        'pid': pid,
        'passed': passed,
        'log': '$name.log',
      });
      saveJson(report, result);
      if (!passed) {
        await shell([
          'hilog',
          '-x',
          if (pid != null) ...['-P', pid],
        ]);
        fail('OHOS app test failed: $name; see $output/$name.log');
      }
      print('OHOS_APP_PASS $name');
    }
    result['complete'] = true;
    saveJson(report, result);
  } finally {
    if (installed) {
      await shell(['aa', 'force-stop', bundle]);
      await run([hdc, '-t', device, 'uninstall', bundle]);
    }
    // Keep the HAP and evidence; discard duplicate native libraries, compiler
    // intermediates and Hvigor/ohpm hidden caches with their working copy.
    Directory(app).deleteSync(recursive: true);
  }
  return result;
}

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('artifacts', mandatory: true)
            ..addOption('out', mandatory: true)
            ..addOption('ohos-sdk', mandatory: true)
            ..addOption('ohos-device', mandatory: true)
            ..addOption('hdc')
            ..addFlag('extension-api', negatable: false)
            ..addOption('deveco-home'))
          .parse(arguments);
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new output directory under build/');
  await verifyOhosApp(
    artifacts: Directory(args['artifacts']).absolute.path,
    output: out,
    native: args['ohos-sdk'],
    device: args['ohos-device'],
    studio: args['deveco-home'],
    extensionApi: args['extension-api'],
    hdc: args['hdc'] ?? p.join(p.dirname(args['ohos-sdk']), 'toolchains/hdc'),
  );
}
