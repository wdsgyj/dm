import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:dm_calculator/calculator.dart';

@Native<Int64 Function(Int64, Int64)>(symbol: 'dm_test_add')
external int nativeAdd(int a, int b);

typedef CallbackNative = Int64 Function(Int64);

Future<void> main(List<String> args) async {
  print('ARGS=${jsonEncode(args)}; SUM=${add(20, 22)}');
  var assertions = false;
  assert(assertions = true);
  if (assertions) throw StateError('assertions must be disabled');
  if (args.contains('--ffi')) {
    final lib = DynamicLibrary.process();
    final call = lib
        .lookupFunction<Int64 Function(Int64, Int64), int Function(int, int)>(
          'dm_test_add',
        );
    final invoke = lib
        .lookupFunction<
          Int64 Function(Pointer<NativeFunction<CallbackNative>>, Int64),
          int Function(Pointer<NativeFunction<CallbackNative>>, int)
        >('dm_test_callback');
    final callback = NativeCallable<CallbackNative>.isolateLocal(
      (int value) => value * 7,
      exceptionalReturn: -1,
    );
    try {
      if (call(2, 3) != 5 ||
          nativeAdd(4, 5) != 9 ||
          invoke(callback.nativeFunction, 6) != 42)
        throw StateError('FFI mismatch');
      print('FFI_PASS');
    } finally {
      callback.close();
    }
  }
  if (args.isNotEmpty && args.first == '--exit') exit(int.parse(args[1]));
  if (args.isNotEmpty && args.first == '--exit-code') {
    Timer(const Duration(milliseconds: 2), () {
      exitCode = int.parse(args[1]);
    });
  }
  if (args.contains('--fail')) throw StateError('DM_EXPECTED_MAIN_ERROR');
  if (args.contains('--unhandled'))
    Timer(const Duration(milliseconds: 2), () {
      throw StateError('DM_EXPECTED_GLOBAL_ERROR');
    });
  await Future<void>.delayed(const Duration(milliseconds: 1));
  print('MAIN_DONE');
  Timer(const Duration(milliseconds: 10), () {
    print('LAST_TIMER');
  });
}
