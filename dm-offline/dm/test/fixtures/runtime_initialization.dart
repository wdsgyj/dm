import 'dart:developer';
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

String identity() =>
    '${Platform.executable}|${Platform.resolvedExecutable}|${Platform.executableArguments}';

void liveChild(SendPort parent) {
  ReceivePort();
  Timer.periodic(const Duration(milliseconds: 5), (_) {});
  parent.send('CHILD_READY');
}

Future<void> main(List<String> args) async {
  switch (args.first) {
    case 'unicode':
      // Keep the pattern dynamic: a constant regex may be evaluated by AOT.
      if (!RegExp(args[1], unicode: true).hasMatch(args[2])) {
        throw StateError('Unicode property did not match');
      }
      print('UNICODE_OK');
    case 'pipe':
      try {
        stdout.writeln('closed pipe');
        await stdout.flush();
      } on FileSystemException {
        stderr.writeln('PIPE_CAUGHT');
      }
    case 'identity':
      final expected = identity();
      if (Platform.executable.isEmpty || Platform.resolvedExecutable.isEmpty) {
        throw StateError('Missing process identity');
      }
      final values = await Future.wait(
        List.generate(32, (_) => Isolate.run(identity)),
      );
      if (values.any((value) => value != expected)) {
        throw StateError('Child process identity differs');
      }
      print('IDENTITY_OK:$expected');
    case 'timeline':
      Timeline.startSync('DM_INITIALIZATION_TIMELINE');
      Timeline.finishSync();
      print('TIMELINE_OK');
    case 'live-child':
      final ready = ReceivePort();
      await Isolate.spawn(liveChild, ready.sendPort);
      print(await ready.first);
      ready.close();
    // Root becomes idle with a live child. Session close must kill the child,
    // wait for its cleanup callback and only then permit final VM shutdown.
  }
}
