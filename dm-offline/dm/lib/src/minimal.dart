// Bootstrap compiler: no Pub, analyzer, JIT VM, web compiler or mobile backend.
import 'dart:io';

import 'compiler.dart';
import 'frontend.dart';
import 'resources.dart';

Future<void> main(List<String> raw) async {
  Resources? resources;
  try {
    if (raw.isEmpty || raw.first == '--help' || raw.first == '-h') {
      stdout.writeln(
        'dm bootstrap / Dart 3.14.2\n'
        'dm run build -C . -target macos-arm64 -o <directory>\n'
        '  macOS arm64, release AOT only; -sdk selects full build data.\n'
        'dm gen_kernel <options>\ndm gen_snapshot <original options>\n'
        'dm run gen_snapshot [--target=macos-arm64] [--runtime-mode=release] <options>',
      );
      return;
    }
    if (raw.first == '--version') {
      stdout.writeln('dm 0.2.0 bootstrap / Dart 3.14.2 / ABI 8');
      return;
    }
    if (raw.first == 'gen_kernel') {
      exitCode = await runGenKernel(raw.skip(1).toList());
      return;
    }
    // gen_snapshot's native CLI is dispatched before this Dart entry point.
    if (raw.length < 2 || raw[0] != 'run' || raw[1] != 'build') {
      throw FormatException(
        'Bootstrap dm supports dm run build and gen_kernel only',
      );
    }
    final args = parseBuildOptions(raw.skip(2));
    if (args['help']) {
      stdout.writeln(buildUsage);
      return;
    }
    if (args['target'] != 'macos-arm64' ||
        args['mode'] != 'release' ||
        args['buildmode'] != 'exe') {
      throw FormatException(
        'Bootstrap dm requires macos-arm64/release -buildmode exe',
      );
    }
    resources = Resources.open(development: args['sdk']);
    final compiler = Compiler(args, resources);
    await compiler.initialize();
    await compiler.compile();
  } catch (error, stack) {
    stderr.writeln('dm bootstrap: $error');
    if (Platform.environment['DM_STACKTRACE'] == '1') stderr.writeln(stack);
    exitCode = 1;
  } finally {
    resources?.close();
  }
}
