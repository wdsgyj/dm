import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

Future<void> main() async {
  final inputs = jsonDecode(await stdin.transform(utf8.decoder).join()) as List;
  stdout.write(jsonEncode([for (final input in inputs) loadYaml(input as String)]));
}
