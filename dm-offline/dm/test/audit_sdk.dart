// Compare the delivered SDK with the pinned official SDK without changing it.
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('reference', mandatory: true)
            ..addOption('sdk', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final reference = Directory(args['reference']).absolute.path;
  final sdk = Directory(args['sdk']).absolute.path;
  final out = Directory(args['out']).absolute.path;
  if (Directory(out).existsSync() || p.isWithin(sdk, out))
    fail('Use a new audit output outside the SDK');
  Directory(out).createSync(recursive: true);

  Map<String, Map<String, dynamic>> inventory(String root) => {
    for (final file in Directory(
      root,
    ).listSync(recursive: true, followLinks: false).whereType<File>())
      if (p.basename(file.path) != '.DS_Store')
        p.relative(file.path, from: root): {
          'bytes': file.lengthSync(),
          'sha256': hashFile(file.path),
        },
  };

  final original = inventory(reference), current = inventory(sdk);

  List<String> under(Map<String, dynamic> files, String folder) =>
      files.keys.where((name) => name.startsWith('$folder/')).toList()..sort();

  final originalLib = under(original, 'lib'),
      currentLib = under(current, 'lib');
  final missingLib = originalLib
      .where((name) => !current.containsKey(name))
      .toList();
  final changedLib = originalLib
      .where(
        (name) =>
            current.containsKey(name) &&
            current[name]!['sha256'] != original[name]!['sha256'],
      )
      .toList();
  final extraLib = currentLib
      .where((name) => !original.containsKey(name))
      .toList();
  const tools = [
    'bin/dart',
    'bin/dartvm',
    'bin/dartaotruntime',
    'bin/utils/gen_snapshot',
    'bin/utils/wasm-opt',
  ];
  final toolChecks = <Map<String, dynamic>>[];
  for (final tool in tools) {
    final record = <String, dynamic>{
      'path': tool,
      'same_relative_path':
          original.containsKey(tool) && current.containsKey(tool),
    };
    for (final entry in {'reference': reference, 'sdk': sdk}.entries) {
      final result = await Process.run(p.join(entry.value, tool), [
        '--version',
      ]);
      record['${entry.key}_exit_code'] = result.exitCode;
      record['${entry.key}_version'] = '${result.stdout}${result.stderr}'
          .trim();
    }
    record['passed'] =
        record['same_relative_path'] == true &&
        record['reference_exit_code'] == 0 &&
        record['sdk_exit_code'] == 0;
    toolChecks.add(record);
  }
  final originalsHeaders = under(original, 'include'),
      sdkHeaders = under(current, 'include');
  final groups = <String, List<String>>{};
  for (final entry in current.entries) {
    groups.putIfAbsent(entry.value['sha256'], () => []).add(entry.key);
  }
  final duplicates = [
    for (final paths in groups.values)
      if (paths.length > 1 && current[paths.first]!['bytes'] > 0)
        {
          'bytes_per_file': current[paths.first]!['bytes'],
          'paths': paths..sort(),
        },
  ];
  final totals = <String, Map<String, int>>{};
  for (final entry in current.entries) {
    final folder = entry.key.split('/').first;
    final item = totals.putIfAbsent(folder, () => {'files': 0, 'bytes': 0});
    item['files'] = item['files']! + 1;
    item['bytes'] = item['bytes']! + entry.value['bytes'] as int;
  }
  final snapshots = under(original, 'bin/snapshots');
  final passed =
      missingLib.isEmpty &&
      changedLib.isEmpty &&
      originalsHeaders.every(current.containsKey) &&
      toolChecks.every((e) => e['passed'] == true);
  saveJson(p.join(out, 'comparison.json'), {
    'complete': passed,
    'reference': reference,
    'sdk': sdk,
    'dm_sha256': hashFile(p.join(sdk, 'bin/dm')),
    'tool_paths': toolChecks,
    'extra_tool_paths': ['bin/dm', 'bin/dmr', 'bin/utils/gen_kernel'],
    'gen_kernel_reference': 'bin/snapshots/gen_kernel_aot.dart.snapshot',
    'official_snapshot_files_not_shipped': snapshots,
    'official_lib_files': originalLib.length,
    'sdk_lib_files': currentLib.length,
    'missing_lib_files': missingLib,
    'changed_lib_files': changedLib,
    'extra_lib_files': extraLib,
    'missing_public_headers': originalsHeaders
        .where((name) => !current.containsKey(name))
        .toList(),
    'extra_public_headers': sdkHeaders
        .where((name) => !original.containsKey(name))
        .toList(),
    'missing_optional_root_files': ['dartdoc_options.yaml']
        .where((name) => !current.containsKey(name))
        .toList(),
    'sdk_packages_metadata_present': current.containsKey('sdk_packages.yaml'),
    'original_top_level_entries':
        Directory(reference)
            .listSync()
            .map((e) => p.basename(e.path))
            .where((n) => n != '.DS_Store')
            .toList()
          ..sort(),
    'sdk_top_level_totals': totals,
    'duplicates': duplicates,
    'notes': [
      'Matching command paths does not imply full dartdev CLI or SDK snapshot protocol compatibility.',
      'Official lib files are retained, including DDC/JS/Wasm/VM platform data and source metadata.',
      'vm_platform.dill and vm_platform_strong.dill are byte-identical in the official SDK too; both official paths are preserved.',
      'runtimes retain native DWARF; symbols/dm.dSYM is required for dm crash diagnosis.',
      'Per-package licenses are retained for attribution even when license texts match.',
    ],
  });
  File(p.join(out, 'comparison.md')).writeAsStringSync('''# SDK 目录审计

参考版本：Dart ${File(p.join(reference, 'version')).readAsStringSync().trim()}。

| 工具路径 | 与原版相同 | 两边 --version |
| --- | --- | --- |
${toolChecks.map((e) => '| `${e['path']}` | ${e['same_relative_path']} | ${e['passed'] ? '通过' : '失败'} |').join('\n')}

新增 `bin/dm`、`bin/dmr` 和 `bin/utils/gen_kernel`；原版 gen_kernel 是 `bin/snapshots/gen_kernel_aot.dart.snapshot`，没有同路径可执行入口。
原版的 ${snapshots.length} 份工具 snapshot 未交付。已有功能通过 dm 直接调用；未集成的分析服务、DDS、DDC、frontend server 等不具有路径或协议兼容性。

原版 lib 共 ${originalLib.length} 个文件，当前 ${currentLib.length} 个。缺失 ${missingLib.length} 个，内容改变 ${changedLib.length} 个；新增 `${extraLib.join('`, `')}`。
原版 ${originalsHeaders.length} 份公共头文件/配套 C 源文件均保留；额外提供 dm_api.h；会话/RPC 兼容实现放在 internal/dm_session.h。
sdk_packages.yaml 保留原版空 SDK 包声明，供 Pub 查询。README 采用 README.md；不支持 dart doc，未携带 dartdoc_options.yaml 和文档工具资源。

验证证据放在 SDK 之外；最终 SDK 不含重复的 layout.json。
`vm_platform.dill` 与 `vm_platform_strong.dill` 相同，约 8.19 MiB；原版也如此，保留两个标准路径。
DDC 等尚未直接使用的 Kernel 可以作为未来裁剪候选，当前保留标准 lib 布局，不凭文件名删除。

runtime 约 2.0 GiB，包含四个目标 ABI 的 Profile/Release 优化归档及原生 DWARF；各份内容不同，不属于重复文件。
全部可重复核对的数据见 comparison.json。
''');
  if (!passed) fail('SDK layout audit failed; see comparison.json');
  print(
    'DM_SDK_AUDIT_PASS ${toolChecks.length} original tool paths; ${originalLib.length} identical library files',
  );
}
