import 'dart:convert';
import 'dart:ffi';

import 'util.dart';

typedef _Command = Int32 Function(Int32, Pointer<Pointer<Char>>);
typedef _Call = int Function(int, Pointer<Pointer<Char>>);

// All command implementations are linked into this process. This interface
// neither loads a helper library nor extracts/spawns an executable.
class NativeCommands {
  static final _process = DynamicLibrary.process();
  static final _allocate = _process
      .lookupFunction<
        Pointer<Void> Function(IntPtr),
        Pointer<Void> Function(int)
      >('malloc');
  static final _free = _process
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('free');

  // dartdev's official VM-host protocol also mutates the process environment.
  // The linked JIT and child services must see the resolved telemetry settings.
  static void setEnvironment(String name, String? value) {
    Pointer<Char> string(String input) {
      final bytes = utf8.encode(input);
      final result = _allocate(bytes.length + 1).cast<Uint8>();
      if (result == nullptr) throw StateError('Environment allocation failed');
      result.asTypedList(bytes.length + 1).setAll(0, [...bytes, 0]);
      return result.cast<Char>();
    }

    final key = string(name);
    final data = value == null ? nullptr.cast<Char>() : string(value);
    try {
      final code = value == null
          ? _process.lookupFunction<
              Int32 Function(Pointer<Char>),
              int Function(Pointer<Char>)
            >('unsetenv')(key)
          : _process.lookupFunction<
              Int32 Function(Pointer<Char>, Pointer<Char>, Int32),
              int Function(Pointer<Char>, Pointer<Char>, int)
            >('setenv')(key, data, 1);
      if (code != 0)
        throw StateError('Cannot update environment variable $name');
    } finally {
      _free(key.cast<Void>());
      if (data != nullptr) _free(data.cast<Void>());
    }
  }

  static String backendSymbol(String target, String mode) {
    final platform = switch (target) {
      'macos-arm64' => 'macos',
      'android-arm64' => 'android',
      'ohos-arm64' => 'linux',
      'ios-arm64' || 'ios-simulator-arm64' => 'ios',
      _ => fail('Unsupported gen_snapshot target: $target'),
    };
    if (mode != 'release' && mode != 'profile')
      fail('Unsupported runtime mode: $mode');
    return 'dm_gen_snapshot_${platform}_$mode';
  }

  static int snapshot(String target, String mode, List<String> arguments) =>
      call(backendSymbol(target, mode), ['dmr gen_snapshot', ...arguments]);

  static int call(String symbol, List<String> arguments) {
    if (!_process.providesSymbol(symbol))
      fail('Native command $symbol is not statically linked into this dm');
    final function = _process.lookupFunction<_Command, _Call>(symbol);
    final pointers = <Pointer<Void>>[];
    Pointer<Void> allocate(int size) {
      final pointer = _allocate(size);
      if (pointer == nullptr)
        throw StateError('Native command argument allocation failed');
      pointers.add(pointer);
      return pointer;
    }

    try {
      final argv = allocate((arguments.length + 1) * sizeOf<Pointer<Char>>())
          .cast<Pointer<Char>>();
      for (final (index, argument) in arguments.indexed) {
        if (argument.contains('\u0000')) fail('Command argument contains NUL');
        final data = utf8.encode(argument);
        final value = allocate(data.length + 1).cast<Uint8>();
        value.asTypedList(data.length + 1).setAll(0, [...data, 0]);
        argv[index] = value.cast<Char>();
      }
      argv[arguments.length] = nullptr;
      return function(arguments.length, argv);
    } finally {
      for (final pointer in pointers.reversed) {
        _free(pointer);
      }
    }
  }
}
