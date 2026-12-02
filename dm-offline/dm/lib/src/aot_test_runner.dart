// Compiled by the user's package configuration: use their resolved test version,
// not a separately embedded package:test. Actual suites execute only as AOT.
const aotTestRunnerSource = r"""
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:crypto/crypto.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test_api/backend.dart';
import 'package:test_core/src/executable.dart' as executable;
import 'package:test_core/src/runner/configuration.dart';
import 'package:test_core/src/runner/environment.dart';
import 'package:test_core/src/runner/hack_register_platform.dart';
import 'package:test_core/src/runner/platform.dart';
import 'package:test_core/src/runner/plugin/platform_helpers.dart';
import 'package:test_core/src/runner/plugin/shared_platform_helpers.dart';
import 'package:test_core/src/runner/runner_suite.dart';
import 'package:test_core/src/runner/suite.dart';
import 'package:test_core/src/util/package_config.dart';

late Map<String, dynamic> request;
late String requestPath;

Future<void> main(List<String> args) async {
  requestPath = args.first;
  request = jsonDecode(File(requestPath).readAsStringSync()) as Map<String, dynamic>;
  registerPlatformPlugin([Runtime.vm], AotPlatform.new);
  // The command line wins over dart_test.yaml compiler/platform defaults.
  // Explicit incompatible CLI selections must not silently turn into AOT.
  final input = args.skip(1).toList();
  for (var i = 0; i < input.length; i++) {
    if (input[i] == '--') break;
    final key = input[i].split('=').first;
    if (['--compiler', '--platform', '-p'].contains(key)) {
      final value = input[i].contains('=') ? input[i].split('=').skip(1).join('=')
          : (++i < input.length ? input[i] : '');
      if ((key == '--compiler' && value != 'exe') || (key != '--compiler' && value != 'vm')) {
        stderr.writeln('dmr test supports only --platform=vm --compiler=exe.');
        exitCode = 64;
        return;
      }
    }
    if (['--coverage', '--coverage-path', '--coverage-lcov', '--branch-coverage', '--debug',
         '--pause-after-load', '--precompiled'].contains(key)) {
      stderr.writeln('$key is unsupported by dmr test AOT execution.');
      exitCode = 64;
      return;
    }
  }
  await executable.main(['--platform=vm', '--compiler=exe', ...input]);
}

class AotPlatform extends PlatformPlugin {
  final cleanups = <Future<void> Function()>[];
  final preparations = <String, Future<void>>{};
  var closed = false;

  @override
  Future<RunnerSuite?> load(String path, SuitePlatform platform,
      SuiteConfiguration suiteConfig, Map<String, Object?> message) async {
    final config = Configuration.current;
    if (platform.runtime != Runtime.vm || platform.compiler != Compiler.exe ||
        config.debug || config.coverage != null || config.coverageLcov != null ||
        suiteConfig.precompiledPath != null) {
      throw UnsupportedError('dmr test requires VM AOT without debugging, coverage or precompiled inputs.');
    }
    if (closed) return null;
    final uri = await absoluteUri(path);
    final key = sha256.convert(utf8.encode(uri.toString())).toString();
    final directory = Directory(p.join(request['suites'] as String, key))
      ..createSync(recursive: true);
    final bootstrap = File(p.join(directory.path, 'bootstrap.dart'));
    // TCP avoids Unix socket path limits in long or non-ASCII project paths.
    final bootstrapSource = '''
import 'dart:async';
import 'dart:io';
import 'package:stream_channel/stream_channel.dart';
import 'package:test_core/src/runner/plugin/remote_platform_helpers.dart';
import 'package:test_core/src/runner/plugin/shared_platform_helpers.dart';
import ${jsonEncode(uri.toString()).replaceAll(r'$', r'\$')} as test;
Future<void> main(List<String> args) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, int.parse(args.single));
  final channel = MultiChannel<Object?>(jsonSocketStreamChannel(socket));
  final control = channel.virtualChannel()..pipe(serializeSuite(() => test.main));
  channel.sink.add(control.id);
}
''';
    if (!bootstrap.existsSync() || bootstrap.readAsStringSync() != bootstrapSource) {
      bootstrap.writeAsStringSync(bootstrapSource);
    }
    File(p.join(directory.path, 'suite.json')).writeAsStringSync(jsonEncode({
      'path': path, 'uri': uri.toString(), 'compiler': 'exe', 'asserts': false}));
    Process? compiler;
    Process? process;
    ServerSocket? server;
    Socket? socket;
    var cleaned = false;
    Future<void> cleanup() async {
      if (cleaned) return;
      cleaned = true;
      socket?.destroy();
      await server?.close();
      for (final child in [compiler, process]) {
        if (child == null) continue;
        child.kill();
        try { await child.exitCode.timeout(const Duration(seconds: 3)); }
        on TimeoutException { child.kill(ProcessSignal.sigkill); await child.exitCode; }
      }
    }
    cleanups.add(cleanup);
    try {
      await preparations.putIfAbsent(key, () async {
      final compiling = await Process.start(request['dm'] as String,
        ['internal', 'aot-test-compile', requestPath, bootstrap.path, p.join(directory.path, 'aot')]);
      compiler = compiling;
      final log = File(p.join(directory.path, 'compile.log')).openWrite();
      Future<void> drain(Stream<List<int>> stream) async {
        await for (final bytes in stream) {
          log.add(bytes);
          if (request['verbose'] == true) stderr.add(bytes);
        }
      }
      final drains = Future.wait([drain(compiling.stdout), drain(compiling.stderr)]);
      final code = await compiling.exitCode;
      await drains;
      await log.close();
      if (closed) return null;
      if (code != 0) throw StateError('AOT compilation failed for $path (exit $code):\n'
          '${File(p.join(directory.path, 'compile.log')).readAsStringSync()}');
      });
      if (closed) return null;
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final connected = server.first;
      process = await Process.start(p.join(directory.path, 'aot/test'), ['${server.port}'],
          mode: ProcessStartMode.inheritStdio);
      socket = await Future.any<Socket>([connected,
        process.exitCode.then<Socket>((code) => throw StateError(
          'AOT test $path exited before connecting (exit $code)')),
      ]).timeout(const Duration(seconds: 30));
      final outer = MultiChannel<Object?>(jsonSocketStreamChannel(socket));
      final ready = Completer<int>();
      outer.stream.listen((value) {
        if (!ready.isCompleted) ready.complete(value as int);
      }, onError: (Object e, StackTrace s) {
        if (!ready.isCompleted) ready.completeError(e, s);
      }, onDone: () {
        if (!ready.isCompleted) ready.completeError(StateError('AOT test disconnected during startup: $path'));
      });
      final channel = outer.virtualChannel(await ready.future.timeout(const Duration(seconds: 30)))
        .transformStream(StreamTransformer.fromHandlers(handleDone: (sink) {
          unawaited(cleanup());
          sink.close();
        }));
      return await deserializeSuite(path, platform, suiteConfig, const PluginEnvironment(),
          channel.cast(), message).suite;
    } catch (_) {
      await cleanup();
      rethrow;
    }
  }

  @override
  Future<void> close() async {
    closed = true;
    await Future.wait(cleanups.map((close) => close()));
  }
}
""";
