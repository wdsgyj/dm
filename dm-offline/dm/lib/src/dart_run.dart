import 'native_commands.dart';

// Dartdev's native driver has already separated VM options from application
// arguments. Do not normalize their spelling or consume extra values here.
// execv enters the linked JIT before VM startup and preserves PID/stdio/env.
Future<int> runDartProgram(List<String> arguments) async {
  NativeCommands.replaceProcess(['dartvm', ...arguments]);
}
