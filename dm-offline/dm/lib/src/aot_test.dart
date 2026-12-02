import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../build.dart';
import 'aot_test_runner.dart';
import 'aot_test_cache.dart';
import 'build_options.dart' show hostTarget;
import 'util.dart';

const aotTestUsage = '''Run package:test suites as standalone AOT executables.

Usage: dmr test [-C directory] [-o directory] [-mode release|profile] [-v]
                [-pipeline +name,-name] [package:test options] [test paths]

-C       Project directory (default: current directory; does not change PWD).
-o       Output directory (default: <project>/build/dmr-test).
-mode    Runtime mode (default: release).
-v       Show compilation stages and actual compiler arguments.
-pipeline Enable/disable Kernel extensions; comma-separated and repeatable.
          Available: constant-obfuscation (off); last setting wins.
-h       Show this help. Use --help for package:test options.

Test options retain package:test spelling: --name, --tags, --reporter, etc.
Unchanged suites reuse cached AOT executables; rebuilds replace the old version.
Only the latest run and one cache per test file are retained. Run pub get beforehand.
Host VM tests only. Tests use AOT with Dart assert disabled; expect still works.
Debugging, coverage, source/JIT compilers and browser platforms are unsupported.
''';

Future<int> runAotTests(List<String> arguments) async {
  var project = Directory.current.path;
  String? output;
  var mode = 'release';
  var verbose = false;
  final pipelineSelectors = <String>[];
  late Map<String, bool> pipelineStates;
  final testArgs = <String>[];
  try {
    for (var i = 0; i < arguments.length; i++) {
      final arg = arguments[i];
      if (arg == '--') {
        testArgs.addAll(arguments.skip(i));
        break;
      }
      if (arg == '-h' || arg == '-help') {
        stdout.writeln(aotTestUsage);
        return 0;
      }
      if (arg == '-v') {
        verbose = true;
        continue;
      }
      final key = arg.split('=').first;
      if (['-C', '-o', '-mode', '-sdk', '-pipeline'].contains(key)) {
        if (key == '-sdk')
          throw const FormatException(
            '-sdk is not supported by dmr test; use the installed SDK.',
          );
        final String value;
        if (arg.contains('=')) {
          value = arg.substring(arg.indexOf('=') + 1);
        } else {
          if (++i == arguments.length)
            throw FormatException('Missing value for $key');
          value = arguments[i];
        }
        if (value.isEmpty) throw FormatException('Empty value for $key');
        switch (key) {
          case '-C':
            project = value;
          case '-o':
            output = value;
          case '-mode':
            mode = value;
          case '-pipeline':
            pipelineSelectors.add(value);
        }
      } else {
        testArgs.add(arg);
      }
    }
    if (!['release', 'profile'].contains(mode))
      throw FormatException(
        'Invalid -mode: $mode; expected release or profile.',
      );
    pipelineStates = resolvePipelineExtensions(pipelineSelectors);
    project = Directory(project).absolute.path;
    if (!File(p.join(project, 'pubspec.yaml')).existsSync())
      throw FormatException('No pubspec.yaml in $project');
  } on FormatException catch (error) {
    stderr.writeln('${error.message}\n$aotTestUsage');
    return 64;
  }
  // Pub workspaces keep package_config at the workspace root.
  var directory = Directory(project);
  File? packages;
  while (true) {
    final candidate = File(
      p.join(directory.path, '.dart_tool/package_config.json'),
    );
    if (candidate.existsSync()) {
      packages = candidate;
      break;
    }
    if (directory.parent.path == directory.path) break;
    directory = directory.parent;
  }
  if (packages == null) {
    stderr.writeln(
      'No package_config.json found. Run dart pub get in $project first.',
    );
    return 65;
  }
  final packageData = jsonDecode(packages.readAsStringSync()) as Map;
  final names = (packageData['packages'] as List)
      .map((e) => (e as Map)['name'])
      .toSet();
  if (!names.containsAll(['test', 'test_core', 'test_api'])) {
    stderr.writeln(
      'dmr test requires package:test in the project. Add it to dev_dependencies and run dart pub get.',
    );
    return 65;
  }
  final root = Directory(output ?? p.join(project, 'build/dmr-test')).absolute;
  root.createSync(recursive: true);
  final managed = await AotTestOutput.open(root, project);
  try {
    final run = managed.current;
    final runId = DateTime.now().microsecondsSinceEpoch.toString();
    final tmp = Directory(p.join(run.path, 'tmp'))..createSync();
    final configuration = File(p.join(run.path, 'request.json'));
    saveJson(configuration.path, {
      'dm': Platform.resolvedExecutable,
      'packages': packages.path,
      'project': project,
      'mode': mode,
      'verbose': verbose,
      'pipeline_extensions': pipelineStates,
      'output': run.path,
      'suites': managed.suites.path,
      'run_id': runId,
      'compiler_fingerprint': await aotTestCompilerFingerprint(mode),
    });
    final runner = File(p.join(run.path, 'runner.dart'))
      ..writeAsStringSync(aotTestRunnerSource);
    final record = <String, dynamic>{
      'schema': 1,
      'complete': false,
      'project': project,
      'target': hostTarget,
      'mode': mode,
      'pipeline_extensions': pipelineStates,
      'asserts': false,
      'arguments': testArgs,
      'output': run.path,
      'test_execution': 'aot',
      'controller_execution': 'jit',
    };
    final resultPath = p.join(run.path, 'run.json');
    saveJson(resultPath, record);
    // Keep stdout available for package:test's machine-readable reporters.
    stderr.writeln(
      'dmr test: project=$project\n'
      '  target=$hostTarget mode=$mode asserts=false verbose=$verbose\n'
      '  pipeline=${jsonEncode(pipelineStates)}\n'
      '  output=${run.path}\n  package-config=${packages.path}',
    );
    final child = await Process.start(
      Platform.resolvedExecutable,
      [
        'dartvm',
        '--packages=${packages.path}',
        runner.path,
        configuration.path,
        ...testArgs,
      ],
      workingDirectory: project,
      environment: {'TMPDIR': '${tmp.path}/'},
      mode: ProcessStartMode.inheritStdio,
    );
    final subscriptions = <StreamSubscription<ProcessSignal>>[];
    for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
      subscriptions.add(
        signal.watch().listen((_) {
          child.kill(signal);
        }),
      );
    }
    try {
      final code = await child.exitCode;
      record.addAll({
        'complete': true,
        'exit_code': code,
        ...managed.cacheStatistics(runId),
      });
      saveJson(resultPath, record);
      return code;
    } finally {
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
    }
  } finally {
    await managed.close();
  }
}

// Invoked only by the generated package:test platform in a fresh dm process.
// Compilation reuses the same public API as dmr build and never edits pubspec.
Future<int> compileAotTest(List<String> args) async {
  if (args.length != 3)
    throw const FormatException('Invalid internal AOT test build request');
  final config = readJson(args[0]);
  return withAotTestCache(config, args[1], args[2], () async {
    await build(
      BuildRequest(
        inputFile: args[1],
        outputName: 'test',
        outputDirectory: args[2],
        packages: config['packages'] as String,
        depfile: p.join(args[2], 'dependencies.d'),
        runtimeMode: config['mode'] == 'profile'
            ? RuntimeMode.profile
            : RuntimeMode.release,
        verbose: config['verbose'] as bool,
        reportProgress: config['verbose'] as bool,
        pipelineExtensions: [
          for (final entry in (config['pipeline_extensions'] as Map).entries)
            '${entry.value == true ? '+' : '-'}${entry.key}',
        ],
      ),
      behavior: MainBehavior(),
      emitter: ExecutableEmitter(),
    );
    return 0;
  });
}
