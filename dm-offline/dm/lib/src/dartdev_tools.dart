import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:args/command_runner.dart';
import 'package:args/args.dart';
import 'package:dartdev/dartdev.dart';
import 'package:dartdev/src/commands/compile.dart';
import 'package:dartdev/src/commands/run.dart';
import 'package:dartdev/src/executable_compiler.dart';
import 'package:dartdev/src/generate_kernel.dart' as generate;
import 'package:frontend_server/src/resident_frontend_server.dart';
import 'package:analysis_server/src/server/driver.dart' show Driver;
import 'package:dart2native/sdk.dart' as sdk;
import 'package:dartdev/src/commands/build.dart';
import 'package:dds/src/dds_cli_entrypoint.dart';
import 'package:dds/src/devtools/dtd.dart' as hosted_dtd;
import 'package:dtd_impl/dtd.dart' as dtd;
import 'package:dart_mcp_server/dart_mcp_server.dart';
import 'package:dartdev/src/commands/test.dart';
import 'package:dartdev/src/lsp_analysis_server.dart';
import 'package:dartdev/src/vm_interop_handler.dart';
import 'package:frontend_server/starter.dart' as frontend;
import 'package:pub/src/platform_info.dart' as pub_platform;
import 'package:pub/src/http.dart' as pub_http;

import 'dart_run.dart';
import 'dart_cli.dart' show runLinkedCompile;
import 'native_commands.dart';
import 'resources.dart';
import 'tool_wrappers.dart';
import 'cli_bundles.dart';
import 'aot_test.dart';

const dartdevCommands = [
  'run',
  'analyze',
  'create',
  'fix',
  'migrate',
  'doc',
  'info',
  'test',
  'build',
  'install',
  'installed',
  'uninstall',
  'language-server',
  'debug-adapter',
  'debug_adapter',
  'devtools',
  'development-service',
  'tooling-daemon',
  'mcp-server',
  'compilation-server',
];

void _linkedDtd(List<Object?> message) async {
  await dtd.DartToolingDaemon.startService(
    message[0] as List<String>,
    sendPort: message[1] as SendPort,
  );
}

void _configureHostedDtd() {
  hosted_dtd.embeddedDtdSpawner = (args, port, {onExit, onError}) =>
      Isolate.spawn(
        _linkedDtd,
        <Object?>[args, port],
        onExit: onExit,
        onError: onError,
      );
}

// These services run the very same linked dm program, with isolated stdio and
// process lifetime. No helper snapshot/executable is extracted or executed.
Future<int> runInternalTool(List<String> arguments) async {
  if (arguments.isEmpty) throw const FormatException('Missing internal tool');
  final args = arguments.skip(1).toList();
  if (arguments.first == 'aot-test-compile') return compileAotTest(args);
  _configureHostedDtd();
  // Services own their process lifetime. Keep bootstrap data available until
  // their last port/socket closes (a pending Future alone does not keep a VM alive).
  final resources = Resources.open();
  sdk.embeddedSdk = sdk.Sdk.forDirectory(resources.path('dart-sdk'));
  switch (arguments.first) {
    case 'analysis-server':
      Driver().start([
        if (!args.any(
          (a) =>
              a == '--sdk' ||
              a == '--dart-sdk' ||
              a.startsWith('--sdk=') ||
              a.startsWith('--dart-sdk='),
        ))
          '--sdk=${resources.path('dart-sdk')}',
        ...args,
      ]);
    case 'frontend-server':
      ResidentFrontendServer.embeddedOptions = (options) => [
        ...options,
        '--sdk-root=${resources.path('dart-sdk')}/',
        '--platform=${resources.path('platform/vm_platform_product.dill')}',
        '--no-support-mirrors',
        '-Ddart.vm.product=true',
      ];
      final code = await frontend.starter([
        ...args,
        '--platform=${resources.path('platform/vm_platform_product.dill')}',
        '--no-support-mirrors',
        '-Ddart.vm.product=true',
      ]);
      if (!args.any((a) => a.startsWith('--resident-info-file-name='))) {
        resources.close();
        return code;
      }
    case 'development-service':
      await runDartDevelopmentServiceFromCLI(args);
    case 'tooling-daemon':
      await dtd.DartToolingDaemon.startService(args);
    case 'mcp-server':
      final code = await DartMCPServer.run(args);
      resources.close();
      return code;
    default:
      resources.close();
      throw FormatException('Unknown internal tool: ${arguments.first}');
  }
  return await Completer<int>().future;
}

