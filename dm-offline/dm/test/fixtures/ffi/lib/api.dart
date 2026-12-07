import 'dart:ffi';

@Native<Int64 Function(Int64, Int64)>(symbol: 'dm_test_add')
external int nativeAdd(int a, int b);

typedef CallbackNative = Int64 Function(Int64);

String check() {
  final library = DynamicLibrary.process();
  final add = library
      .lookupFunction<Int64 Function(Int64, Int64), int Function(int, int)>(
        'dm_test_add',
      );
  final invoke = library
      .lookupFunction<
        Int64 Function(Pointer<NativeFunction<CallbackNative>>, Int64),
        int Function(Pointer<NativeFunction<CallbackNative>>, int)
      >('dm_test_callback');
  final callback = NativeCallable<CallbackNative>.isolateLocal(
    (int value) => value * 7,
    exceptionalReturn: -1,
  );
  try {
    if (add(2, 3) != 5 ||
        nativeAdd(4, 5) != 9 ||
        invoke(callback.nativeFunction, 6) != 42) {
      throw StateError('iOS FFI result mismatch');
    }
    return 'IOS_FFI_PASS';
  } finally {
    callback.close();
  }
}
