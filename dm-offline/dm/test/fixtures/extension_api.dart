import 'dart:async';
import 'dart:io';
import 'dart:ffi';
import 'dart:isolate';

@Native<Int64 Function()>(assetId: 'dm:test')
external int nativeFortyTwo();

@pragma('vm:entry-point')
void throwForHost() => throw StateError('original exception preserved');

String identity() =>
    '${Platform.executable}|${Platform.resolvedExecutable}|'
    '${Platform.executableArguments}|${Platform.script}';

Future<void> main(List<String> args) async {
  if (args.single == 'spawn-fails') {
    try {
      await Isolate.run(identity);
    } on IsolateSpawnException catch (error) {
      if (!error.toString().contains('injected child initialization failure')) {
        rethrow;
      }
      print('CHILD_FAILURE_HANDLED');
      return;
    }
    throw StateError('child unexpectedly initialized');
  }
  if (args.single == 'all-native' && nativeFortyTwo() != 42) {
    throw StateError('custom native asset resolver failed');
  }
  final expected = identity();
  if (!expected.startsWith(
    'dm-extension-host|/dm/extension/resolved|'
    '[--dm-extension-test]|file:///dm/space%20and%23hash/entry',
  )) {
    throw StateError('incorrect embedder identity: $expected');
  }
  final children = await Future.wait(
    List.generate(8, (_) => Isolate.run(identity)),
  );
  if (children.any((value) => value != expected)) {
    throw StateError('child isolate initialization differs');
  }
  if (!RegExp(r'\p{Script=Greek}', unicode: true).hasMatch('Ω')) {
    throw StateError('missing ICU data');
  }
  final microtask = Completer<int>();
  scheduleMicrotask(() => microtask.complete(42));
  if (await microtask.future != 42) throw StateError('missing microtask setup');
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final accepted = server.first;
  final client = await Socket.connect(
    InternetAddress.loopbackIPv4,
    server.port,
  );
  (await accepted).destroy();
  client.destroy();
  await server.close();
  try {
    exit(9);
  } on UnsupportedError {
    print('EXIT_PERMISSION_ENFORCED');
  }
  print('DART_EXTENSION_OK');
}
