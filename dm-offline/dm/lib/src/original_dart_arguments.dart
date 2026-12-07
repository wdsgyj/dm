import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

// The locked SDK's runtime/bin/dartdev_options.cc owns this boundary, not the
// Dartdev ArgParser. Keep the port checked against those original C++ bodies
// (test/original_dart_driver.py), including their prefix matching and ordering.
class OriginalDartArguments {
  final List<String> vm = [], dartdev = [], diagnostics = [];
  bool direct = false, native = false, help = false, version = false;
  bool verbose = false;
  String? error;

  OriginalDartArguments(List<String> args) {
    final positional = args.skipWhile(_shortFlag).firstOrNull;
    if (positional != null && !_potentialCommand(positional)) {
      direct = true;
      return;
    }
    var enableAnalytics = false, disableAnalytics = false;
    String? packages;
    var i = 0;
    for (; i < args.length; i++) {
      final arg = args[i];
      // ProcessVMOptions is the first registered native option processor.
      final vmOption = _vmOption(arg);
      var processed = vmOption;
      if (!processed) {
        for (final name in [
          'help',
          'verbose',
          'version',
          'disable_exit',
          'suppress_core_dump',
        ]) {
          final short = name == 'help'
              ? '-h'
              : name == 'verbose'
              ? '-v'
              : null;
          final long = '--$name';
          final suffix = short != null && arg.startsWith(short)
              ? arg.substring(short.length)
              : _optionSuffix(arg, long);
          if (suffix == null) continue;
          if (suffix.startsWith('=')) {
            diagnostics.add('Non-empty value for option $name');
          } else if (suffix.isEmpty) {
            processed = true;
            if (name == 'help') help = true;
            if (name == 'verbose') verbose = true;
            if (name == 'version') version = true;
          }
          break;
        }
        if (!processed) {
          final namespace = _optionSuffix(arg, '--namespace=');
          if (namespace != null) {
            if (namespace.isEmpty) {
              diagnostics.add('Empty value for option namespace');
            } else {
              processed = true;
            }
          }
        }
      }
      var skipVm = false;
      if (!processed) {
        if (!_longFlag(arg)) break;
        if (_isOption(arg, 'enable-analytics')) {
          enableAnalytics = true;
          skipVm = true;
        } else if (_isOption(arg, 'disable-analytics') ||
            _isOption(arg, 'disable-telemetry')) {
          disableAnalytics = true;
          skipVm = true;
        } else if (_isOption(arg, 'suppress-analytics')) {
          dartdev.add('--suppress-analytics');
          skipVm = true;
        } else if (_isOption(arg, 'no-analytics')) {
          dartdev.add('--no-analytics');
          skipVm = true;
        } else if (_isOption(arg, 'executable-name')) {
          skipVm = true;
        }
      }
      if (!skipVm) vm.add(arg);
      if (_isOption(arg, 'packages')) packages = arg;
    }
    if (i == args.length) {
      if ((help && !verbose) || args.isEmpty) {
        dartdev.add('help');
      } else if (enableAnalytics || disableAnalytics) {
        dartdev.add(
          enableAnalytics ? '--enable-analytics' : '--disable-analytics',
        );
      } else if (!help && !version) {
        dartdev
          ..clear()
          ..addAll([args.last, 'help']);
      } else {
        native = true;
      }
      return;
    }
    final run = args[i] == 'run';
    dartdev.add(args[i++]);
    if (packages != null) {
      dartdev.add(packages);
      vm.add(packages);
    }
    var scriptSeen = false;
    for (; i < args.length; i++) {
      final arg = args[i];
      if (_isOption(arg, 'disable-dart-dev')) {
        error = 'Attempted to use --disable-dart-dev with a Dart CLI command.';
        native = true;
        return;
      }
      if (!scriptSeen) {
        if (run && arg == '--') {
          scriptSeen = true;
          dartdev.add(arg);
        } else if (_vmOption(arg)) {
          vm.add(arg);
          if (!_isOption(arg, 'observe') &&
              !_isOption(arg, 'enable-vm-service')) {
            dartdev.add(arg);
          }
        } else if (run && _evalOrPackage(arg)) {
          dartdev.add(arg);
          if (['-e', '-P', '--eval', '--package-constraint'].contains(arg) &&
              i + 1 < args.length)
            dartdev.add(args[++i]);
        } else {
          if (!_shortFlag(arg)) scriptSeen = true;
          dartdev.add(arg);
        }
      } else {
        dartdev.add(arg);
      }
    }
  }

