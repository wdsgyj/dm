// Exercise the linked official servers using their real transports.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

import 'support.dart';

class Peer {
  final Process process;
  final bool framed;
  final messages = <Map<String, dynamic>>[];
  final transcript = StringBuffer();
  final errors = StringBuffer();
  final List<int> buffer = [];
  final changes = StreamController<void>.broadcast();
  bool closed = false;

  Peer(this.process, {this.framed = true}) {
    process.stderr.transform(utf8.decoder).listen(errors.write);
    process.stdout.listen(
      (bytes) {
        buffer.addAll(bytes);
        while (true) {
          int length;
          int offset;
          if (framed) {
            final headerEnd = _index([13, 10, 13, 10]);
            if (headerEnd < 0) break;
            final header = ascii.decode(buffer.sublist(0, headerEnd));
            length = int.parse(
              RegExp(
                r'Content-Length: (\d+)',
                caseSensitive: false,
              ).firstMatch(header)!.group(1)!,
            );
            offset = headerEnd + 4;
            if (buffer.length < offset + length) break;
          } else {
            length = buffer.indexOf(10);
            offset = 0;
            if (length < 0) break;
          }
          final text = utf8.decode(buffer.sublist(offset, offset + length));
          buffer.removeRange(0, offset + length + (framed ? 0 : 1));
          transcript.writeln('OUT $text');
          try {
            final decoded = jsonDecode(text);
            if (decoded is Map)
              messages.add(Map<String, dynamic>.from(decoded));
            if (decoded is List) {
              for (final message in decoded.whereType<Map>()) {
                messages.add(Map<String, dynamic>.from(message));
              }
            }
          } on FormatException {
            /* Some service startup lines are human-readable. */
          }
          changes.add(null);
        }
      },
      onDone: () {
        closed = true;
        changes.add(null);
      },
    );
  }

  int _index(List<int> sequence) {
    for (var i = 0; i <= buffer.length - sequence.length; i++) {
      if (List.generate(
        sequence.length,
        (j) => buffer[i + j] == sequence[j],
      ).every((v) => v))
        return i;
    }
    return -1;
  }

  void send(Map<String, dynamic> value) {
    final text = jsonEncode(value);
    transcript.writeln('IN $text');
    final bytes = utf8.encode(text);
    if (framed) process.stdin.write('Content-Length: ${bytes.length}\r\n\r\n');
    process.stdin.add(bytes);
    if (!framed) process.stdin.writeln();
  }

  Future<Map<String, dynamic>> wait(
    bool Function(Map<String, dynamic>) match,
  ) async {
    final watch = Stopwatch()..start();
    while (true) {
      for (final message in messages) {
        if (match(message)) return message;
      }
      if (closed || watch.elapsed > const Duration(seconds: 45)) {
        fail('Service closed/timed out: ${errors.toString()}\n$transcript');
      }
      await changes.stream.first.timeout(
        const Duration(seconds: 1),
        onTimeout: () {},
      );
    }
  }

