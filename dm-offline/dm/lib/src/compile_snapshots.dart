import 'dart:io';

String compileOutput(String input, String extension) =>
    '${input.endsWith('.dart') ? input.substring(0, input.length - 5) : input}.$extension';

bool writableCompileOutput(String output) {
  final file = File(output);
  final exists = file.existsSync();
  try {
    final handle = file.openSync(mode: FileMode.append);
    handle.closeSync();
    if (!exists) file.deleteSync();
    return true;
  } on FileSystemException {
    stderr.writeln('Unable to open file $output for writing snapshot.');
    return false;
  }
}
