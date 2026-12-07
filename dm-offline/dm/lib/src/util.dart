import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

String hashFile(String path) =>
    sha256.convert(File(path).readAsBytesSync()).toString();

String hashBytes(List<int> bytes) => sha256.convert(bytes).toString();

void saveJson(String path, Object? data) => File(path)
    .writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(data)}\n');

Map<String, dynamic> readJson(String path) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;

Never fail(String message) => throw FormatException(message);

String quote(String text) => jsonEncode(text).replaceAll(r'$', r'\$');

void requireKeys(Map map, Set<String> allowed, String context) {
  for (final key in map.keys) {
    if (!allowed.contains(key)) fail('$context: unknown key $key');
  }
}

final publicIdentifier = RegExp(r'^[A-Za-z][A-Za-z0-9_]*$');

String identifier(Object? value, String context) {
  if (value is! String || !publicIdentifier.hasMatch(value))
    fail('$context must be a public Dart identifier');
  return value;
}

String filename(Object? value, String context) {
  if (value is! String ||
      !RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.-]*$').hasMatch(value) ||
      value == '..')
    fail('$context must be a filename');
  return value;
}

class Runner {
  final String logs;
  final List<List<String>> commands = [];
  final bool verbose;

  Runner(this.logs, {this.verbose = false}) {
    Directory(logs).createSync(recursive: true);
  }

  Future<String> run(
    List<String> command,
    String name, {
    String? cwd,
    String? input,
    bool logStdout = true,
  }) async {
    commands.add(command);
    final watch = Stopwatch()..start();
    if (verbose)
      stderr.writeln(
        '[$name] cwd=${jsonEncode(cwd ?? Directory.current.path)} argv=${jsonEncode(command)}',
      );
    final process = await Process.start(
      command.first,
      command.skip(1).toList(),
      workingDirectory: cwd,
    );
    final out = process.stdout.transform(utf8.decoder).map((chunk) {
      if (verbose && logStdout) stderr.write(chunk);
      return chunk;
    }).join();
    final err = process.stderr.transform(utf8.decoder).map((chunk) {
      if (verbose) stderr.write(chunk);
      return chunk;
    }).join();
    if (input != null) process.stdin.write(input);
    await process.stdin.close();
    final code = await process.exitCode;
    final stdoutText = await out, stderrText = await err;
    final text = '$stdoutText$stderrText';
    // Analysis callers persist structured stdout separately. Keep diagnostics
    // here without duplicating potentially large maps or symbol tables.
    File(p.join(logs, name)).writeAsStringSync(
      logStdout ? text : '[stdout captured by caller]\n$stderrText',
    );
    if (verbose)
      stderr.writeln(
        '[$name] exit=$code elapsed=${watch.elapsedMilliseconds}ms',
      );
    if (code != 0)
      throw ProcessException(
        command.first,
        command.skip(1).toList(),
        '$name (exit $code):\n$text',
        code,
      );
    return logStdout ? text : stdoutText;
  }

  Future<int> stage(
    String name,
    List<String> arguments,
    Future<int> Function() run, {
    Map<String, dynamic> extra = const {},
  }) async {
    final watch = Stopwatch()..start();
    if (verbose)
      stderr.writeln('[$name] ${jsonEncode({...extra, 'argv': arguments})}');
    try {
      final code = await run();
      if (verbose)
        stderr.writeln(
          '[$name] exit=$code elapsed=${watch.elapsedMilliseconds}ms',
        );
      return code;
    } catch (error) {
      if (verbose)
        stderr.writeln(
          '[$name] failed after ${watch.elapsedMilliseconds}ms: $error',
        );
      rethrow;
    }
  }
}

/// A filesystem basename, allowing ordinary Unicode/spaces without traversal.
String artifactFilename(String value) {
  if (value.isEmpty ||
      value == '.' ||
      value == '..' ||
      value.contains('/') ||
      value.contains('\u0000'))
    fail('Invalid artifact filename: $value');
  return value;
}
