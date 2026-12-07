// Exercise the public API without the dmr parser or pubspec executables.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/build.dart';
import 'package:dm/src/util.dart';
import 'package:dm/src/frontend.dart';

Future<void> main(List<String> arguments) async {
  final options =
      (ArgParser()
            ..addOption('resources', mandatory: true)
            ..addOption('out', mandatory: true)
            ..addFlag('kernel-only', negatable: false)
            ..addOption('target', defaultsTo: 'macos-arm64')
            ..addOption('android-device'))
          .parse(arguments);
  final out = Directory(options['out']).absolute.path;
  Directory(out).createSync(recursive: true);
  final target = options['target'] as String;
  final resources = Resources.directory(
    Directory(options['resources']).absolute.path,
  );
  final checks = <Map<String, dynamic>>[];
  final adb = p.join(
    Platform.environment['HOME']!,
    'Library/Android/sdk/platform-tools/adb',
  );

  Future<String> run(
    List<String> argv, {
    int expected = 0,
    String? contains,
    Map<String, String>? environment,
  }) async {
    final process = await Process.start(
      argv.first,
      argv.skip(1).toList(),
      environment: environment,
    );
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    final code = await process.exitCode.timeout(
      const Duration(seconds: 30),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final text = '${await stdoutFuture}${await stderrFuture}';
    final passed =
        code == expected && (contains == null || text.contains(contains));
    File(p.join(out, '${checks.length}.log')).writeAsStringSync(text);
    checks.add({
      'arguments': argv,
      'exit_code': code,
      'passed': passed,
      'contains': contains,
    });
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'checks': checks,
    });
    if (!passed) fail('API product behavior failed: $argv ($code)\n$text');
    return text;
  }

  Future<List<String>> executable(String binary) async {
    if (target != 'android-arm64') return [binary];
    final device = options['android-device'] as String?;
    if (device == null)
      fail('Android execution requires --android-device emulator serial');
    final prefix = [adb, '-s', device];
    final remote = '/data/local/tmp/dm-api-${p.basename(binary)}';
    await run([...prefix, 'push', binary, remote]);
    await run([...prefix, 'shell', 'chmod', '700', remote]);
    return [...prefix, 'shell', remote];
  }

  final source = File(p.join(out, 'logic.dart'));
  source.writeAsStringSync(r'''
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';
import 'dart:isolate';
void idleChild(SendPort parent) { ReceivePort(); parent.send('CHILD_READY'); }
void child(SendPort parent) { parent.send('CHILD_MESSAGE'); }
void main(Object? raw, [Object? message, int optional = 42]) async {
  final args = raw as List<String>;
  if (message != null || optional != 42) throw StateError('Bad main invocation');
  print('PRODUCT=${const bool.fromEnvironment('dart.vm.product')}');
  if (args.contains('idle-future')) { await Completer<void>().future; return; }
  if (args.contains('error')) throw StateError('API_UNHANDLED_ERROR');
  if (args.contains('worker')) {
    final result = await Isolate.run(() => 6 * 7);
    if (result != 42) throw StateError('Isolate.run failed');
    final receive = ReceivePort();
    await Isolate.spawn(child, receive.sendPort);
    print(await receive.first);
    final live = ReceivePort();
    await Isolate.spawn(idleChild, live.sendPort, paused: false);
    print(await live.first);
    print('ISOLATES_PASS');
    // Root completion must not wait forever for the idle child.
  }
  if (args.contains('argv')) print('ARGV=${jsonEncode(args.skip(1).toList())}');
  if (args.contains('context')) {
    print('SCRIPT=${Platform.script}');
    print('EXECUTABLE=${Platform.executable}');
    print('VM_ARGS=${Platform.executableArguments}');
  }
  if (args.contains('service')) await Future<void>.delayed(const Duration(seconds: 3));
  if (args.contains('timer')) Timer(const Duration(milliseconds: 10), () => print('TIMER_PASS'));
  print('API_MAIN_PASS');
}
''');
  final entry = File(p.join(out, 'entry.dart'))
    ..writeAsStringSync("export 'logic.dart' show main;\n");
  for (final mode
      in options['kernel-only'] ? <RuntimeMode>[] : RuntimeMode.values) {
    final directory = p.join(out, mode.name);
    final result = await build(
      BuildRequest(
        inputFile: entry.path,
        outputName: 'app',
        target: target,
        runtimeMode: mode,
        outputDirectory: directory,
        depfile: p.join(directory, 'app.d'),
        recordedUses: p.join(directory, 'uses.json'),
      ),
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
      resources: resources,
    );
    if (result.artifacts.length != 1) fail('Missing structured API artifact');
    final binary = result.artifacts.single.path;
    final command = await executable(binary);
    final normal = await run(command, contains: 'API_MAIN_PASS');
    if (!normal.contains('PRODUCT=${mode == RuntimeMode.release}'))
      fail('Wrong runtime mode');
    await run([...command, 'idle-future']);
    await run([...command, 'worker'], contains: 'ISOLATES_PASS');
    await run([...command, 'timer'], contains: 'TIMER_PASS');
    await run(
      [...command, 'error'],
      expected: 255,
      contains: 'API_UNHANDLED_ERROR',
    );
    if (target == 'macos-arm64') {
      final values = ['', 'two words', '中文', 'x' * 220000];
      await run([
        ...command,
        'argv',
        ...values,
      ], contains: 'ARGV=${jsonEncode(values)}');
      final context = await run([
        ...command,
        'context',
      ], contains: 'SCRIPT=${File(binary).uri}');
      if (!context.contains('VM_ARGS=[]'))
        fail('Business args leaked into VM args');
      await run(
        command,
        environment: {'DART_VM_OPTIONS': '--old_gen_heap_size=128'},
        contains: 'API_MAIN_PASS',
      );
      await run(
        command,
        environment: {'DART_VM_OPTIONS': '--enable-asserts'},
        expected: 255,
        contains: 'configuration rejected',
      );
      final renamed = File(binary)
          .copySync(p.join(directory, 'renamed app'))
          .path;
      await run([renamed, 'context'], contains: 'SCRIPT=${File(renamed).uri}');
    }
    if (!File(p.join(directory, 'uses.json')).existsSync())
      fail('Missing recorded uses output');
    jsonDecode(File(p.join(directory, 'uses.json')).readAsStringSync());
    if (mode == RuntimeMode.profile && target == 'macos-arm64') {
      final info = p.join(directory, 'service.json');
      // Each process chooses a new port; a previous run's URI is invalid.
      if (File(info).existsSync()) File(info).deleteSync();
      final process = await Process.start(
        binary,
        ['service'],
        environment: {
          'DART_VM_OPTIONS':
              '--enable-vm-service=0/127.0.0.1,--write-service-info=$info',
        },
      );
      final output = process.stdout.transform(utf8.decoder).join();
      final errors = process.stderr.transform(utf8.decoder).join();
      try {
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (!File(info).existsSync() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        final uri = Uri.parse(readJson(info)['uri'] as String).resolve('getVM');
        final client = HttpClient();
        try {
          final reply = await (await client.getUrl(uri)).close();
          final vm =
              jsonDecode(await reply.transform(utf8.decoder).join()) as Map;
          if ((vm['result'] as Map)['type'] != 'VM')
            fail('Profile VM Service getVM failed');
        } finally {
          client.close(force: true);
        }
        final code = await process.exitCode.timeout(
          const Duration(seconds: 15),
        );
        final text = '${await output}${await errors}';
        if (code != 0 || !text.contains('API_MAIN_PASS'))
          fail('Profile service prevented normal shutdown: $text');
        checks.add({
          'name': 'public runtime service configuration/getVM/cleanup',
          'passed': true,
        });
      } finally {
        process.kill();
      }
    }
    final dep = File(p.join(directory, 'app.d')).readAsStringSync();
    if (!dep.contains('logic.dart') ||
        !dep.contains('libdm_runtime.a') ||
        dep.contains('/work/'))
      fail('Incomplete final artifact dependency file');
  }
  // Kernel input still works after removing the original sources.
  final kernel = p.join(out, 'input.dill');
  final packages = p.join(out, 'package_config.json');
  saveJson(packages, {'configVersion': 2, 'packages': []});
  final kernelCode = await compileKernel([
    '--platform',
    resources.path('platform/vm_platform_product.dill'),
    '--packages=$packages',
    '--no-aot',
    '--no-support-mirrors',
    '-Ddart.vm.product=true',
    '-o',
    kernel,
    entry.path,
  ]);
  if (kernelCode != 0) fail('Cannot prepare Kernel input');
  final archive = await build(
    BuildRequest(
      inputFile: kernel,
      outputName: 'embedded',
      target: target,
      outputDirectory: p.join(out, 'main-archive'),
    ),
    behavior: MainBehavior(),
    emitter: ArchiveEmitter(),
    resources: resources,
  );
  if (target == 'macos-arm64') {
    final symbols = await run([
      '/usr/bin/xcrun',
      'nm',
      '-g',
      archive.artifacts.single.path,
    ]);
    if (RegExp(r'\bT _main$', multiLine: true).hasMatch(symbols))
      fail('Archive contains a standalone main');
    final host = Platform.script
        .resolve('../native/test/main_host.c')
        .toFilePath();
    final obj = p.join(out, 'main-host.o'), binary = p.join(out, 'main-host');
    final include = p.join(out, 'main-archive');
    await run([
      '/usr/bin/xcrun',
      'clang',
      '-std=c11',
      '-Wall',
      '-Wextra',
      '-Werror',
      '-I$include',
      '-c',
      host,
      '-o',
      obj,
    ]);
    final manifest = readJson(archive.artifacts.single.manifestPath);
    if (File(p.join(include, 'dm_runtime.h')).existsSync() ||
        Directory(p.join(include, 'internal')).existsSync()) {
      fail('Archive exposes the internal session interface');
    }
    final publicSource = File(p.join(out, 'public-program.c'));
    publicSource.writeAsStringSync('''
#include "dm_program.h"
int main(void) {
  const void* volatile snapshots[] = {
    dm_program_snapshot_data, dm_program_snapshot_instructions
  };
  return DM_GetApiVersion().major == DM_API_VERSION_MAJOR &&
         snapshots[0] != NULL && snapshots[1] != NULL ? 0 : 1;
}
''');
    final publicObject = p.join(out, 'public-program.o');
    final publicBinary = p.join(out, 'public-program');
    await run([
      '/usr/bin/xcrun',
      'clang',
      '-std=c11',
      '-Wall',
      '-Wextra',
      '-Werror',
      '-isystem',
      include,
      '-c',
      publicSource.path,
      '-o',
      publicObject,
    ]);
    await run([
      '/usr/bin/xcrun',
      'clang++',
      publicObject,
      archive.artifacts.single.path,
      ...(manifest['system_link_flags'] as List).cast<String>(),
      '-o',
      publicBinary,
    ]);
    await run([publicBinary]);
    final publicSymbols = await run([
      '/usr/bin/xcrun',
      'nm',
      '-g',
      publicBinary,
    ]);
    if (publicSymbols.contains('_dm_session_'))
      fail('Public program linking pulled in the internal session runtime');
    await run([
      '/usr/bin/xcrun',
      'clang++',
      obj,
      archive.artifacts.single.path,
      ...(manifest['system_link_flags'] as List).cast<String>(),
      '-o',
      binary,
    ]);
    await run([
      binary,
      'context',
    ], contains: 'SCRIPT=data:application/vnd.dm,embedded-main');
    await run([binary, 'worker'], contains: 'PUBLIC_C_API_MAIN_PASS');
  }
  entry.renameSync('${entry.path}.disabled');
  source.renameSync('${source.path}.disabled');
  final kernelResult = await build(
    BuildRequest(
      inputFile: kernel,
      outputName: 'from-kernel',
      target: target,
      outputDirectory: p.join(out, 'kernel-exe'),
    ),
    behavior: MainBehavior(),
    emitter: ExecutableEmitter(),
    resources: resources,
  );
  await run(
    await executable(kernelResult.artifacts.single.path),
    contains: 'API_MAIN_PASS',
  );
  if (target == 'macos-arm64' && !options['kernel-only']) {
    final escaped = File(p.join(out, 'literal %58 #question?.dart'));
    escaped.writeAsStringSync("void main() {print('ESCAPED_PATH_PASS');}\n");
    final escapedResult = await build(
      BuildRequest(
        inputFile: escaped.path,
        outputName: 'escaped-path',
        outputDirectory: p.join(out, 'escaped-output'),
      ),
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
      resources: resources,
    );
    await run([
      escapedResult.artifacts.single.path,
    ], contains: 'ESCAPED_PATH_PASS');
    final project = Directory(p.join(out, 'main-forms'));
    Directory(p.join(project.path, 'bin')).createSync(recursive: true);
    Directory(p.join(project.path, 'lib')).createSync();
    final meta = await Isolate.resolvePackageUri(
      Uri.parse('package:meta/meta.dart'),
    );
    if (meta == null) fail('Cannot locate locked meta dependency');
    saveJson(p.join(project.path, 'pubspec.yaml'), {
      'name': 'main_forms',
      'executables': {'zero': 'zero', 'two': 'two', 'named': 'named'},
    });
    saveJson(p.join(project.path, 'package_config.json'), {
      'configVersion': 2,
      'packages': [
        {
          'name': 'main_forms',
          'rootUri': './',
          'packageUri': 'lib/',
          'languageVersion': '3.14',
        },
        {
          'name': 'meta',
          'rootUri': meta.resolve('../').toString(),
          'packageUri': 'lib/',
          'languageVersion': '3.7',
        },
      ],
    });
    File(p.join(project.path, 'lib/tracked.dart')).writeAsStringSync(
      "import 'package:meta/meta.dart';\n@RecordUse()\nvoid tracked(String value) { print(value); }\n",
    );
    final forms = {
      'zero': "void main() { tracked('ZERO_MAIN_PASS'); }",
      'two': "void main(List<String> args, Object? message) { if (message != null) throw StateError('message'); tracked('TWO_MAIN_PASS'); }",
      'named': "void main(List<String> args, {String option = 'default'}) { tracked('NAMED_MAIN_PASS'); }",
    };
    for (final entry in forms.entries) {
      File(p.join(project.path, 'bin/${entry.key}.dart')).writeAsStringSync(
        "import 'package:main_forms/tracked.dart';\n${entry.value}\n",
      );
    }
    final directory = p.join(out, 'forms-output');
    final results = await build(
      BuildRequest(
        projectDirectory: project.path,
        outputDirectory: directory,
        depfile: p.join(directory, 'dependencies.d'),
        recordedUses: p.join(directory, 'uses.json'),
      ),
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
      resources: resources,
    );
    for (final artifact in results.artifacts) {
      final name = p.basename(artifact.path);
      await run([
        artifact.path,
        'argument',
      ], contains: '${name.toUpperCase()}_MAIN_PASS');
      final uses = File(p.join(directory, 'uses-$name.json'))
          .readAsStringSync();
      if (!uses.contains('tracked') ||
          !uses.contains('${name.toUpperCase()}_MAIN_PASS'))
        fail('Recorded uses missing actual annotation/arguments: $uses');
      final dep = File(p.join(directory, 'dependencies-$name.d'))
          .readAsStringSync();
      if (!dep.contains('$name.dart') || dep.contains('/work/'))
        fail('Multi-program depfile overwritten');
    }
  }
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'checks': checks,
    'target': target,
  });
  print('DM_BUILD_API_PASS ${checks.length} checks');
}
