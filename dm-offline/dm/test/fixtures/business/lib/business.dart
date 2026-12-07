import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

int triple(int input) => input * 3;

bool invert(bool input) => !input;

double half(double input) => input / 2;

String echo(String input) => input;

Uint8List reverse(Uint8List input) =>
    Uint8List.fromList(input.reversed.toList());

Future<int> delayed(int input) async {
  await Future<void>.delayed(Duration(milliseconds: input));
  return input;
}

Future<String> fileEcho(String input) async {
  final dir = await Directory.systemTemp.createTemp('dm-c-sdk-');
  try {
    final file = File('${dir.path}/text');
    await file.writeAsString(input);
    return await file.readAsString();
  } finally {
    await dir.delete(recursive: true);
  }
}

int fail(int input) => throw StateError('Intentional error');

void main(List<String> args) {
  print('DM_MAIN_ARGS=${jsonEncode(args)}');
  if (args.contains('--fail')) throw StateError('Intentional main failure');
  if (args.contains('--last-async-fail')) {
    Timer(const Duration(milliseconds: 1), () {
      throw StateError('Intentional last timer failure');
    });
    return;
  }
  if (args.contains('--last-microtask-fail')) {
    scheduleMicrotask(() {
      throw StateError('Intentional last microtask failure');
    });
    return;
  }
  if (args.contains('--async-fail')) {
    Timer(const Duration(milliseconds: 10), () {
      throw StateError('Intentional timer failure');
    });
  }
  // main returns before this timer: the C host must still drive Dart to idle.
  Timer(const Duration(milliseconds: 30), () {
    print('DM_MAIN_TIMER_DONE');
  });
}

// Phase-one typed bindings: no business entry-point pragmas are needed.
int add(int a, int b) => a + b;

String formatValues(
  bool enabled,
  int count,
  double scale,
  String label,
  Uint8List bytes,
) => '$enabled|$count|$scale|$label|${bytes.join(",")}';

int answer() => 42;

String? nullableString(String? value) => value;

bool? nullableBool(bool? value) => value;

int? nullableInt(int? value) => value;

double? nullableDouble(double? value) => value;

Uint8List? nullableBytes(Uint8List? value) => value;

Future<String?> asyncNullable(String? value) async => value;

String defaults(String prefix, [String? suffix = 'default', int times = 1]) =>
    '$prefix|${suffix ?? "<null>"}|$times';

int _stored = 0;

void store(int value) {
  _stored = value;
}

Future<void> storeLater(int value) async {
  await Future<void>.delayed(const Duration(milliseconds: 5));
  _stored = value;
}

int readStored() => _stored;

class Calculator {
  static int multiply(int a, int b) => a * b;
}

// Exercise errors escaping the request's awaited call, without ending it.
void triggerUnhandled(int mode) {
  void fail() => throw StateError('DM_UNHANDLED_$mode');

  switch (mode) {
    case 0:
      Timer(const Duration(milliseconds: 1), fail);
      break;
    case 1:
      unawaited(
        Future<void>.error(StateError('DM_UNHANDLED_1'), StackTrace.current),
      );
      break;
    case 2:
      scheduleMicrotask(fail);
      // A throwing microtask must not strand the rest of the queue.
      scheduleMicrotask(() {
        _stored = 123;
      });
      break;
    case 3:
      // RawReceivePort callbacks run in the root zone.
      late RawReceivePort port;
      port = RawReceivePort((dynamic _) {
        port.close();
        fail();
      });
      port.sendPort.send(null);
      break;
    case 4:
      runZonedGuarded(
        () {
          scheduleMicrotask(fail);
        },
        (error, stack) {
          _stored = 456;
        },
      );
      break;
    case 5:
      for (var i = 0; i < 3; ++i) scheduleMicrotask(fail);
      scheduleMicrotask(() {
        _stored = 789;
      });
      break;
    case 6:
      Timer(const Duration(milliseconds: 1), () {
        throw StateError('X' * 300000);
      });
      break;
    case 7:
      unawaited(Future<void>.error(StateError('DM_NO_STACK')));
      break;
  }
}

Future<void> failLater() async {
  await Future<void>.delayed(const Duration(milliseconds: 1));
  throw StateError('Awaited failure');
}

Future<int> worker(int value) => Isolate.run(() => value * 3);

void _idleWorker(SendPort parent) {
  ReceivePort();
  parent.send(null);
}

Future<void> spawnIdle() async {
  final ready = ReceivePort();
  await Isolate.spawn(_idleWorker, ready.sendPort);
  await ready.first;
}
