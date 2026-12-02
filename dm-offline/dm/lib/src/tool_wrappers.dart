import 'dart:io';
import 'package:path/path.dart' as p;

// Standard SDK artifact paths are dispatchers for linked implementations.
// They are scripts, never extracted snapshots or helper executables.
const sdkServiceSnapshots = <String, String>{
  'frontend_server_aot.dart.snapshot': 'frontend-server',
  'analysis_server_aot.dart.snapshot': 'analysis-server',
  'analysis_server.dart.snapshot': 'analysis-server',
  'dds_aot.dart.snapshot': 'development-service',
  'dart_tooling_daemon_aot.dart.snapshot': 'tooling-daemon',
  'mcp_server.dart.snapshot': 'mcp-server',
};

String? sdkServiceForPath(String file, String sdkRoot) {
  final service = sdkServiceSnapshots[p.basename(file)];
  if (service == null) return null;
  try {
    final actual = File(file).resolveSymbolicLinksSync();
    final expected = File(p.join(sdkRoot, 'bin/snapshots', p.basename(file)))
        .resolveSymbolicLinksSync();
    return p.equals(actual, expected) ? service : null;
  } on FileSystemException {
    return null;
  }
}

Future<void> writeToolWrappers(String bin) async {
  for (final entry in sdkServiceSnapshots.entries) {
    final file = File(p.join(bin, 'snapshots', entry.key))
      ..parent.createSync(recursive: true);
    file.writeAsStringSync('#!/bin/sh\n# DM linked service dispatcher.\n'
        'exec "\$(dirname -- "\$0")/../dm" internal ${entry.value} "\$@"\n');
    await _executable(file);
  }
  for (final entry in {
    'dart': 'dart',
    'dmr': 'run',
    'dartvm': 'dartvm',
    'dartaotruntime': 'dartaotruntime',
    'utils/gen_snapshot': 'gen_snapshot',
    'utils/gen_kernel': 'gen_kernel',
    'utils/wasm-opt': 'wasm-opt',
  }.entries) {
    final file = File(p.join(bin, entry.key))..parent.createSync(recursive: true);
    final relative = entry.key.contains('/') ? '..' : '.';
    final service = entry.key == 'dartaotruntime' ? '''
if [ "\$#" -gt 0 ]; then
  DM_SERVICE_NAME=\$(basename -- "\$1")
  case "\$DM_SERVICE_NAME" in
${sdkServiceSnapshots.entries.map((e) => '    ${e.key}) DM_SERVICE_COMMAND=${e.value} ;;').join('\n')}
    *) DM_SERVICE_COMMAND= ;;
  esac
  if [ -n "\$DM_SERVICE_COMMAND" ]; then
    DM_SERVICE_DIR=\$(CDPATH= cd -- "\$(dirname -- "\$1")" 2>/dev/null && pwd) || DM_SERVICE_DIR=
    if [ "\$DM_SERVICE_DIR" = "\$DM_WRAPPER_BIN/snapshots" ]; then
      shift
      exec "\$DM_WRAPPER_BIN/dm" internal "\$DM_SERVICE_COMMAND" "\$@"
    fi
  fi
fi
''' : '';
    file.writeAsStringSync('''#!/bin/sh
set -eu
DM_WRAPPER_BIN=\$(CDPATH= cd -- "\$(dirname -- "\$0")/$relative" && pwd)
${service}exec "\$DM_WRAPPER_BIN/dm" ${entry.value} "\$@"
''');
    await _executable(file);
  }
}

Future<void> _executable(File file) async {
  final result = await Process.run('/bin/chmod', ['755', file.path]);
  if (result.exitCode != 0) {
    throw FileSystemException('Cannot make wrapper executable', file.path);
  }
}
