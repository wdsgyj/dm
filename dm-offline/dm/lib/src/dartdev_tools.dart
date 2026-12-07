import 'package:dartdev/src/core.dart' show runProcess;
import 'package:dap_adapters/dap_adapters.dart' show DartDebugAdapter;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:args/command_runner.dart';
import 'package:dartdev/dartdev.dart';
import 'package:dartdev/src/commands/compile.dart';
import 'package:dartdev/src/commands/run.dart';
import 'package:dartdev/src/executable_compiler.dart';
import 'package:dartdev/src/generate_kernel.dart' as generate;
import 'package:frontend_server/src/resident_frontend_server.dart';
import 'package:analysis_server/src/server/driver.dart' show Driver;
import 'package:dart2native/sdk.dart' as sdk;
import 'package:dart2native/dart2native.dart' as native_compiler;
import 'package:dartdev/src/commands/build.dart';
import 'package:dds/src/dds_cli_entrypoint.dart';
import 'package:dds/src/devtools/dtd.dart' as hosted_dtd;
import 'package:dtd_impl/dtd.dart' as dtd;
import 'package:dart_mcp_server/dart_mcp_server.dart';
import 'package:dartdev/src/lsp_analysis_server.dart';
import 'package:dartdev/src/vm_interop_handler.dart';
import 'package:frontend_server/starter.dart' as frontend;
import 'package:pub/src/platform_info.dart' as pub_platform;
import 'package:pub/src/http.dart' as pub_http;

import 'dart_run.dart';
import 'compile_exe.dart';
import 'web_compilers.dart';

import 'package:dartdev/src/experiments.dart';
import 'package:dartdev/src/core.dart' show DartDevCommand;

