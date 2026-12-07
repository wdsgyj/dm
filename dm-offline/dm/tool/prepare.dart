// SDK maintainer task: compile the common C core against pinned official VMs.
// Python is used only by the separate upstream GN build, never by dm.
import 'dart:convert';
import 'dart:io';

import 'package:dm_build/layout.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/compiler.dart';
import 'package:dm/src/util.dart';
import 'package:dm/src/ohos_toolchain.dart';

Future<void> main(List<String> args) async {
  final ohosOnly = args.contains('--ohos-only');
  final positional = args.where((arg) => arg != '--ohos-only').toList();
  final root =
      Platform.environment['DM_ROOT'] ??
      p.join(OfflineLayout.fromScript(Platform.script).output, 'native');
  final output = positional.isEmpty
      ? p.join(
          OfflineLayout.fromScript(Platform.script).output,
          'resources/rebuilt',
        )
      : Directory(positional.first).absolute.path;
  Directory(output).createSync(recursive: true);
  final runner = Runner(
    p.join(OfflineLayout.fromScript(Platform.script).output, 'logs/prepare'),
  );
  final source = p.join(root, 'projects/upstream/dart-sdk-stable');
  final core = p.join(root, 'projects/runtime/core');
  final dart = p.join(root, 'toolchains/dart-sdk');
  final icuData = p.join(source, 'third_party/icu/flutter/icudtl.dat');
  final icuHash = File(p.join(core, 'icu_data.sha256'))
      .readAsStringSync()
      .trim();
  if (hashFile(icuData) != icuHash)
    fail('Locked runtime ICU data checksum mismatch');

  void copy(String from, String to) {
    final file = File(p.join(output, to));
    file.parent.createSync(recursive: true);
    File(from).copySync(file.path);
  }

  for (final legacy in ['tools', 'dart-sdk', 'include']) {
    final folder = Directory(p.join(output, legacy));
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  }
  for (final file in Directory(
    p.join(dart, 'lib'),
  ).listSync(recursive: true).whereType<File>()) {
    copy(
      file.path,
      p.join('dart-sdk/lib', p.relative(file.path, from: p.join(dart, 'lib'))),
    );
  }
  copy(p.join(dart, 'version'), 'dart-sdk/version');
  copy(p.join(dart, 'sdk_packages.yaml'), 'dart-sdk/sdk_packages.yaml');
  for (final mode in ['product', '']) {
    final name = 'vm_platform${mode.isEmpty ? '' : '_$mode'}.dill';
    copy(p.join(dart, 'lib/_internal', name), 'platform/$name');
  }
  for (final file in Directory(
    p.join(core, 'include'),
  ).listSync(recursive: true).whereType<File>()) {
    copy(
      file.path,
      p.join('include', p.relative(file.path, from: p.join(core, 'include'))),
    );
  }
  final publicHeaders = p.join(source, 'runtime/include');
  for (final file in Directory(
    publicHeaders,
  ).listSync(recursive: true).whereType<File>()) {
    final relative = p.relative(file.path, from: publicHeaders);
    if (!relative.startsWith('bin/') &&
        !['analyze_snapshot_api.h', 'dart_embedder_api.h'].contains(relative) &&
        (relative.endsWith('.h') || relative.endsWith('.c'))) {
      copy(file.path, 'include/$relative');
    }
  }
  final publicHeadersId = hashBytes(
    utf8.encode(
      jsonEncode({
        for (final name in [
          'dart_api.h',
          'dart_native_api.h',
          'dart_tools_api.h',
          'dm_api.h',
        ])
          name: hashFile(p.join(output, 'include', name)),
      }),
    ),
  );
  copy(p.join(root, 'projects/runtime/tools/standalone.c'), 'standalone.c');
  copy(p.join(source, 'LICENSE'), 'licenses/Dart-LICENSE');
  copy(
    p.join(root, 'docs/upstream/Binaryen-LICENSE'),
    'licenses/Binaryen-LICENSE',
  );
  for (final entry in {
    'libcxx': 'third_party/libcxx/LICENSE.TXT',
    'libcxxabi': 'third_party/libcxxabi/LICENSE.TXT',
    'BoringSSL': 'third_party/boringssl/src/LICENSE',
    'ICU': 'third_party/icu/LICENSE',
    'zlib': 'third_party/zlib/LICENSE',
    'double-conversion': 'third_party/double-conversion/COPYING',
    'cpu_features': 'third_party/cpu_features/src/LICENSE',
    'Perfetto': 'third_party/perfetto/src/LICENSE',
    'args': 'third_party/pkg/core/pkgs/args/LICENSE',
    'crypto': 'third_party/pkg/core/pkgs/crypto/LICENSE',
    'collection': 'third_party/pkg/core/pkgs/collection/LICENSE',
    'path': 'third_party/pkg/core/pkgs/path/LICENSE',
    'yaml': 'third_party/pkg/tools/pkgs/yaml/LICENSE',
    'source_span': 'third_party/pkg/tools/pkgs/source_span/LICENSE',
    'string_scanner': 'third_party/pkg/tools/pkgs/string_scanner/LICENSE',
    'term_glyph': 'third_party/pkg/tools/pkgs/term_glyph/LICENSE',
  }.entries) {
    copy(p.join(source, entry.value), 'licenses/${entry.key}-LICENSE');
  }
  final packageConfig = File(
    p.join(
      Platform.environment['DM_DART_PROJECT'] ??
          OfflineLayout.fromScript(Platform.script).workspace,
      '.dart_tool/package_config.json',
    ),
  );
  for (final package in readJson(packageConfig.path)['packages'] as List) {
    if (package['name'] == 'dm') continue;
    final root = packageConfig.uri.resolve(package['rootUri']).toFilePath();
    final license = File(p.join(root, 'LICENSE'));
    if (license.existsSync())
      copy(license.path, 'licenses/${package['name']}-LICENSE');
  }
  final vendor = p.join(p.dirname(packageConfig.parent.parent.path), 'vendor');
  final docResources = p.join(vendor, 'dartdoc/lib/resources');
  for (final file in Directory(
    docResources,
  ).listSync(recursive: true).whereType<File>()) {
    copy(
      file.path,
      p.join(
        'dart-sdk/bin/resources/dartdoc/resources',
        p.relative(file.path, from: docResources),
      ),
    );
  }
  final devtoolsAssets = p.join(vendor, 'devtools_shared/sdk-assets/devtools');
  for (final file in Directory(
    devtoolsAssets,
  ).listSync(recursive: true).whereType<File>()) {
    copy(
      file.path,
      p.join(
        'dart-sdk/bin/resources/devtools',
        p.relative(file.path, from: devtoolsAssets),
      ),
    );
  }
  final coreFiles =
      Directory(core).listSync(recursive: true).whereType<File>().toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  final coreHash = hashBytes([
    for (final file in coreFiles) ...[
      ...utf8.encode(p.relative(file.path, from: core)),
      ...file.readAsBytesSync(),
    ],
  ]);
  final sdk = ohosOnly
      ? readJson(p.join(output, 'sdk.json'))
      : <String, dynamic>{
          'schema': 3,
          'abi': 8,
          'protocol': 4,
          'dart_revision': '00891b1a251ec6b56a9819c6e2fedad7a9de5372',
          'core_sha256': coreHash,
          'runtimes': <String, dynamic>{},
          'native_commands': <String, dynamic>{},
        };
  final cxxConfig = p.join(
    source,
    'build/secondary/third_party/libcxx/config/__config_site',
  );
  final cxxSettings = File(cxxConfig).readAsStringSync();
  final cxxAbi = <String, dynamic>{
    'namespace': RegExp(
      r'^#define _LIBCPP_ABI_NAMESPACE (\S+)$',
      multiLine: true,
    ).firstMatch(cxxSettings)!.group(1),
    'version': int.parse(
      RegExp(
        r'^#define _LIBCPP_ABI_VERSION (\d+)$',
        multiLine: true,
      ).firstMatch(cxxSettings)!.group(1)!,
    ),
    'config_sha256': hashFile(cxxConfig),
  };
  if (ohosOnly && jsonEncode(sdk['bundled_cxx_abi']) != jsonEncode(cxxAbi))
    fail(
      'Incremental OHOS preparation requires matching C++ ABI configuration',
    );
  sdk['bundled_cxx_abi'] = cxxAbi;
  sdk['icu_data_sha256'] = icuHash;
  sdk['extension_api'] = {
    'major': 1,
    'minor': 0,
    'public_headers_id': publicHeadersId,
  };
  if (ohosOnly && sdk['core_sha256'] != coreHash)
    fail('Incremental OHOS preparation requires matching core sources');
  for (final platform
      in (ohosOnly ? ['linux'] : ['macos', 'android', 'ios', 'linux'])) {
    for (final mode in ['release', 'profile']) {
      final folder = p.join(
        root,
        'toolchains/inprocess',
        '$platform-arm64-$mode',
      );
      final info = readJson(p.join(folder, 'build.json'));
      final archive = p.join(folder, 'libbackend.a');
      if (info['archive_sha256'] != hashFile(archive))
        fail('Native command archive checksum mismatch: $folder');
      final destination = 'native/libgen_snapshot-$platform-$mode.a';
      copy(archive, destination);
      sdk['native_commands'][info['symbol']] = {
        'archive': destination,
        'sha256': hashFile(archive),
        'target': info['target'],
        'runtime_mode': mode,
        'cli_symbol': info['cli_symbol'],
      };
    }
  }
  for (final entry
      in (ohosOnly
              ? <String, String>{}
              : {
                  'dartaotruntime': 'libdartaotruntime-driver.a',
                  'wasm-opt': 'libwasm-opt.a',
                  'dartvm': 'libdartvm.a',
                })
          .entries) {
    final folder = p.join(root, 'toolchains/inprocess', entry.key);
    final info = readJson(p.join(folder, 'build.json'));
    final archive = p.join(folder, entry.value);
    if (info['archive_sha256'] != hashFile(archive))
      fail('Native command checksum mismatch: $folder');
    final destination = 'native/${entry.value}';
    copy(archive, destination);
    sdk['native_commands'][info['symbol']] = {
      'archive': destination,
      'sha256': hashFile(archive),
      'command': info['command'],
      'dispatch': info['dispatch'],
      if (info['jit_capabilities'] != null)
        'jit_capabilities': info['jit_capabilities'],
      if (info['linked_service_snapshot'] != null)
        'linked_service_snapshot': info['linked_service_snapshot'],
    };
  }
  final header = File(p.join(source, 'runtime/include/dart_api.h'))
      .readAsStringSync();
  sdk['snapshot_symbols'] = {
    for (final e in {
      'data': 'kSnapshotDataAsmSymbol',
      'text': 'kSnapshotTextAsmSymbol',
    }.entries)
      e.key: RegExp(
        '^#define ${e.value} ("[^"]+")',
        multiLine: true,
      ).firstMatch(header)!.group(1),
  };
  final sdkRoot =
      Platform.environment['ANDROID_HOME'] ??
      Platform.environment['ANDROID_SDK_ROOT'] ??
      p.join(Platform.environment['HOME']!, 'Library/Android/sdk');
  final installed = Directory(p.join(sdkRoot, 'ndk')).existsSync()
      ? Directory(p.join(sdkRoot, 'ndk'))
            .listSync()
            .whereType<Directory>()
            .toList()
      : <Directory>[];
  installed.sort((a, b) => a.path.compareTo(b.path));
  final ndk =
      Platform.environment['ANDROID_NDK_HOME'] ??
      Platform.environment['ANDROID_NDK_ROOT'] ??
      (installed.isEmpty ? '' : installed.last.path);
  final llvm = p.join(ndk, 'toolchains/llvm/prebuilt/darwin-x86_64/bin');
  for (final target in (ohosOnly ? ['ohos-arm64'] : targets.keys)) {
    sdk['runtimes'][target] = <String, dynamic>{};
    for (final mode in ['release', 'profile']) {
      final base = p.join(root, 'toolchains/upstream', target);
      final upstream = Directory(p.join(base, mode)).existsSync()
          ? p.join(base, mode)
          : base;
      if (mode == 'profile' && upstream == base)
        fail('Missing required runtime: $target/profile');
      final runtime = p.join(upstream, 'libdm_runtime.a');
      if (!File(runtime).existsSync())
        fail('Missing required runtime: $target/$mode');
      final metadataPath = p.join(upstream, androidMetadata(target));
      final upstreamMetadata = readJson(metadataPath);
      if (upstreamMetadata['gn_args']['verify_sdk_hash'] != true)
        fail('Upstream SDK hash verification is disabled: $target/$mode');
      if (upstreamMetadata['native_debug_info'] != 'embedded-dwarf')
        fail(
          'Upstream runtime is missing native DWARF: $target/$mode; rebuild the optimized archive without stripping',
        );
      final buildId =
          'dm-abi8-${sdk['dart_revision']}-$target-$mode-${coreHash.substring(0, 16)}';
      final targetDir = p.join(output, 'runtimes', target, mode);
      Directory(targetDir).createSync(recursive: true);
      final objects = <String>[];
      final android = target == 'android-arm64';
      final ohos = target == 'ohos-arm64';
      final elf = android || ohos;
      final ohosSdk = ohos
          ? findOhosNativeSdk(
              (Platform.environment['DM_OHOS_SDK'] ?? '').trim().isEmpty
                  ? null
                  : Platform.environment['DM_OHOS_SDK'],
            )
          : null;
      final (appleSdk, triple, _) = targets[target]!;
      final cc = elf
          ? p.join(llvm, 'clang++')
          : (await runner.run([
              '/usr/bin/xcrun',
              '--sdk',
              appleSdk,
              '--find',
              'clang++',
            ], 'find-$target.log')).trim();
      final flags = elf
          ? [
              '--target=$triple',
              '-fPIC',
              if (ohos) ...[
                '--sysroot=${p.join(ohosSdk!, 'sysroot')}',
                '-D__MUSL__',
                '-D__OHOS__',
                '-D_LIBCPP_HAS_MUSL_LIBC',
              ],
            ]
          : [
              '-target',
              triple,
              '-isysroot',
              (await runner.run([
                '/usr/bin/xcrun',
                '--sdk',
                appleSdk,
                '--show-sdk-path',
              ], 'sysroot-$target.log')).trim(),
            ];
      final coreSources = [
        ...Directory(p.join(core, 'src'))
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.cc')),
        // Native asset callbacks use the same locked upstream implementation.
        File(p.join(source, 'runtime/bin/native_assets_api_impl.cc')),
      ];
      for (final file in coreSources) {
        final obj = p.join(
          targetDir,
          '${p.basenameWithoutExtension(file.path)}.o',
        );
        await runner.run([
          cc,
          ...flags,
          '-std=c++20',
          '-fno-exceptions',
          '-fno-rtti',
          '-Wall',
          '-Wextra',
          '-Werror',
          '-O2',
          '-g',
          '-fvisibility=hidden',
          '-DHOST_ARCH_ARM64',
          '-DTARGET_ARCH_ARM64',
          if (mode == 'profile') '-DSUPPORT_PERFETTO',
          if (mode == 'release') '-DPRODUCT',
          '-DDART_PRECOMPILED_RUNTIME',
          '-DDM_RUNTIME_BUILD_ID=${jsonEncode(buildId)}',
          '-DDM_PUBLIC_HEADERS_ID=${jsonEncode(publicHeadersId)}',
          '-DDM_DART_REVISION=${jsonEncode(sdk['dart_revision'])}',
          '-DDM_TARGET_ABI=${jsonEncode(target)}',
          '-isystem',
          p.join(source, 'runtime/include'),
          '-isystem',
          p.join(source, 'runtime'),
          '-isystem',
          p.join(source, 'third_party/boringssl/src/include'),
          '-I${p.join(core, 'include')}',
          '-I${p.join(core, 'src')}',
          '-isystem',
          p.join(source, 'third_party/icu/source/common'),
          if (p.basename(file.path) == 'icu_data.cc')
            '-DDM_ICU_DATA_FILE=${jsonEncode(icuData)}',
          if (elf) ...[
            '-fno-exceptions',
            '-fno-rtti',
            '-nostdinc++',
            '-D_LIBCPP_DISABLE_AVAILABILITY=1',
            '-isystem',
            p.join(source, 'third_party/libcxx/include'),
            '-isystem',
            p.join(source, 'third_party/libcxxabi/include'),
            '-isystem',
            p.join(source, 'build/secondary/third_party/libcxx/config'),
          ],
          if (p.basename(file.path) == 'native_assets_api_impl.cc')
            '-Wno-unused-parameter',
          '-c',
          file.path,
          '-o',
          obj,
        ], '$target-$mode-${p.basename(file.path)}.log');
        objects.add(obj);
      }
      final archive = p.join(targetDir, 'libdm_runtime.a');
      final inputs = [
        ...objects,
        runtime,
        if (target != 'macos-arm64') p.join(upstream, 'libdm_cxx.a'),
      ];
      if (File(archive).existsSync()) File(archive).deleteSync();
      if (elf) {
        final work = Directory.systemTemp.createTempSync('dm-runtime-ar-');
        try {
          final lines = ['create result.a'];
          for (final (i, path) in inputs.indexed) {
            final name = 'input$i${p.extension(path)}';
            Link(p.join(work.path, name)).createSync(path);
            lines.add('${path.endsWith('.a') ? 'addlib' : 'addmod'} $name');
          }
          await runner.run(
            [p.join(llvm, 'llvm-ar'), '-M'],
            '$target-$mode-archive.log',
            cwd: work.path,
            input: '${[...lines, 'save', 'end'].join('\n')}\n',
          );
          File(p.join(work.path, 'result.a')).copySync(archive);
        } finally {
          work.deleteSync(recursive: true);
        }
      } else {
        await runner.run([
          '/usr/bin/xcrun',
          'libtool',
          '-static',
          '-o',
          archive,
          ...inputs,
        ], '$target-$mode-archive.log');
      }
      for (final obj in objects) {
        File(obj).deleteSync();
      }
      sdk['runtimes'][target][mode] = {
        'archive': p.relative(archive, from: output),
        'sha256': hashFile(archive),
        'build_id': buildId,
        'native_debug_info': 'embedded-dwarf',
        'optimized': true,
      };
      stdout.writeln('Prepared $target/$mode');
    }
  }
  saveJson(p.join(output, 'sdk.json'), sdk);
  final bundle = File(p.join(output, 'resources.dm'));
  if (bundle.existsSync()) bundle.deleteSync();
}

String androidMetadata(String target) =>
    target == 'android-arm64' ? 'runtime-result.json' : 'build.json';