Future<int> runDartdevTool(
  String? command,
  List<String> arguments,
  Resources resources, {
  List<String> globals = const [],
  List<String> vmArgs = const [],
}) async {
  sdk.embeddedSdk = sdk.Sdk.forDirectory(resources.path('dart-sdk'));
  _configureHostedDtd();
  BuildCliSubcommand.embeddedBuilder = (request) =>
      buildCliBundle(request, resources);
  BuildCliSubcommand.embeddedTargetError = cliBundleTargetError;
  LspAnalysisServer.embeddedProcessFactory = (_, args) => Process.start(
    Platform.resolvedExecutable,
    ['internal', 'analysis-server', ...args.skip(1)],
  );
  final input = [...globals, if (command != null) command, ...arguments];
  final runVmArgs = [...vmArgs];
  final runner = _LinkedDartdevRunner(input, resources, runVmArgs);
  generate.embeddedFrontendServerStarter = (args, cwd) => Process.start(
    Platform.resolvedExecutable,
    ['internal', 'frontend-server', ...args.skip(1)],
    workingDirectory: cwd,
    mode: ProcessStartMode.detachedWithStdio,
    environment: VmInteropHandler.environmentOverrides,
  );
  ExecutableCompiler.embeddedCacheKey = 'dm-product-jit-v1';
  ExecutableCompiler.embeddedSkipCache = () => runVmArgs.any(
    (arg) =>
        arg.startsWith('-D') ||
        arg.startsWith('--define=') ||
        arg.contains('enable-asserts') ||
        arg.startsWith('--verbosity='),
  );
  ExecutableCompiler.embeddedProcessRunner = (_, args) => Process.run(
    Platform.resolvedExecutable,
    ['internal', 'frontend-server', ...args.skip(1)],
    environment: VmInteropHandler.environmentOverrides,
  );

  // dartdev requests that its VM host run the resolved user executable. Receive
  // that official protocol and enter our linked JIT after the command completes.
  List<dynamic>? execution;
  final drained = Completer<void>();
  final port = RawReceivePort((dynamic message) {
    if (message == null) {
      drained.complete();
      return;
    }
    final data = message as List<dynamic>;
    switch (data.first) {
      case 1:
      case 2:
        execution = data;
      case 3:
        if (data[1] != null) exitCode = data[1] as int;
      case 4:
        NativeCommands.setEnvironment(data[2] as String, data[3] as String?);
        (data[1] as SendPort).send(null);
    }
  });
  VmInteropHandler.initialize(port.sendPort);
  try {
    await VmInteropHandler.setEnvironmentVariable(
      'DART_ROOT',
      resources.path('dart-sdk'),
    );
    final code = await pub_platform.withPlatform(
      () async => await runner.run(input) ?? 0,
      platform: pub_platform.PlatformInfo.override(
        environment: {
          ...Platform.environment,
          'DART_ROOT': resources.path('dart-sdk'),
        },
      ),
    );
    if (code != 0) return code;
    // Drain the local VM-host message; help may finish without a program.
    port.sendPort.send(null);
    await drained.future;
    if (execution == null) return code;
    final data = execution!;
    port.close();
    final service = sdkServiceSnapshots[(data[1] as String).split('/').last];
    if (service != null) {
      final exec = data.first == 2;
      return await runInternalTool([
        service,
        ...(data[exec ? 5 : 4] as List).cast<String>(),
      ]);
    }
    final exec = data.first == 2;
    final packages = data[exec ? 3 : 2] as String?;
    resources.close();
    return await runDartProgram([
      // package:test enables assertions in its test isolates. Product JIT
      // must also enable them on the hosting isolate at VM startup.
      if (command == 'test') '--enable-asserts',
      ...runVmArgs,
      if (data[exec ? 4 : 3] == true) '--mark-main-isolate-as-system-isolate',
      if (packages != null) '--packages=$packages',
      if (exec && data[2] != null) '--script_uri_override=${data[2]}',
      if (exec && data[6] != null) '--delete_temp_dir_on_shutdown=${data[6]}',
      data[1] as String,
      ...(data[exec ? 5 : 4] as List).cast<String>(),
    ]);
  } on UsageException catch (error) {
    stderr.writeln(error);
    return 64;
  } finally {
    port.close();
    VmInteropHandler.initialize(null);
    LspAnalysisServer.embeddedProcessFactory = null;
    generate.embeddedFrontendServerStarter = null;
    ExecutableCompiler.embeddedProcessRunner = null;
    ExecutableCompiler.embeddedCacheKey = null;
    ExecutableCompiler.embeddedSkipCache = null;
    sdk.embeddedSdk = null;
    BuildCliSubcommand.embeddedBuilder = null;
    BuildCliSubcommand.embeddedTargetError = null;
    pub_http.globalHttpClient.close();
  }
}

// Keep the official global parser, help, telemetry lifecycle, and error handling.
// Only replace commands that need dm's linked compiler/runtime policy.
class _LinkedDartdevRunner extends DartdevRunner {
  final Resources resources;
  final List<String> runVmArgs;
  _LinkedDartdevRunner(List<String> args, this.resources, this.runVmArgs)
    : super(args, vmArgs: runVmArgs) {
    addCommand(_DirectScriptCommand());
  }

