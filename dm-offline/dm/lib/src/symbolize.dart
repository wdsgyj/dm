import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:native_stack_traces/native_stack_traces.dart';
import 'package:path/path.dart' as p;

import 'dart_symbols.dart';

ArgParser _parser() => ArgParser()
  ..addOption(
    'd',
    help: 'Dart .dmsym symbol bundle from the same build (required).',
  )
  ..addOption('i', help: 'UTF-8 stack/log file; omitted or - reads stdin.')
  ..addOption(
    'text',
    help: 'Stack/log text passed directly; excludes -i and positional input.',
  )
  ..addOption(
    'o',
    help: 'Output file; omitted or - writes stdout. Replaces on success.',
  )
  ..addFlag(
    'internal-frames',
    negatable: false,
    help: 'Include Dart VM internal frames.',
  )
  ..addFlag(
    'v',
    negatable: false,
    help: 'Write input, output and decoding details to stderr.',
  )
  ..addFlag('help', negatable: false, help: 'Show help (-h also works).');

String get symbolizeUsage =>
    '''Usage: dmr symbolize -d <file.dmsym> [options] [stack-file|-]

Restore Dart AOT address stacks using debug information from the same build.
${_parser().usage.replaceAllMapped(RegExp(r'--(?=[A-Za-z])'), (_) => '-')}

Input: use -i, one positional file, -text, or stdin by default. These are exclusive.
Output: stdout by default; -o creates parent directories and replaces the file
only after successful decoding. Input and debug files cannot be overwritten.
Ordinary log lines and unresolved frames pass through. Output uses UTF-8 and LF.
Keep the complete stack header; it supplies architecture and address bases.
Bundle version, contents and checksums are validated before reading input.
Build IDs are checked when available. Symbols must still match the exact build.
The .dmsym bundle contains DWARF and an optional obfuscation map; raw files
are not accepted. This does not decode native C/C++ crashes.

Examples:
  dmr symbolize -d app.dmsym -i crash.log -o restored.log
  dmr symbolize -d app.dmsym crash.log
  cat crash.log | dmr symbolize -d app.dmsym
  dmr symbolize -d app.dmsym -text '<stack text>'
''';

ArgResults _parse(List<String> arguments) {
  final parser = _parser();
  final normalized = <String>[];
  final seenValues = <String>{};
  for (var i = 0; i < arguments.length; i++) {
    final arg = arguments[i];
    if (arg == '--') {
      normalized.addAll(arguments.skip(i));
      break;
    }
    if (arg == '-' || !arg.startsWith('-')) {
      normalized.add(arg);
      continue;
    }
    if (arg.startsWith('--')) {
      throw FormatException('Use single-dash options: $arg');
    }
    final equal = arg.indexOf('=');
    var name = arg.substring(1, equal < 0 ? arg.length : equal);
    if (name == 'h') name = 'help';
    final option = parser.options[name];
    if (option == null) throw FormatException('Unknown option: $arg');
    if (option.isFlag) {
      if (equal >= 0)
        throw FormatException('Flag -$name does not take a value');
      normalized.add('--$name');
    } else {
      final String value;
      if (equal >= 0) {
        value = arg.substring(equal + 1);
      } else {
        if (++i == arguments.length)
          throw FormatException('Missing value for -$name');
        value = arguments[i];
      }
      if (value.isEmpty && name != 'text')
        throw FormatException('Empty value for -$name');
      if (!seenValues.add(name)) {
        throw FormatException('Option -$name may only be specified once');
      }
      // Keep values separate: package:args' long-option regex does not match
      // newlines in --name=value, while direct stack text is often multiline.
      normalized.addAll(['--$name', value]);
    }
  }
  final args = parser.parse(normalized);
  if (args['help']) return args;
  if (args['d'] == null)
    throw const FormatException('Missing required -d <file.dmsym>');
  if (args.rest.length > 1)
    throw const FormatException('Expected at most one input file');
  final sources =
      (args.wasParsed('i') ? 1 : 0) +
      (args.wasParsed('text') ? 1 : 0) +
      (args.rest.isNotEmpty ? 1 : 0);
  if (sources > 1)
    throw const FormatException(
      'Use only one input: -i, -text, or a positional file',
    );
  return args;
}

