import 'dart:io';

void main() {
  if (Platform.executable.isEmpty ||
      Platform.executableArguments.any((value) => value.contains('\u0000'))) {
    throw StateError('Invalid standard Platform executable information');
  }
  print('MAINTENANCE_PASS');
}
