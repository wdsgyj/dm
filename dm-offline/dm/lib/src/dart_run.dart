import 'dart:io';

import 'package:path/path.dart' as p;

import 'frontend.dart';
import 'native_commands.dart';
import 'resources.dart';
import 'util.dart';
import 'project.dart';

// The linked JIT is Product mode. Service/debugger flags cannot be silently
// accepted, even though they are part of the upstream run command's parser.
void validateRunVmOptions(List<String> flags) {
  const unavailable = {
    'observe',
    'enable-vm-service',
    'serve-devtools',
    'pause-isolates-on-exit',
    'pause-isolates-on-start',
    'pause-isolates-on-unhandled-exceptions',
    'warn-on-pause-with-no-debugger',
    'timeline-streams',
    'timeline-recorder',
    'profile-microtasks',
    'profile-startup',
    'profiler',
    'disable-service-auth-codes',
    'enable-service-port-fallback',
    'write-service-info',
    'launch-dds',
    'print-dtd',
    'debug-dds',
    'serve-observatory',
  };
  for (final flag in flags) {
    final name = flag
        .split('=')
        .first
        .replaceAll('_', '-')
        .replaceFirst(RegExp(r'^--'), '');
    if (unavailable.contains(name)) {
      throw FormatException(
        '$flag is unavailable in the linked Product JIT; '
        'debugging and hot reload remain disabled.',
      );
    }
  }
}

// The frontend runs in dm's AOT isolate. The resulting Kernel is handed to the
// linked JIT entry in this same process. The JIT CLI owns terminal process exit.
Future<int> runDartProgram(List<String> arguments) async {
  if (arguments.isEmpty ||
      arguments.every((argument) => argument.startsWith('-'))) {
    return NativeCommands.call('dm_dartvm_main', ['dm dartvm', ...arguments]);
  }
  validateRunVmOptions(
    arguments.takeWhile((arg) => arg.startsWith('-')).toList(),
  );
  // Normalize value-taking frontend flags before locating the script. Values
  // after the script are application arguments and remain byte-for-byte intact.
  final normalized = <String>[];
  for (var i = 0; i < arguments.length; i++) {
    final argument = arguments[i];
    if (argument == '--') {
      normalized.addAll(arguments.skip(i + 1));
      break;
    }
    if (!argument.startsWith('-')) {
      normalized.addAll(arguments.skip(i));
      break;
    }
    if (['--packages', '--define', '--enable-experiment'].contains(argument)) {
      if (++i == arguments.length) fail('Missing value for $argument');
      normalized.add(
        argument == '--define'
            ? '-D${arguments[i]}'
            : '$argument=${arguments[i]}',
      );
    } else if (argument.startsWith('--define=')) {
      normalized.add('-D${argument.substring('--define='.length)}');
    } else {
      normalized.add(argument);
    }
  }
  arguments = normalized;
  final scriptIndex = arguments.indexWhere(
    (argument) => !argument.startsWith('-'),
  );
  if (scriptIndex < 0) fail('A Dart file or Kernel input is required');
  final inputUri = Uri.tryParse(arguments[scriptIndex]);
  final dataInput = inputUri?.scheme == 'data';
  final sourceTemp = dataInput
      ? Directory.systemTemp.createTempSync('dm-eval-')
      : null;
  final script = dataInput
      ? p.join(sourceTemp!.path, 'eval.dart')
      : inputUri?.scheme == 'file'
      ? File.fromUri(inputUri!).absolute.path
      : File(arguments[scriptIndex]).absolute.path;
  if (dataInput)
    File(script).writeAsStringSync(inputUri!.data!.contentAsString());
  if (!File(script).existsSync()) {
    stderr.writeln(
      "Error when reading '${arguments[scriptIndex]}': No such file or directory.",
    );
    return 254;
  }
  if (!script.endsWith('.dart')) {
    final resources = Resources.open();
    try {
      // Precompiled inputs and official executable caches still need the same
      // dependency policy as source inputs (including link-only asset hooks).
      final packages = arguments
          .take(scriptIndex)
          .where((arg) => arg.startsWith('--packages='))
          .lastOrNull;
      Project.source(
        script,
        packageConfig: packages?.substring('--packages='.length),
      );
      final dart = p.join(resources.path('dart-sdk'), 'bin/dart');
      return NativeCommands.call('dm_dartvm_main', [
        dart,
        '--executable-name=$dart',
        '--resolved-executable-name=$dart',
        ...arguments,
      ]);
    } finally {
      resources.close();
    }
  }
  final resources = Resources.open();
  final temporary = Directory.systemTemp.createTempSync('dm-run-');
  try {
    final flags = arguments.take(scriptIndex).toList();
    String? packages = flags
        .where((flag) => flag.startsWith('--packages='))
        .lastOrNull
        ?.substring('--packages='.length);
    if (packages != null) packages = File(packages).absolute.path;
    var directory = p.dirname(script);
    while (true) {
      final visible = p.join(directory, 'package_config.json');
      final candidate = File(visible).existsSync()
          ? visible
          : p.join(directory, '.dart_tool/package_config.json');
      if (packages != null) break;
      if (File(candidate).existsSync()) {
        packages = candidate;
        break;
      }
      final parent = p.dirname(directory);
      if (parent == directory) break;
      directory = parent;
    }
    // Reject build/link hooks across the resolved graph and dart:mirrors.
    Project.source(script, packageConfig: packages);
    final kernel = p.join(temporary.path, 'run-program.dill');
    final code = await compileKernel([
      '--platform',
      resources.path('platform/vm_platform_product.dill'),
      '--no-aot',
      '--no-support-mirrors',
      '--target-os=macos',
      if (packages != null) '--packages=$packages',
      if (flags
              .where(
                (flag) => flag.replaceAll('_', '-').contains('enable-asserts'),
              )
              .lastOrNull
              ?.replaceAll('_', '-') ==
          '--enable-asserts')
        '--enable-asserts',
      '-Ddart.vm.product=true',
      ...flags.where(
        (flag) =>
            flag.startsWith('-D') ||
            flag.startsWith('--define=') ||
            flag.startsWith('--enable-experiment=') ||
            flag.startsWith('--verbosity='),
      ),
      '-o',
      kernel,
      script,
    ]);
    if (code != 0) return 254;
    // The JIT entry owns process exit, so release unpacked bootstrap data now.
    resources.close();
    sourceTemp?.deleteSync(recursive: true);
    return NativeCommands.call('dm_dartvm_main', [
      p.join(resources.path('dart-sdk'), 'bin/dart'),
      '--executable-name=${p.join(resources.path('dart-sdk'), 'bin/dart')}',
      '--resolved-executable-name=${p.join(resources.path('dart-sdk'), 'bin/dart')}',
      '--delete_temp_dir_on_shutdown=${temporary.path}',
      '--script_uri_override=${dataInput ? inputUri : File(script).uri}',
      if (packages != null) '--packages=$packages',
      ...flags.where((flag) => !flag.startsWith('--packages=')),
      kernel,
      ...arguments.skip(scriptIndex + 1),
    ]);
  } finally {
    if (temporary.existsSync()) temporary.deleteSync(recursive: true);
    if (sourceTemp?.existsSync() ?? false)
      sourceTemp!.deleteSync(recursive: true);
    resources.close();
  }
}