bool _sameFile(String a, String b) =>
    p.equals(p.canonicalize(a), p.canonicalize(b)) ||
    (File(a).existsSync() &&
        File(b).existsSync() &&
        FileSystemEntity.identicalSync(
          File(a).resolveSymbolicLinksSync(),
          File(b).resolveSymbolicLinksSync(),
        ));

// The upstream decoder preserves unknown lines. Check available root build IDs
// before passing frames to it so an identified mismatch cannot look successful.
Stream<String> _checkedLines(Stream<String> lines, Dwarf dwarf) async* {
  final header = StackTraceHeader();
  await for (final line in lines) {
    if (header.tryParseHeaderLine(line, lossy: true)) {
      final expected = dwarf.buildId(header.architecture);
      if (header.buildId != null &&
          expected != null &&
          header.buildId != expected) {
        throw FormatException(
          'Stack build ID ${header.buildId} does not match symbols $expected',
        );
      }
    }
    yield line;
  }
}

Future<int> runSymbolize(List<String> arguments) async {
  final ArgResults args;
  try {
    args = _parse(arguments);
  } on FormatException catch (error) {
    stderr.writeln('dmr symbolize: ${error.message}\n$symbolizeUsage');
    return 64;
  }
  if (args['help']) {
    stdout.writeln(symbolizeUsage);
    return 0;
  }
  Directory? temporary;
  IOSink? fileSink;
  try {
    final debug = File(args['d']).absolute.path;
    final input =
        args['i'] as String? ?? (args.rest.isEmpty ? '-' : args.rest.single);
    final output = args['o'] as String? ?? '-';
    if (output != '-' &&
        (_sameFile(output, debug) ||
            (!args.wasParsed('text') &&
                input != '-' &&
                _sameFile(output, input)))) {
      throw const FormatException(
        'Output must differ from input and debug files',
      );
    }
    final bundle = DartSymbolBundle.fromFile(debug);
    final dwarf = bundle.dwarf;
    // Validate file input before creating an output directory or temporary file.
    if (!args.wasParsed('text') && input != '-' && !File(input).existsSync()) {
      throw FileSystemException('Input file does not exist', input);
    }
    final Stream<List<int>> bytes = args.wasParsed('text')
        ? Stream.value(utf8.encode(args['text'] as String))
        : input == '-'
        ? stdin
        : File(input).openRead();
    final lines =
        _checkedLines(
          bytes.transform(utf8.decoder).transform(const LineSplitter()),
          dwarf,
        ).transform(
          DwarfStackTraceDecoder(
            dwarf,
            includeInternalFrames: args['internal-frames'],
          ),
        );
    final IOSink sink;
    File? staged;
    if (output == '-') {
      sink = stdout;
    } else {
      final target = File(output).absolute;
      if (Directory(target.path).existsSync())
        throw FileSystemException('Output is a directory', output);
      target.parent.createSync(recursive: true);
      temporary = target.parent.createTempSync('dmr-symbolize-');
      staged = File(p.join(temporary.path, 'output.txt'));
      sink = fileSink = staged.openWrite();
    }
    if (args['v']) {
      stderr.writeln(
        'dmr symbolize: debug=$debug\n'
        '  input=${args.wasParsed('text')
            ? 'inline text'
            : input == '-'
            ? 'stdin'
            : File(input).absolute.path}\n'
        '  output=${output == '-' ? 'stdout' : File(output).absolute.path}\n'
        '  internal-frames=${args['internal-frames']}\n'
        '  target=${bundle.manifest['target']} mode=${bundle.manifest['runtime_mode']}\n'
        '  program=${bundle.manifest['program_id']} obfuscate=${bundle.manifest['obfuscate']}',
      );
    }
    await sink.addStream(
      lines.map((line) => '$line\n').transform(utf8.encoder),
    );
    await sink.flush();
    if (fileSink != null) {
      await fileSink.close();
      fileSink = null;
      staged!.renameSync(File(output).absolute.path);
    }
    return 0;
  } catch (error) {
    stderr.writeln('dmr symbolize: $error');
    return 1;
  } finally {
    if (fileSink != null) {
      try {
        await fileSink.close();
      } catch (_) {
        /* Preserve the decoding error. */
      }
    }
    temporary?.deleteSync(recursive: true);
  }
}