  static bool _shortFlag(String arg) => arg.startsWith('-') && arg.length > 1;

  static bool _longFlag(String arg) => arg.startsWith('--') && arg.length > 2;

  static bool _isOption(String arg, String name) =>
      arg.startsWith('--') &&
      arg.substring(2).replaceAll('_', '-').startsWith(name);

  static String? _optionSuffix(String arg, String name) {
    if (arg.length < name.length) return null;
    for (var i = 0; i < name.length; i++) {
      if (arg[i] != name[i] && !(name[i] == '_' && arg[i] == '-')) return null;
    }
    return arg.substring(name.length);
  }

  static bool _evalOrPackage(String arg) =>
      arg.startsWith('-e') ||
      arg.startsWith('-P') ||
      arg == '--eval' ||
      arg.startsWith('--eval=') ||
      arg == '--package-constraint' ||
      arg.startsWith('--package-constraint=');

  static bool _potentialCommand(String arg) =>
      const {
        'analyze',
        'compilation-server',
        'build',
        'compile',
        'create',
        'development-service',
        'devtools',
        'doc',
        'fix',
        'format',
        'info',
        'mcp-server',
        'migrate',
        'pub',
        'run',
        'test',
        'language-server',
        'tooling-daemon',
      }.contains(arg) ||
      (!_existsUri(arg) &&
          !const [
            'http://',
            'https://',
            'file://',
            'package:',
            'google3://',
          ].any(arg.startsWith));

  static bool _existsUri(String arg) =>
      fileForScript(arg)?.existsSync() ?? false;

  /// Native POSIX File::UriToPath spelling, also used to identify SDK services.
  static File? fileForScript(String arg) {
    // File::UriToPath on the supported POSIX host decodes percent escapes
    // and strips only file:///. A literal # or ? is still part of a filename.
    final path = arg.startsWith('file:///') ? arg.substring(7) : arg;
    final encoded = utf8.encode(path);
    final decoded = <int>[];

    int hex(int byte) => byte >= 48 && byte <= 57
        ? byte - 48
        : (byte | 32) >= 97 && (byte | 32) <= 102
        ? (byte | 32) - 87
        : -1;

    for (var i = 0; i < encoded.length; i++) {
      final byte = encoded[i];
      if (byte != 37) {
        decoded.add(byte);
      } else {
        if (i + 2 >= encoded.length) return null;
        final high = hex(encoded[++i]), low = hex(encoded[++i]);
        if (high < 0 || low < 0) return null;
        decoded.add((high << 4) | low);
      }
    }
    return File.fromRawPath(Uint8List.fromList(decoded));
  }

  static bool _vmOption(String arg) => const [
    '--enable-asserts',
    '--pause-isolates-on-exit',
    '--no-pause-isolates-on-exit',
    '--pause-isolates-on-start',
    '--no-pause-isolates-on-start',
    '--pause-isolates-on-unhandled-exception',
    '--no-pause-isolates-on-unhandled-exception',
    '--warn-on-pause-with-no-debugger',
    '--no-warn-on-pause-with-no-debugger',
    '--timeline-streams',
    '--timeline-recorder',
    '--dds',
    '--no-dds',
    '--profiler',
    '--disable-service-auth-codes',
    '--write-service-info',
    '--enable-service-port-fallback',
    '--define',
    '-D',
    '--serve-observatory',
    '--print-dtd',
    '--packages',
    '--resident',
    '-r',
    '--resident-server-info-file',
    '--resident-compiler-info-file',
    '--observe',
    '--enable-vm-service',
    '--serve-devtools',
    '--no-serve-devtools',
    '--no-serve-observatory',
    '--profile-microtasks',
    '--profile-startup',
    '--enable-experiment',
  ].any(arg.startsWith);
}
