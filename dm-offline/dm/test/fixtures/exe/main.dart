import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

Future<void> main(List<String> args) async {
  final mode = args.firstOrNull ?? 'normal';
  switch (mode) {
    case 'argv':
      print(jsonEncode(args.skip(1).toList()));
    case 'context':
      print('VM_ARGS=${jsonEncode(Platform.executableArguments)}');
      print('SCRIPT=${Platform.script}');
    case 'namespace':
      print(File('/sentinel').readAsStringSync());
    case 'packages':
      print(await Isolate.packageConfig);
    case 'platform':
      print('OS=${Platform.operatingSystem}');
    case 'file':
      final dir = await Directory.systemTemp.createTemp('exe-file-');
      try {
        final file = File('${dir.path}/text');
        await file.writeAsString('FILE_OK');
        print(await file.readAsString());
      } finally {
        await dir.delete(recursive: true);
      }
    case 'exit':
      exit(23);
    case 'exit-zero':
      exit(0);
    case 'disable-exit':
      try {
        exit(23);
      } on UnsupportedError {
        print('EXIT_DISABLED');
      }
    case 'future':
      await Completer<void>().future;
    case 'timer':
      Timer(const Duration(milliseconds: 5), () => print('TIMER'));
    case 'worker':
      print(await Isolate.run(() => 42));
    case 'error':
      throw StateError('EXE_ERROR');
    case 'socket':
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final serving = server.first.then((socket) async {
        socket.add(utf8.encode('x' * 100000));
        await socket.flush();
        await socket.close();
        socket.destroy();
      });
      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      final bytes = await client.fold<int>(0, (n, chunk) => n + chunk.length);
      client.destroy();
      await serving;
      await server.close();
      print('SOCKET=$bytes');
    case 'tls':
      final context = SecurityContext()
        ..useCertificateChain(args[1])
        ..usePrivateKey(args[2]);
      final server = await SecureServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        context,
      );
      final accepted = Completer<SecureSocket>();
      final subscription = server.listen((socket) {
        accepted.complete(socket);
      }, onError: (_) {});
      try {
        final client = await SecureSocket.connect('localhost', server.port);
        final peer = await accepted.future;
        print('TLS_OK');
        client.destroy();
        peer.destroy();
      } on HandshakeException {
        print('TLS_UNTRUSTED');
      }
      await subscription.cancel();
      await server.close();
    case 'watch':
      final dir = await Directory.systemTemp.createTemp('exe-watch-');
      final changed = Completer<void>();
      final subscription = dir.watch().listen((_) {
        if (!changed.isCompleted) changed.complete();
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await File('${dir.path}/event').writeAsString('change');
      await changed.future.timeout(const Duration(seconds: 5));
      await subscription.cancel();
      await dir.delete(recursive: true);
      print('WATCH_OK');
    case 'signal':
      final signal = ProcessSignal.sigusr1.watch().first;
      Process.killPid(pid, ProcessSignal.sigusr1);
      await signal;
      print('SIGNAL_OK');
    case 'process':
      final child = await Process.run('/bin/sh', ['-c', 'printf CHILD_OK']);
      print(child.stdout);
    case 'service':
      await Future<void>.delayed(const Duration(seconds: 3));
    default:
      print('MAIN_OK:${const String.fromEnvironment('VALUE')}');
  }
}
