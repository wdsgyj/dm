import 'dart:io';

import 'dartdev_tools.dart';
import 'resources.dart';
import 'tool_wrappers.dart';
import 'native_commands.dart';
import 'original_dart_arguments.dart';

Future<int> runDartCli(List<String> arguments) async {
  final parsed = OriginalDartArguments(arguments);
  for (final message in parsed.diagnostics) stderr.writeln(message);
  if (parsed.native) {
    if (parsed.error != null) stderr.writeln(parsed.error);
    // Native help/version are terminal only when the original driver says so.
    // In particular, --version before a command must not swallow that command.
    final flags = parsed.help
        ? ['--help', if (parsed.verbose) '--verbose']
        : ['--version'];
    if (parsed.help || parsed.version) {
      NativeCommands.replaceProcess(['dartvm', ...flags]);
    }
    final child = await Process.start(
      File(Platform.resolvedExecutable).resolveSymbolicLinksSync(),
      ['dartvm', '--help', if (parsed.verbose) '--verbose'],
      mode: ProcessStartMode.inheritStdio,
    );
    await child.exitCode;
    return 255;
  }
  final resources = Resources.open();
  try {
    if (parsed.direct) {
      // Bypass Dartdev for real files and recognized URIs, preserving *all*
      // native flags, spelling, argv boundaries and the caller's environment.
      final script = arguments
          .skipWhile((s) => s.startsWith('-') && s.length > 1)
          .first;
      final service = sdkServiceForPath(script, resources.path('dart-sdk'));
      resources.close();
      NativeCommands.replaceProcess([
        service != null ? '_dart-service' : 'dartvm',
        ...arguments,
      ]);
    }
    return await runDartdevTool(
      null,
      parsed.dartdev,
      resources,
      vmArgs: parsed.vm,
    );
  } on FormatException catch (error) {
    stderr.writeln('dart: ${error.message}');
    return 64;
  } finally {
    resources.close();
  }
}