  @override
  ArgResults parse(Iterable<String> arguments) {
    final results = super.parse(arguments);
    final command = results.command?.name;
    if (command == null || command == 'compile') return results;
    final parser = commands[command]?.argParser;
    if (parser == null) return results;
    // The native SDK driver forwards packages to dartdev commands; experiments
    // also normally arrive via Platform.executableArguments in their host VM.
    final experiments = runVmArgs.where(
      (arg) =>
          (arg.startsWith('--packages=') &&
              parser.options.containsKey('packages')) ||
          (command != 'run' &&
              arg.startsWith('--enable-experiment=') &&
              parser.options.containsKey('enable-experiment')),
    );
    if (experiments.isEmpty) return results;
    final input = arguments.toList();
    final index = input.indexOf(command);
    return super.parse([
      ...input.take(index + 1),
      ...experiments,
      ...input.skip(index + 1),
    ]);
  }

  @override
  void addCommand(Command<int> command, {bool isDefault = false}) {
    if (command is CompileCommand) {
      command = _LinkedCompileCommand(resources, runVmArgs);
    } else if (command is RunCommand) {
      command = _LinkedRunCommand(verbose: verbose, vmArgs: runVmArgs);
    } else if (command is TestCommand) {
      command = TestCommand(); // Native Assets hooks remain disabled.
    }
    super.addCommand(command, isDefault: isDefault);
  }
}

// File shorthand still runs through dartdev's global lifecycle, but does not
// resolve package executable names or use the package command snapshot cache.
class _DirectScriptCommand extends Command<int> {
  @override
  String get name => '_dm-file';
  @override
  String get description => 'Run a Dart file.';
  @override
  void printUsage() => runner!.printUsage();
  @override
  bool get hidden => true;
  @override
  final ArgParser argParser = ArgParser.allowAnything();
  @override
  int run() {
    final args = argResults!.rest;
    VmInteropHandler.run(
      args.first,
      args.skip(1).toList(),
      useExecProcess: true,
    );
    return 0;
  }
}

class _LinkedCompileCommand extends Command<int> {
  final Resources resources;
  final List<String> vmArgs;
  _LinkedCompileCommand(this.resources, this.vmArgs) {
    for (final kind in [
      'exe',
      'aot-snapshot',
      'jit-snapshot',
      'kernel',
      'js',
      'wasm',
      'js-dev',
    ]) {
      addSubcommand(_LinkedCompileLeaf(kind, resources, vmArgs));
    }
  }
  @override
  String get name => 'compile';
  @override
  String get description => 'Compile Dart to various formats.';
  @override
  String get category => 'Project';
  @override
  Future<int> run() => runLinkedCompile(const [], resources);
}

class _LinkedCompileLeaf extends Command<int> {
  @override
  final String name;
  final Resources resources;
  final List<String> vmArgs;
  _LinkedCompileLeaf(this.name, this.resources, this.vmArgs);
  @override
  String get description => 'Compile Dart to $name.';
  @override
  bool get hidden => name == 'js-dev';
  @override
  final ArgParser argParser = ArgParser.allowAnything();
  @override
  void printUsage() {
    unawaited(runLinkedCompile([name, '--help'], resources));
  }

  @override
  Future<int> run() async {
    try {
      return await runLinkedCompile(
        [name, ...argResults!.rest],
        resources,
        vmArgs: [...vmArgs, if (globalResults!.flag('verbose')) '--verbose'],
      );
    } on FormatException catch (error) {
      stderr.writeln('dart: ${error.message}');
      return 64;
    }
  }
}

class _LinkedRunCommand extends RunCommand {
  final List<String> forwardedVmArgs;
  _LinkedRunCommand({required bool verbose, required List<String> vmArgs})
    : forwardedVmArgs = vmArgs,
      super(verbose: verbose, vmArgs: List.unmodifiable(vmArgs));

  @override
  List<String> get enabledExperiments => {
    ...super.enabledExperiments,
    for (final arg in vmArgs)
      if (arg.startsWith('--enable-experiment='))
        ...arg.substring('--enable-experiment='.length).split(','),
  }.toList();

  @override
  Future<int> run() async {
    final args = argResults!;
    const frontendOnly = {
      'help',
      'resident',
      'quiet',
      'resident-compiler-info-file',
      'resident-server-info-file',
      'eval',
      'package-constraint',
      'offline',
    };
    for (final option in args.options) {
      if (!args.wasParsed(option) || frontendOnly.contains(option)) continue;
      final value = args[option];
      if (value is List<String>) {
        forwardedVmArgs.addAll(value.map((v) => '--$option=$v'));
      } else if (value is bool) {
        forwardedVmArgs.add(value ? '--$option' : '--no-$option');
      } else {
        forwardedVmArgs.add('--$option=$value');
      }
    }
    try {
      validateRunVmOptions(forwardedVmArgs);
    } on FormatException catch (error) {
      stderr.writeln(error.message);
      return 64;
    }
    return await super.run();
  }
}
