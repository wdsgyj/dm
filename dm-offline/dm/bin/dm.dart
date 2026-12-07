import 'dart:io';

import 'package:dm/src/compiler.dart';
import 'package:dm/src/resources.dart';
import 'package:dm/src/frontend.dart';
import 'package:dm/src/dart_cli.dart';
import 'package:dm/src/dart_run.dart';
import 'package:dm/src/dartdev_tools.dart';
import 'package:dm/src/web_compilers.dart';
import 'package:dm/src/aot_test.dart';
import 'package:dm/src/project_commands.dart';
import 'package:dm/src/symbolize.dart';

Future<void> main(List<String> args) async {
  Resources? resources;
  try {
    if (args.isEmpty || args.first == '--help' || args.first == '-h') {
      stdout.writeln(
        'dm <tool> <tool arguments>\n'
        '  dart, dartvm, dartaotruntime, gen_kernel, gen_snapshot, dart2js, dart2wasm, wasm-opt\n'
        'dm run <command> <command arguments>\n'
        '  dmr is shorthand for dm run; use dmr --help for project commands.',
      );
      return;
    }
    if (args.first == '--version') {
      stdout.writeln('dm 0.2.0 / Dart 3.14.2 / ABI 8');
      return;
    }
    final arguments = args.skip(1).toList();
    switch (args.first) {
      case 'dart':
        exitCode = await runDartCli(arguments);
      case 'internal':
        exitCode = await runInternalTool(arguments);
      case '_dart-service':
        // The native host has already applied the original runner options.
        // Keep the enclosing dart CLI's diagnostic/exit policy after execv.
        try {
          exitCode = await runInternalTool(arguments);
        } on FormatException catch (error) {
          stderr.writeln('dart: ${error.message}');
          exitCode = 64;
        }
      case 'dartvm':
        exitCode = await runDartProgram(arguments);
      case 'gen_kernel':
        exitCode = await runGenKernel(arguments);
      case 'dart2js':
        resources = Resources.open();
        exitCode = await compileJs(arguments, resources);
      case 'dart2wasm':
        resources = Resources.open();
        exitCode = await compileWasm(arguments, resources);
      case 'run':
        if (arguments.isEmpty ||
            ['--help', '-h'].contains(arguments.first) ||
            (arguments.length == 1 && arguments.first == 'help')) {
          stdout.writeln(
            'dmr <command> <options>  (equivalent to dm run <command> <options>)\n'
            '  build (b)         Build a combined AOT/runtime static library or executable.\n'
            '  test (t)          Compile package:test suites to AOT executables and run them.\n'
            '  gen_snapshot (g)  Select an embedded AOT backend; use --help for selectors.\n'
            '  analyze (a)       Equivalent to dart analyze; forwards all options.\n'
            '  format (f)        Equivalent to dart format; forwards all options.\n'
            '  symbolize         Restore Dart AOT stacks using matching DWARF symbols.\n'
            'dmr help <command>  Show command help; short names are accepted.\n'
            'dmr build -C . -target <target> -o <directory> [-buildmode exe|c-archive]',
          );
          return;
        }
        if (arguments.first == 'help') {
          if (arguments.length != 2) {
            throw const FormatException(
              'Usage: dmr help [build|test|gen_snapshot|analyze|format|symbolize]',
            );
          }
          switch (projectCommand(arguments[1])) {
            case 'build':
              stdout.writeln(buildUsage);
            case 'test':
              stdout.writeln(aotTestUsage);
            case 'symbolize':
              stdout.writeln(symbolizeUsage);
            case 'analyze':
            case 'format':
              exitCode = await runDartCli([
                'help',
                projectCommand(arguments[1]),
              ]);
            default:
              throw FormatException(
                'Unknown dmr command: ${arguments[1]}. Use dmr help.',
              );
          }
          return;
        }
        final command = projectCommand(arguments.first);
        if (command == 'symbolize') {
          exitCode = await runSymbolize(arguments.skip(1).toList());
          return;
        }
        if (command == 'analyze' || command == 'format') {
          exitCode = await runDartCli([command, ...arguments.skip(1)]);
          return;
        }
        if (command == 'test') {
          exitCode = await runAotTests(arguments.skip(1).toList());
          return;
        }
        if (command != 'build') {
          throw FormatException(
            'Unknown dmr command: ${arguments.first}. Use dmr --help.',
          );
        }
        final options = parseBuildOptions(arguments.skip(1));
        if (options['help']) {
          stdout.writeln(buildUsage);
          return;
        }
        resources = Resources.open(development: options['sdk']);
        final compiler = Compiler(options, resources);
        await compiler.initialize();
        await compiler.compile();
      default:
        throw FormatException(
          'Unknown tool: ${args.first}. Use dm --help; project commands use dmr.',
        );
    }
  } catch (error, stack) {
    stderr.writeln('dm: $error');
    if (Platform.environment['DM_STACKTRACE'] == '1') stderr.writeln(stack);
    exitCode = 1;
  } finally {
    resources?.close();
  }
}
