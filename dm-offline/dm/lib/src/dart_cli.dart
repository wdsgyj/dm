import 'dart:io';

import 'dartdev_tools.dart';
import 'resources.dart';
import 'tool_wrappers.dart';
import 'web_compilers.dart';
import 'native_commands.dart';
import 'compile_exe.dart';
import 'compile_snapshots.dart';

// VM flags precede the command; dartdev owns globals and command options.
Future<int> runDartCli(List<String> arguments) async {
  final args = <String>[];
  final vmArgs = <String>[];
  final globals = {
    '-v',
    '--verbose',
    '--diagnostics',
    '--analytics',
    '--no-analytics',
    '--suppress-analytics',
    '--enable-analytics',
    '--disable-analytics',
    '--disable-telemetry',
    '-h',
    '--help',
  };
  var i = 0;
  while (i < arguments.length && arguments[i].startsWith('-')) {
    var arg = arguments[i++];
    if (arg == '--') break;
    if (arg == '--version') {
      return NativeCommands.call('dm_dartvm_main', ['dart', '--version']);
    }
    if (globals.contains(arg)) {
      // The native Dart driver treats this as a persistent opt-out alias.
      args.add(arg == '--disable-telemetry' ? '--disable-analytics' : arg);
    } else {
      if ([
        '--packages',
        '--define',
        '--enable-experiment',
        '--verbosity',
      ].contains(arg)) {
        if (i == arguments.length) {
          stderr.writeln('Missing value for $arg');
          return 64;
        }
        arg = '$arg=${arguments[i++]}';
      }
      // Unknown Dart globals must go through the official parser. VM options
      // remain unrestricted for a program/run invocation and are validated by
      // the linked VM there.
      final nextCommand = arguments
          .skip(i)
          .firstWhere((s) => !s.startsWith('-'), orElse: () => '');
      if (nextCommand != 'run' &&
          !nextCommand.endsWith('.dart') &&
          !nextCommand.endsWith('.dill') &&
          !File(nextCommand).existsSync() &&
          !nextCommand.startsWith('data:') &&
          !arg.startsWith('-D') &&
          ![
            '--define=',
            '--packages=',
            '--enable-experiment=',
            '--verbosity=',
          ].any(arg.startsWith) &&
          !arg.contains('enable-asserts')) {
        args.add(arg);
      } else {
        vmArgs.add(arg);
      }
    }
  }
  final rest = arguments.skip(i).toList();
  if (rest.length >= 2 && rest.first == 'help' && rest[1] == 'compile') {
    rest
      ..removeAt(0)
      ..add('--help');
  }
  final resources = Resources.open();
  try {
    if (rest.isNotEmpty) {
      final service = sdkServiceForPath(rest.first, resources.path('dart-sdk'));
      if (service != null)
        return await runInternalTool([service, ...rest.skip(1)]);
      if (rest.first.endsWith('.dart') ||
          rest.first.endsWith('.dill') ||
          rest.first.startsWith('data:') ||
          File(rest.first).existsSync()) {
        // Direct script invocation has VM semantics, without package resolution.
        return await runDartdevTool(
          '_dm-file',
          rest,
          resources,
          globals: args,
          vmArgs: vmArgs,
        );
      }
    }
    return await runDartdevTool(
      rest.isEmpty ? null : rest.first,
      rest.skip(1).toList(),
      resources,
      globals: args,
      vmArgs: vmArgs,
    );
  } on FormatException catch (error) {
    stderr.writeln('dart: ${error.message}');
    return 64;
  } finally {
    resources.close();
  }
}

Future<int> runLinkedCompile(
  List<String> rest,
  Resources resources, {
  List<String> vmArgs = const [],
}) async {
  final flags = vmArgs
      .where(
        (arg) =>
            arg == '-v' ||
            arg == '--verbose' ||
            arg.startsWith('--enable-experiment='),
      )
      .toList();
  if (rest.isEmpty || ['-h', '--help'].contains(rest.first)) {
    stdout.writeln(
      'Compile Dart to various formats.\n\nUsage: dart compile <subcommand> [arguments]\n'
      '  exe           Self-contained executable.\n'
      '  aot-snapshot  AOT snapshot for dartaotruntime.\n'
      '  jit-snapshot  Trained JIT snapshot.\n'
      '  kernel        Kernel snapshot.\n'
      '  js            JavaScript.\n'
      '  wasm          WebAssembly.\n'
      'Use dart compile <subcommand> --help for options.',
    );
    if (rest.isEmpty) stderr.writeln('Missing subcommand for "dart compile".');
    return rest.isEmpty ? 64 : 0;
  }
  final args = [...flags, ...rest.skip(1)];
  switch (rest.first) {
    case 'exe':
      return await compileExeCli(args, resources);
    case 'aot-snapshot':
      return await compileExeCli(args, resources, snapshot: true);
    case 'kernel':
      return await compileKernelCli(args, resources);
    case 'jit-snapshot':
      return await compileKernelCli(args, resources, jit: true);
    case 'js':
      return await compileJs(args, resources);
    case 'js-dev':
      return await compileDdc(args, resources);
    case 'wasm':
      return await compileWasmCli(args, resources);
    default:
      throw FormatException('Unknown compile subcommand: ${rest.first}');
  }
}
