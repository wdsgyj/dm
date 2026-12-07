import 'package:dm_calculator/calculator.dart';

int answer() => add(20, 22);

String? nullable(String? value, [int times = 1]) =>
    value == null ? null : value * times;