import 'native_commands.dart';
import 'resources.dart';
import 'tool_wrappers.dart';
import 'cli_bundles.dart';
import 'original_targets.dart';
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
  DartDebugAdapter.embeddedExecutableArguments = const ['dart'];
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
      // Only relocate SDK discovery for the linked/bundled executable. The
      // original service owns platform, mirrors, defines and option precedence.
      ResidentFrontendServer.embeddedSdkRoot = Directory(
        resources.path('dart-sdk'),
      ).uri;
      final code = await frontend.starter([
        if (!args.any(
          (arg) => arg == '--sdk-root' || arg.startsWith('--sdk-root='),
        ))
          '--sdk-root=${resources.path('dart-sdk')}/',
        ...args,
      ]);
      if (!args.any(
        (a) =>
            a == '--resident-info-file-name' ||
            a.startsWith('--resident-info-file-name='),
      )) {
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
  DartDebugAdapter.embeddedExecutableArguments = const ['dart'];
  BuildCliSubcommand.embeddedBuilder = (request) =>
      buildCliBundle(request, resources);
  BuildCliSubcommand.embeddedTargetError = (target, sanitizer) =>
      originalTargetError(resources, target, sanitizer);
  LspAnalysisServer.embeddedProcessFactory = (_, args) =>
      Process.start(Platform.resolvedExecutable, ['dartaotruntime', ...args]);
  final input = [...globals, if (command != null) command, ...arguments];
  final runVmArgs = [...vmArgs];
  final runner = _LinkedDartdevRunner(input, resources, runVmArgs);
  native_compiler.embeddedKernelProcessRunner = (_, args) => Process.run(
    File(Platform.resolvedExecutable).resolveSymbolicLinksSync(),
    ['gen_kernel', ...args.skip(1)],
  );
  generate.embeddedFrontendServerStarter = (args, cwd) => Process.start(
    Platform.resolvedExecutable,
    ['dartaotruntime', ...args],
    workingDirectory: cwd,
    mode: ProcessStartMode.detachedWithStdio,
    environment: VmInteropHandler.environmentOverrides,
  );
  CompileJitSnapshotCommand.embeddedRunner = (args) => runProcess([
    File(Platform.resolvedExecutable).resolveSymbolicLinksSync(),
    'dartvm',
    ...args,
  ]);
  ExecutableCompiler.embeddedCacheKey = 'dm-linked-jit-v3';
  ExecutableCompiler.embeddedSkipCache = () => runVmArgs.any(
    (arg) =>
        arg.startsWith('-D') ||
        arg.startsWith('--define=') ||
        arg.contains('enable-asserts') ||
        arg.startsWith('--verbosity='),
  );
  ExecutableCompiler.embeddedProcessRunner = (_, args) => Process.run(
    Platform.resolvedExecutable,
    ['dartaotruntime', ...args],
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
          'DART_ROOT':
              Platform.environment['DART_ROOT'] ?? resources.path('dart-sdk'),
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
    final service = sdkServiceForPath(
      data[1] as String,
      resources.path('dart-sdk'),
    );
    if (service != null) {
      final exec = data.first == 2;
      final packages = data[exec ? 3 : 2] as String?;
      resources.close();
      NativeCommands.replaceProcess([
        '_dart-service',
        ...runVmArgs,
        if (data[exec ? 4 : 3] == true) '--mark-main-isolate-as-system-isolate',
        if (packages != null) '--packages=$packages',
        if (exec && data[2] != null) '--script_uri_override=${data[2]}',
        if (exec && data[6] != null) '--delete_temp_dir_on_shutdown=${data[6]}',
        data[1] as String,
        ...(data[exec ? 5 : 4] as List).cast<String>(),
      ]);
    }
    final exec = data.first == 2;
    final packages = data[exec ? 3 : 2] as String?;
    resources.close();
    return await runDartProgram([
      // package:test enables assertions in its test isolates; enable them
      // on the hosting isolate at VM startup as well.
      if (runner.parse(input).command?.name == 'test') '--enable-asserts',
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
    native_compiler.embeddedKernelProcessRunner = null;
    CompileJitSnapshotCommand.embeddedRunner = null;
    DartDebugAdapter.embeddedExecutableArguments = const [];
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
    : super(args, vmArgs: runVmArgs);

  @override
  void addCommand(Command<int> command, {bool isDefault = false}) {
    if (command is CompileCommand) {
      command = _LinkedCompileCommand(resources, runVmArgs, verbose: verbose);
    } else if (command is RunCommand) {
      command = _LinkedRunCommand(
        verbose: verbose,
        vmArgs: runVmArgs,
        nativeAssetsExperimentEnabled: command.nativeAssetsExperimentEnabled,
        dataAssetsExperimentEnabled: command.dataAssetsExperimentEnabled,
      );
    }
    super.addCommand(command, isDefault: isDefault);
  }
}

// Reuse upstream command metadata, parsers, help and usage errors. Only the
// execution boundary differs: all compilers and backends come from this dm SDK.
class _LinkedCompileCommand extends CompileCommand {
  final Resources resources;
  final List<String> vmArgs;
  final bool helpVerbose;

  _LinkedCompileCommand(this.resources, this.vmArgs, {required bool verbose})
    : helpVerbose = verbose,
      super(verbose: verbose);

  @override
  void addSubcommand(Command<int> command, {bool isDefault = false}) {
    // CompileCommand constructs its children through this method. Replace each
    // child before registration, keeping its original parser and metadata.
    if (command is CompileJSCommand) {
      command = _LinkedCompileJs(resources, verbose: helpVerbose);
    } else if (command is CompileDDCCommand) {
      command = _LinkedCompileDdc(resources, verbose: helpVerbose);
    } else if (command is CompileWasmCommand) {
      command = _LinkedCompileWasm(resources, verbose: helpVerbose);
    } else if (command is CompileNativeCommand) {
      command = _LinkedCompileNative(
        command,
        resources,
        nativeAssetsEnabled(parseVmEnabledExperiments(vmArgs)),
        verbose: helpVerbose,
      );
    }
    super.addSubcommand(command, isDefault: isDefault);
  }
}

class _LinkedCompileJs extends CompileJSCommand {
  final Resources resources;

  _LinkedCompileJs(this.resources, {required bool verbose})
    : super(verbose: verbose);

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.any(
          (e) => e == '--recorded-uses' || e.startsWith('--recorded-uses='),
        ) &&
        !recordUseEnabled(args.enabledExperiments)) {
      usageException(
        'The --recorded-uses option requires the '
        '--enable-experiment=record-use experiment.',
      );
    }
    return compileJs(args.rest, resources, dartCli: true);
  }
}

class _LinkedCompileDdc extends CompileDDCCommand {
  final Resources resources;

  _LinkedCompileDdc(this.resources, {required bool verbose})
    : super(verbose: verbose);

  @override
  Future<int> run() => compileDdc(argResults!.rest, resources);
}

class _LinkedCompileWasm extends CompileWasmCommand {
  final Resources resources;

  _LinkedCompileWasm(this.resources, {required bool verbose})
    : super(verbose: verbose);

  @override
  Future<int> run() {
    handleRecordedUses(argResults!);
    return compileWasmCli(
      argResults!,
      resources,
      verbose: verbose,
      usageError: usageException,
    );
  }
}

class _LinkedCompileNative extends CompileNativeCommand {
  final Resources resources;

  _LinkedCompileNative(
    CompileNativeCommand command,
    this.resources,
    bool assets, {
    required bool verbose,
  }) : super(
         verbose: verbose,
         commandName: command.commandName,
         format: command.format,
         help: command.help,
         nativeAssetsExperimentEnabled: assets,
       );

  @override
  Future<int> run() {
    handleRecordedUses(argResults!);
    return compileExeCli(
      argResults!,
      resources,
      snapshot: commandName == CompileNativeCommand.aotSnapshotCmdName,
      verbose: verbose,
      usageError: usageException,
      nativeAssetsExperimentEnabled: nativeAssetsExperimentEnabled,
    );
  }
}

class _LinkedRunCommand extends RunCommand {
  _LinkedRunCommand({
    required bool verbose,
    required List<String> vmArgs,
    required bool nativeAssetsExperimentEnabled,
    required bool dataAssetsExperimentEnabled,
  }) : super(
         verbose: verbose,
         vmArgs: List.unmodifiable(vmArgs),
         nativeAssetsExperimentEnabled: nativeAssetsExperimentEnabled,
         dataAssetsExperimentEnabled: dataAssetsExperimentEnabled,
       );

  @override
  List<String> get enabledExperiments => {
    ...super.enabledExperiments,
    for (final arg in vmArgs)
      if (arg.startsWith('--enable-experiment='))
        ...arg.substring('--enable-experiment='.length).split(','),
  }.toList();
}