  Future<void> stop() async {
    process.kill();
    await process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
  }
}

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final sdk = p.dirname(p.dirname(dm));
  final out = Directory(args['out']).absolute.path;
  if (Directory(out).existsSync() || !p.isWithin(buildRoot, out))
    fail('Use a new directory in build/');
  Directory(out).createSync(recursive: true);
  final dmHash = hashFile(dm);
  final checks = <Map<String, dynamic>>[];
  final processes = <Peer>[];
  final environment = {
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_DATA_HOME': p.join(out, 'dart-data'),
    'ANALYZER_STATE_LOCATION_OVERRIDE': p.join(out, 'analyzer-state'),
  };

  void record(String name, Object evidence) {
    checks.add({'name': name, 'passed': true, 'evidence': evidence});
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': dmHash,
      'checks': checks,
    });
  }

  Future<ProcessResult> run(
    List<String> args, {
    int code = 0,
    String? contains,
  }) async {
    final result = await Process.run(
      dm,
      args,
      workingDirectory: out,
      environment: environment,
    ).timeout(const Duration(minutes: 3));
    if (result.exitCode != code ||
        (contains != null &&
            !'${result.stdout}${result.stderr}'.contains(contains))) {
      fail(
        '$args failed: ${result.exitCode}\n${result.stdout}${result.stderr}',
      );
    }
    record('CLI ${args.join(' ')}', {
      'exit_code': result.exitCode,
      'stdout': result.stdout,
      'stderr': result.stderr,
    });
    return result;
  }

  Future<Peer> start(
    List<String> args, {
    bool framed = true,
    Map<String, String> env = const {},
  }) async {
    final peer = Peer(
      await Process.start(
        dm,
        args,
        workingDirectory: out,
        environment: {...environment, ...env},
      ),
      framed: framed,
    );
    processes.add(peer);
    return peer;
  }

  Future<Map<String, dynamic>> rpc(
    Uri uri,
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    final socket = await WebSocket.connect(uri.toString())
        .timeout(const Duration(seconds: 15));
    try {
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': 1,
          'method': method,
          if (params.isNotEmpty) 'params': params,
        }),
      );
      await for (final text in socket.timeout(const Duration(seconds: 15))) {
        final message = jsonDecode(text as String) as Map<String, dynamic>;
        if (message['id'] == 1) {
          if (message.containsKey('error'))
            fail('RPC $method failed: $message');
          return message;
        }
      }
      throw StateError('WebSocket closed before $method response');
    } finally {
      await socket.close();
    }
  }

  Future<Uri> vmAddress(Peer vm) async {
    for (var i = 0; i < 100; i++) {
      final match = RegExp(r'The Dart VM service is listening on (http:\S+)')
          .firstMatch(vm.transcript.toString());
      if (match != null) return Uri.parse(match[1]!);
      if (vm.closed) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw StateError(
      'Profile VM did not start: ${vm.errors}\n${vm.transcript}',
    );
  }

  Future<String> http(Uri uri) async {
    final client = HttpClient();
    try {
      final response = await (await client.getUrl(uri)).close();
      if (response.statusCode != 200) fail('HTTP $uri: ${response.statusCode}');
      return await response.transform(utf8.decoder).join();
    } finally {
      client.close(force: true);
    }
  }

  try {
    for (final command in [
      'language-server',
      'debug-adapter',
      'development-service',
      'devtools',
      'tooling-daemon',
      'compilation-server',
    ]) {
      await run(['dart', command, '--help'], contains: 'Usage: dart $command');
      await run(['dart', command, '--dm-invalid-option'], code: 64);
    }
    await run(['dart', 'mcp-server', '--version'], contains: '1.2.2');
    await run(['dart', 'mcp-server', '--help'], contains: '--dart-sdk');
    await run(['dart', 'mcp-server', '--dm-invalid-option'], code: 64);
    await run([
      'dart',
      'debug_adapter',
      '--help',
    ], contains: 'Usage: dart debug-adapter');
    await run([
      'dart',
      '--verbose',
      'help',
      'language-server',
    ], contains: '--protocol');
    await run([
      'dart',
      p.join(sdk, 'bin/snapshots/mcp_server.dart.snapshot'),
      '--version',
    ], contains: '1.2.2');
    await run([
      'dartaotruntime',
      p.join(sdk, 'bin/snapshots/mcp_server.dart.snapshot'),
      '--version',
    ], contains: '1.2.2');
    final externalSnapshot = File(p.join(out, 'mcp_server.dart.snapshot'))
      ..writeAsStringSync('external snapshot must not be redirected');
    await run(['dartaotruntime', externalSnapshot.path], code: 255);
    await run(['dart', 'help', 'language-server'], contains: '--protocol');

    File(p.join(out, 'pubspec.yaml')).writeAsStringSync(
      'name: service_fixture\nenvironment:\n  sdk: ^3.14.0\nexecutables:\n  service: main\n',
    );
    await run(['dart', 'pub', 'get', '--offline']);
    final source = File(p.join(out, 'probe.dart'))
      ..writeAsStringSync("int value = 'wrong';\n");
    for (final flags in [
      <String>[],
      ['--no-use-aot-snapshot'],
    ]) {
      final lsp = await start(['dart', 'language-server', ...flags]);
      lsp.send({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': {
          'processId': pid,
          'rootUri': Directory(out).uri.toString(),
          'capabilities': {},
        },
      });
      final init = await lsp.wait((m) => m['id'] == 1);
      if ((init['result'] as Map)['capabilities'] == null)
        fail('Missing LSP capabilities');
      lsp.send({'jsonrpc': '2.0', 'method': 'initialized', 'params': {}});
      lsp.send({
        'jsonrpc': '2.0',
        'method': 'textDocument/didOpen',
        'params': {
          'textDocument': {
            'uri': source.uri.toString(),
            'languageId': 'dart',
            'version': 1,
            'text': source.readAsStringSync(),
          },
        },
      });
      final diagnostic = await lsp.wait(
        (m) =>
            m['method'] == 'textDocument/publishDiagnostics' &&
            (m['params']['diagnostics'] as List).isNotEmpty,
      );
      lsp.send({'jsonrpc': '2.0', 'id': 2, 'method': 'shutdown'});
      await lsp.wait((m) => m['id'] == 2);
      lsp.send({'jsonrpc': '2.0', 'method': 'exit'});
      final code = await lsp.process.exitCode.timeout(
        const Duration(seconds: 15),
      );
      if (code != 0) fail('LSP shutdown failed: $code');
      record('LSP initialize/diagnostics/shutdown $flags', diagnostic);
      File(p.join(out, 'lsp${flags.isEmpty ? '-aot' : '-jit'}.log'))
          .writeAsStringSync('${lsp.transcript}\n${lsp.errors}');
    }
    final dap = await start(['dart', 'debug-adapter']);
    dap.send({
      'seq': 1,
      'type': 'request',
      'command': 'initialize',
      'arguments': {
        'adapterID': 'dart',
        'clientID': 'dm-test',
        'linesStartAt1': true,
        'columnsStartAt1': true,
        'pathFormat': 'path',
      },
    });
    final dapInit = await dap.wait((m) => m['request_seq'] == 1);
    if (dapInit['success'] != true) fail('DAP initialize failed');
    dap.send({
      'seq': 2,
      'type': 'request',
      'command': 'disconnect',
      'arguments': {},
    });
    await dap.wait((m) => m['request_seq'] == 2);
    await dap.process.stdin.close();
    record('DAP initialize/disconnect', dapInit);
    await dap.stop();

    final dtd = await start([
      'dart',
      'tooling-daemon',
      '--machine',
    ], framed: false);
    final dtdInfo = await dtd.wait(
      (m) => m.containsKey('tooling_daemon_details'),
    );
    final dtdUri = Uri.parse(dtdInfo['tooling_daemon_details']['uri']);
    record(
      'DTD WebSocket service discovery',
      await rpc(dtdUri, 'getRegisteredServices'),
    );
    final mcp = await start([
      'dart',
      'mcp-server',
      '--dart-sdk',
      sdk,
    ], framed: false);
    mcp.send({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': {
        'protocolVersion': '2025-03-26',
        'capabilities': {},
        'clientInfo': {'name': 'dm-offline-test', 'version': '1.0'},
      },
    });
    final mcpInit = await mcp.wait((m) => m['id'] == 1);
    if (mcpInit['error'] != null) fail('MCP initialization failed: $mcpInit');
    mcp.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'});
    mcp.send({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'});
    final tools = await mcp.wait((m) => m['id'] == 2);
    if ((tools['result']['tools'] as List).isEmpty)
      fail('MCP exposes no tools');
    record('MCP initialize/tools/list', tools);
    mcp.send({
      'jsonrpc': '2.0',
      'id': 3,
      'method': 'tools/call',
      'params': {
        'name': 'roots',
        'arguments': {
          'command': 'add',
          'uris': [Directory(out).uri.toString()],
        },
      },
    });
    final rootResult = await mcp.wait((m) => m['id'] == 3);
    if (rootResult['result']?['isError'] == true)
      fail('MCP roots failed: $rootResult');
    mcp.send({
      'jsonrpc': '2.0',
      'id': 4,
      'method': 'tools/call',
      'params': {
        'name': 'analyze_files',
        'arguments': {
          'roots': [
            {
              'root': Directory(out).uri.toString(),
              'paths': ['probe.dart'],
            },
          ],
        },
      },
    });
    final analysis = await mcp.wait((m) => m['id'] == 4);
    if (analysis['result']?['isError'] == true ||
        !jsonEncode(analysis).contains('invalid_assignment')) {
      fail('MCP analysis did not return the real Dart diagnostic: $analysis');
    }
    record('MCP analyze_files through linked LSP', analysis);
    await mcp.process.stdin.close();
    await mcp.stop();

    final devtools = await start([
      'dart',
      'devtools',
      '--machine',
      '--no-launch-browser',
      '--host=127.0.0.1',
      '--port=0',
    ], framed: false);
    final started = await devtools.wait((m) => m['event'] == 'server.started');
    final params = started['params'] as Map;
    final devUri = Uri(
      scheme: 'http',
      host: params['host'] as String,
      port: params['port'] as int,
    );
    if (!(await http(devUri.resolve('/'))).contains('<html'))
      fail('DevTools index missing');
    final version =
        jsonDecode(await http(devUri.resolve('/version.json'))) as Map;
    if (version['version'] != '2.61.0')
      fail('Unexpected DevTools UI version: $version');
    if ((await http(devUri.resolve('/main.dart.js'))).length < 100000)
      fail('Missing DevTools app');
    final hostedDtd = await devtools.wait(
      (m) => m['event'] == 'server.dtdStarted',
    );
    record('DevTools HTTP/UI and linked DTD isolate', {
      'version': version,
      'DTD': await rpc(
        Uri.parse(hostedDtd['params']['uri']),
        'getRegisteredServices',
      ),
    });
    // Shut down DevTools via its official machine protocol.
    devtools.send({'id': 9, 'method': 'server.shutdown'});
    await devtools.stop();

    final info = p.join(out, 'compiler-info.json');
    await run([
      'dart',
      'compilation-server',
      'start',
      '--resident-compiler-info-file',
      info,
    ], contains: 'Resident Frontend Compiler is listening');
    final compiler = File(info).readAsStringSync();
    await run([
      'dart',
      'compilation-server',
      'start',
      '--resident-compiler-info-file',
      info,
    ]);
    if (File(info).readAsStringSync() != compiler)
      fail('Resident compiler was not reused');
    final fields = {
      for (final match in RegExp(r'(\w+):([^ ]+)').allMatches(compiler))
        match[1]!: match[2]!,
    };
    final socket = await Socket.connect(
      fields['address']!,
      int.parse(fields['port']!),
    );
    final kernel = p.join(out, 'resident.dill');
    source.writeAsStringSync(
      "void main() { print('RESIDENT_COMPILATION_PASS'); }\n",
    );
    socket.write(
      jsonEncode({
        'command': 'compile',
        'executable': source.path,
        'output-dill': kernel,
      }),
    );
    final response = utf8.decode(
      await socket.first.timeout(const Duration(seconds: 45)),
    );
    if (jsonDecode(response)['success'] != true)
      fail('Resident compile failed: $response');
    socket.destroy();
    if (!File(kernel).existsSync() || !response.contains('output-dill'))
      fail('Resident compile failed: $response');
    await run(['dart', kernel], contains: 'RESIDENT_COMPILATION_PASS');
    await run([
      'dart',
      'compilation-server',
      'shutdown',
      '--resident-compiler-info-file',
      info,
    ], contains: 'successfully shutdown');
    if (File(info).existsSync()) fail('Resident info file was not removed');
    record('Resident frontend compile and execution', response);

    final mainFile = File(p.join(out, 'bin/main.dart'))..parent.createSync();
    mainFile.writeAsStringSync(
      "import 'dart:async';\nvoid main() { Timer.periodic(const Duration(seconds: 1), (_) {}); }\n",
    );
    await run([
      'run',
      'build',
      '-C',
      out,
      '-o',
      p.join(out, 'profile'),
      '-mode',
      'profile',
    ]);
    final vm = Peer(
      await Process.start(
        p.join(out, 'profile/service'),
        [],
        workingDirectory: out,
        environment: {
          ...environment,
          'DART_VM_OPTIONS':
              '--enable-vm-service=0,--disable-service-auth-codes',
        },
      ),
      framed: false,
    );
    processes.add(vm);
    final vmUri = await vmAddress(vm);
    final dds = await start([
      'dart',
      'development-service',
      '--vm-service-uri=$vmUri',
      '--bind-port=0',
      '--disable-service-auth-codes',
    ], framed: false);
    // Official DDS publishes one JSON value on stderr and closes that stream.
    Map<String, dynamic>? ddsInfo;
    for (var i = 0; i < 150 && ddsInfo == null; i++) {
      try {
        ddsInfo = jsonDecode(dds.errors.toString()) as Map<String, dynamic>;
      } on FormatException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    if (ddsInfo?['state'] != 'started') fail('DDS failed: ${dds.errors}');
    final ddsUri = Uri.parse(ddsInfo!['ddsUri'] as String)
        .replace(scheme: 'ws', path: '/ws');
    record('DDS proxy to Profile AOT VM/getVM', await rpc(ddsUri, 'getVM'));
    final attach = await start(['dart', 'debug-adapter']);
    attach.send({
      'seq': 1,
      'type': 'request',
      'command': 'initialize',
      'arguments': {'adapterID': 'dart'},
    });
    await attach.wait((m) => m['request_seq'] == 1);
    attach.send({
      'seq': 2,
      'type': 'request',
      'command': 'attach',
      'arguments': {'vmServiceUri': ddsInfo['ddsUri'], 'cwd': out},
    });
    await attach.wait((m) => m['event'] == 'initialized');
    attach.send({
      'seq': 3,
      'type': 'request',
      'command': 'configurationDone',
      'arguments': {},
    });
    await attach.wait((m) => m['request_seq'] == 3);
    final attached = await attach.wait((m) => m['request_seq'] == 2);
    if (attached['success'] != true) fail('DAP attach failed: $attached');
    attach.send({'seq': 4, 'type': 'request', 'command': 'threads'});
    final threads = await attach.wait((m) => m['request_seq'] == 4);
    if (threads['success'] != true ||
        (threads['body']['threads'] as List).isEmpty)
      fail('DAP threads failed: $threads');
    record('DAP attach/Profile AOT isolate discovery', threads);
    attach.send({
      'seq': 5,
      'type': 'request',
      'command': 'disconnect',
      'arguments': {'terminateDebuggee': false},
    });
    await attach.wait((m) => m['request_seq'] == 5);
    await attach.stop();
    // Exercise DevTools' own DDS subprocess path on a second instance.
    final autoVm = Peer(
      await Process.start(
        p.join(out, 'profile/service'),
        [],
        workingDirectory: out,
        environment: {
          ...environment,
          'DART_VM_OPTIONS':
              '--enable-vm-service=0,--disable-service-auth-codes',
        },
      ),
      framed: false,
    );
    processes.add(autoVm);
    final autoVmUri = await vmAddress(autoVm);
    final autoTools = await start([
      'dart',
      'devtools',
      '--machine',
      '--no-launch-browser',
      '--host=127.0.0.1',
      '--port=0',
      autoVmUri.toString(),
    ], framed: false);
    await autoTools.wait((m) => m['event'] == 'server.started');
    final redirectClient = HttpClient();
    try {
      final request = await redirectClient.getUrl(autoVmUri);
      request.followRedirects = false;
      final response = await request.close();
      await response.drain<void>();
      if (!response.isRedirect)
        fail('DevTools did not start DDS: ${autoTools.errors}');
      final redirect = Uri.parse(
        response.headers.value(HttpHeaders.locationHeader)!,
      );
      final autoDdsUri = Uri.parse(redirect.queryParameters['uri']!);
      record(
        'DevTools automatically starts linked DDS process',
        await rpc(autoDdsUri, 'getVM'),
      );
    } finally {
      redirectClient.close(force: true);
    }
  } finally {
    // Also clean up a resident compiler if a protocol assertion failed midway.
    final info = File(p.join(out, 'compiler-info.json'));
    if (info.existsSync())
      await Process.run(dm, [
        'dart',
        'compilation-server',
        'shutdown',
        '--resident-compiler-info-file',
        info.path,
      ], environment: environment);
    for (final peer in processes.reversed) {
      await peer.stop();
    }
    for (final (index, peer) in processes.indexed) {
      File(p.join(out, 'service-$index.log'))
          .writeAsStringSync('${peer.transcript}\nSTDERR:\n${peer.errors}');
    }
  }
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': dmHash,
    'checks': checks,
  });
  print('DM_SERVICES_PASS ${checks.length} checks');
}
