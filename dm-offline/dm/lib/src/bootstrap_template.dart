// Generated from the tested protocol-4 bootstrap; runtime code, no reflection.
const bootstrapTemplate = r'''import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';
IMPORTS
typedef ReplyNative = Void Function(Int64, Int64, Int64, Int64, Double, Pointer<Uint8>, IntPtr, Pointer<Uint8>, IntPtr, Pointer<Uint8>, IntPtr);
typedef AllocateNative = Pointer<Uint8> Function(IntPtr);
typedef FreeNative = Void Function(Pointer<Uint8>);
typedef UnhandledNative = Void Function(Pointer<Uint8>, IntPtr, Pointer<Uint8>, IntPtr);
class _Arguments implements Exception { const _Arguments(); }
Object? _argument(List<dynamic> args, int index, int kind, bool nullable) {
  final actual = args[index * 2] as int;
  if (actual == 0 && nullable) return null;
  if (actual != kind) throw const _Arguments();
  final value = args[index * 2 + 1];
  if (kind == 4) {
    try { return utf8.decode(value as Uint8List); }
    on FormatException { throw const _Arguments(); }
  }
  return value;
}
@pragma('vm:entry-point')
int dmBootstrap(int replyAddress, int allocateAddress, int freeAddress, int unhandledAddress, List<String> startupArguments) {
  final reply = Pointer<NativeFunction<ReplyNative>>.fromAddress(replyAddress)
    .asFunction<void Function(int, int, int, int, double, Pointer<Uint8>, int, Pointer<Uint8>, int, Pointer<Uint8>, int)>();
  final allocate = Pointer<NativeFunction<AllocateNative>>.fromAddress(allocateAddress)
    .asFunction<Pointer<Uint8> Function(int)>();
  final free = Pointer<NativeFunction<FreeNative>>.fromAddress(freeAddress)
    .asFunction<void Function(Pointer<Uint8>)>();
  final unhandled = Pointer<NativeFunction<UnhandledNative>>.fromAddress(unhandledAddress)
    .asFunction<void Function(Pointer<Uint8>, int, Pointer<Uint8>, int)>();
  List<int> diagnostic(String text) {
    // Bound UTF8 encoding as well as native storage, retaining valid UTF8.
    const limit = 262144;
    return utf8.encode(text.length > limit ? '${text.substring(0, limit)}\n[truncated]' : text);
  }
  final errors = RawReceivePort((dynamic error) {
    final parts = error as List<dynamic>;
    final message = diagnostic(parts[0] as String);
    final stack = diagnostic(parts[1] as String? ?? '');
    Pointer<Uint8> messageBuffer = nullptr, stackBuffer = nullptr;
    try {
      if (message.isNotEmpty) messageBuffer = allocate(message.length);
      if (stack.isNotEmpty) stackBuffer = allocate(stack.length);
      if (messageBuffer != nullptr) messageBuffer.asTypedList(message.length).setAll(0, message);
      if (stackBuffer != nullptr) stackBuffer.asTypedList(stack.length).setAll(0, stack);
      unhandled(messageBuffer, messageBuffer == nullptr ? 0 : message.length,
                stackBuffer, stackBuffer == nullptr ? 0 : stack.length);
    } finally {
      if (messageBuffer != nullptr) free(messageBuffer);
      if (stackBuffer != nullptr) free(stackBuffer);
    }
  }, 'dm-unhandled-errors')..keepIsolateAlive = false;
  // Public Dart APIs; OOB setup is processed before the first business message.
  // A weak error port must not keep an otherwise finished executable alive.
  Isolate.current.addErrorListener(errors.sendPort);
  Isolate.current.setErrorsFatal(false);
  final requests = ReceivePort();
  requests.listen((dynamic message) async {
    final values = message as List<dynamic>;
    final id = values[0] as int, route = values[1] as String;
    final args = values[2] as List<dynamic>, count = args.length ~/ 2;
    Pointer<Uint8> buffer = nullptr;
    try {
      Object? result;
      int outputKind;
      bool nullable;
      switch (route) {
CASES
        default: throw const _Arguments();
      }
      int integer = 0;
      double real = 0;
      List<int> bytes = const [];
      if (result == null && nullable) {
        outputKind = 0;
      } else {
        switch (outputKind) {
          case 0: if (result != null) throw StateError('Expected void'); break;
          case 1: integer = (result as bool) ? 1 : 0; break;
          case 2: integer = result as int; break;
          case 3: real = result as double; break;
          case 4: bytes = utf8.encode(result as String); break;
          case 5: bytes = result as Uint8List; break;
          default: throw StateError('Unknown output kind');
        }
      }
      if (bytes.length > 1048576) throw StateError('Output exceeds 1 MiB');
      if (bytes.isNotEmpty) {
        buffer = allocate(bytes.length);
        if (buffer == nullptr) throw StateError('Allocation failed');
        buffer.asTypedList(bytes.length).setAll(0, bytes);
      }
      reply(id, 0, outputKind, integer, real, buffer, bytes.length, nullptr, 0, nullptr, 0);
    } on _Arguments {
      reply(id, 1, 0, 0, 0, nullptr, 0, nullptr, 0, nullptr, 0);
    } catch (error, stack) {
      final text = diagnostic(error.toString()), trace = diagnostic(stack.toString());
      Pointer<Uint8> message = nullptr, frames = nullptr;
      try {
        if (text.isNotEmpty) message = allocate(text.length);
        if (trace.isNotEmpty) frames = allocate(trace.length);
        if (message != nullptr) message.asTypedList(text.length).setAll(0, text);
        if (frames != nullptr) frames.asTypedList(trace.length).setAll(0, trace);
        reply(id, 5, 0, 0, 0, nullptr, 0, message, message == nullptr ? 0 : text.length,
              frames, frames == nullptr ? 0 : trace.length);
      } finally {
        if (message != nullptr) free(message);
        if (frames != nullptr) free(frames);
      }
    } finally {
      if (buffer != nullptr) free(buffer);
    }
  });
  return requests.sendPort.nativePort;
}
void main() {}
''';
