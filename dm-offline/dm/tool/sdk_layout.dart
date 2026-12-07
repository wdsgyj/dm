// Build the SDK product with linked commands and external, standard-layout data.
import 'dart:io';

import 'package:dm_build/layout.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/resources.dart';
import 'package:dm/src/sdk_platforms.dart';
import 'package:dm/src/tool_wrappers.dart';
import 'package:dm/src/util.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption(
              'dm',
              mandatory: true,
              help:
                  'Self-contained bootstrap dm used to build the SDK product.',
            )
            ..addOption(
              'sdk',
              help: 'Bootstrap resource directory; defaults to resources carried by dm.',
            )
            ..addOption(
              'evidence-out',
              help:
                  'Build records outside the SDK; defaults to <out>-evidence.',
            )
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final project = OfflineLayout.fromScript(Platform.script).workspace;
  final out = Directory(args['out']).absolute.path;
  if (Directory(out).existsSync()) fail('Output already exists: $out');
  final evidence = Directory(args['evidence-out'] ?? '$out-evidence')
      .absolute
      .path;
  if (p.equals(out, evidence) ||
      p.isWithin(out, evidence) ||
      Directory(evidence).existsSync())
    fail('Use a new evidence directory outside the SDK');
  final dm = File(args['dm']).absolute;
  final resources = Resources.open(
    development: args['sdk'],
    executablePath: dm.path,
  );
  try {
    if (resources.sdkLayout)
      fail('Use bootstrap resources to build an SDK product.');
    requireFullSdkPlatforms(readJson(resources.path('sdk.json')));

    void copy(String source, String relative) {
      final target = File(p.join(out, relative))
        ..parent.createSync(recursive: true);
      File(source).copySync(target.path);
    }

    for (final file in Directory(
      resources.path('dart-sdk'),
    ).listSync(recursive: true).whereType<File>()) {
      if (p.basename(file.path) == '.DS_Store') continue;
      copy(file.path, p.relative(file.path, from: resources.path('dart-sdk')));
    }
    // Dart 3.14.2 ships no SDK-vendored packages. Older bootstrap inputs
    // predate this metadata file, so preserve that empty declaration explicitly.
    if (!File(p.join(out, 'sdk_packages.yaml')).existsSync()) {
      File(p.join(out, 'sdk_packages.yaml'))
          .writeAsStringSync('version: 1\nsdk: dart\npackages: []\n');
    }
    for (final folder in ['include', 'runtimes', 'licenses']) {
      for (final file in Directory(
        resources.path(folder),
      ).listSync(recursive: true).whereType<File>()) {
        if (p.basename(file.path) == '.DS_Store') continue;
        if (folder == 'include' &&
            [
              'analyze_snapshot_api.h',
              'dart_embedder_api.h',
            ].contains(p.basename(file.path)))
          continue;
        copy(file.path, p.relative(file.path, from: resources.root));
      }
    }
    // Platform Kernel files already live in lib/_internal; copy only if missing
    // and reject mismatches instead of silently selecting a different platform.
    for (final file in Directory(
      resources.path('platform'),
    ).listSync().whereType<File>()) {
      final target = p.join(out, 'lib/_internal', p.basename(file.path));
      if (File(target).existsSync() && hashFile(target) != hashFile(file.path))
        fail('Platform Kernel mismatch: $target');
      if (!File(target).existsSync())
        copy(file.path, p.join('lib/_internal', p.basename(file.path)));
    }
    copy(resources.path('standalone.c'), 'lib/_internal/dm/standalone.c');
    final sdk = readJson(resources.path('sdk.json'));
    sdk['layout'] = 'sdk-directory';
    sdk['bootstrap_archives'] = false;
    // Native command archives are needed to build dm, not to use its commands.
    sdk['native_commands'] = {
      for (final entry in (sdk['native_commands'] as Map).entries)
        entry.key: {
          ...Map<String, dynamic>.from(entry.value)
            ..remove('archive')
            ..remove('sha256'),
        },
    };
    saveJson(p.join(out, 'sdk.json'), sdk);
    final vendor = p.join(p.dirname(project), 'vendor');
    final docResources = p.join(vendor, 'dartdoc/lib/resources');
    for (final file in Directory(
      docResources,
    ).listSync(recursive: true).whereType<File>()) {
      copy(
        file.path,
        p.join(
          'bin/resources/dartdoc/resources',
          p.relative(file.path, from: docResources),
        ),
      );
    }
    final devtoolsAssets = p.join(
      vendor,
      'devtools_shared/sdk-assets/devtools',
    );
    for (final file in Directory(
      devtoolsAssets,
    ).listSync(recursive: true).whereType<File>()) {
      copy(
        file.path,
        p.join(
          'bin/resources/devtools',
          p.relative(file.path, from: devtoolsAssets),
        ),
      );
    }
    for (final package in Directory(vendor).listSync().whereType<Directory>()) {
      final license = File(p.join(package.path, 'LICENSE'));
      if (license.existsSync())
        copy(license.path, 'licenses/${p.basename(package.path)}-LICENSE');
    }
    copy(resources.path('licenses/Dart-LICENSE'), 'LICENSE');
    final notices =
        Directory(p.join(out, 'licenses')).listSync().whereType<File>().toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    File(p.join(out, 'THIRD_PARTY_NOTICES.txt')).writeAsStringSync(
      notices
          .map(
            (file) => '${p.basename(file.path)}\n\n${file.readAsStringSync()}',
          )
          .join('\n\n'),
    );
    File(p.join(out, 'revision'))
        .writeAsStringSync('${sdk['dart_revision']}\n');
    final build = p.join(evidence, 'compile');
    final runner = Runner(p.join(evidence, 'sdk-build'));
    await runner.run([
      dm.path,
      'run',
      'build',
      '-C',
      project,
      '-target',
      'macos-arm64',
      '-o',
      build,
      '-buildmode',
      'exe',
      '-link-tools',
      '-sdk',
      resources.root,
    ], 'build.log');
    final manifest = readJson(p.join(build, 'dm.manifest.json'));
    if (manifest['embedded_sdk_resources'] != false ||
        manifest['linked_sdk_tools'] != true)
      fail('SDK product must link tools without embedding resources');
    copy(p.join(build, 'dm'), 'bin/dm');
    File(p.join(build, 'dm.manifest.json'))
        .copySync(p.join(evidence, 'sdk-build/dm.manifest.json'));
    for (final file in Directory(
      p.join(build, 'logs'),
    ).listSync().whereType<File>()) {
      final record = File(
        p.join(evidence, 'sdk-build/logs', p.basename(file.path)),
      )..parent.createSync(recursive: true);
      file.copySync(record.path);
    }
    // Keep build analysis in maintenance evidence, not in the distributed SDK.
    final buildAnalysis = Directory(p.join(build, 'analysis'));
    if (buildAnalysis.existsSync()) {
      for (final file
          in buildAnalysis.listSync(recursive: true).whereType<File>()) {
        final record = File(
          p.join(
            evidence,
            'sdk-build/analysis',
            p.relative(file.path, from: buildAnalysis.path),
          ),
        )..parent.createSync(recursive: true);
        file.copySync(record.path);
      }
    }
    final nativeSymbols = Directory(p.join(build, 'symbols/native/dm.dSYM'));
    for (final file
        in nativeSymbols.listSync(recursive: true).whereType<File>()) {
      copy(
        file.path,
        p.join(
          'symbols/dm.dSYM',
          p.relative(file.path, from: nativeSymbols.path),
        ),
      );
    }
    // Retain this exact build's Dart symbol bundle before removing compile/.
    final dartSymbols = Map<String, String>.from(
      manifest['symbol_files']['dart'],
    );
    for (final relative in dartSymbols.keys) {
      copy(p.join(build, relative), relative);
    }
    // Evidence outlives compile/ and SDK publication may move the SDK itself.
    // Resolve product references against the accompanying SDK, never the deleted
    // compile directory; hashes of analysis files remain relative to sdk-build/.
    final indexPath = p.join(evidence, 'sdk-build/analysis/dm/index.json');
    if (File(indexPath).existsSync()) {
      final symbols = <String, String>{
        for (final file in Directory(
          p.join(out, 'symbols/dm.dSYM'),
        ).listSync(recursive: true).whereType<File>())
          p.relative(file.path, from: out): hashFile(file.path),
      };
      final index = readJson(indexPath);
      index['artifact'] = 'bin/dm';
      index['artifact_path_relative_to'] = 'sdk-directory';
      index['native_debug_files'] = symbols;
      index['dart_debug_files'] = dartSymbols;
      index['debug_file_paths_relative_to'] = 'sdk-directory';
      index['sdk_directory_note'] = 'Use the SDK whose layout.json/package.json accompanies this evidence.';
      saveJson(indexPath, index);
      manifest['artifact'] = 'bin/dm';
      manifest['artifact_path_relative_to'] = 'sdk-directory';
      manifest['native_debug_files'] = symbols;
      manifest['symbol_files'] = {'native': symbols, 'dart': dartSymbols};
      if (manifest['obfuscation_map'] != null) {
        manifest['obfuscation_map'] = p.relative(
          manifest['obfuscation_map'] as String,
          from: build,
        );
      }
      manifest['debug_file_paths_relative_to'] = 'sdk-directory';
      manifest['analysis_files']['analysis/dm/index.json'] = hashFile(
        indexPath,
      );
      saveJson(p.join(evidence, 'sdk-build/dm.manifest.json'), manifest);
    }
    Directory(build).deleteSync(recursive: true);
    await Process.run('/bin/chmod', ['755', p.join(out, 'bin/dm')]);
    await writeToolWrappers(p.join(out, 'bin'));
    await runner.run([p.join(out, 'bin/dm'), '--version'], 'version.log');
    File(p.join(out, 'README.md')).writeAsStringSync('''# dm SDK

macOS arm64 host; Dart 3.14.2, mobile/macOS arm64 AOT embedding.
`bin/dm` statically links all command implementations and its own Release runtime.
Build data is read directly from this SDK directory; it is not embedded in dm.
Other files in bin are shell dispatchers. Keep the SDK directory together when relocating it.
SDK sources and Kernel data are in lib; the embedding C API is in include.
Optimized runtime archives in runtimes retain native DWARF. Extract final-image symbols before stripping.
`symbols/dm.dSYM` contains dm's own native symbols; `symbols/dart/` retains its .dmsym Dart symbol bundle (DWARF plus obfuscation map). `-buildmode exe` produces final-image symbols automatically.
Bootstrap link archives remain in the offline project, not in this SDK.
`bin/dart ...` forwards to `bin/dm dart ...`; tool arguments retain their own syntax.
`bin/dmr help build`, `bin/dmr help test`, `bin/dmr help gen_snapshot` show command help.
`bin/dmr help` lists project commands; `bin/dm run help <command>` is equivalent.
`bin/dmr analyze` / `bin/dmr format` are equivalent to dart analyze / dart format, preserving all arguments and exit codes.
Short commands: b=build, t=test, g=gen_snapshot, a=analyze, f=format; help accepts these names too.
`bin/dmr symbolize -d app.dmsym [-i crash.log] [-o restored.log]` restores Dart AOT stacks; input/output default to stdin/stdout.
Use a positional input file or -text '<stack text>' instead of -i; -v writes details to stderr. See `bin/dmr help symbolize`.
`bin/dmr build -buildmode c-archive ...` builds combined AOT/runtime libraries.
`bin/dmr build ...` defaults to exe/release with obfuscation, the host target and ./build in the calling directory.
`bin/dmr test ...` builds and runs standalone AOT test suites, using the project's package:test.
Test outputs default to <project>/build/dmr-test; -C/-o/-mode/-v are supported.
build/test support -pipeline=+constant-obfuscation to enable string/byte recovery transforms;
-pipeline=-constant-obfuscation disables them. Default: off in both runtime modes.
Selectors are repeatable/comma-separated; the last setting per extension wins.
Pipeline diagnostics are stored in pipeline/<package>/<program>/, separate from logs/work/symbols/analysis.
constant-obfuscation writes report.json and report.txt with source locations, decisions, reasons and conversion percentages.
Reports count pre-TFA IR occurrences; nested constants use enclosing locations. They do not contain plaintext values or decoding keys.
Pipeline state and diagnostics participate in test cache validation; see dmr help build/test.
Unchanged suites reuse cached AOT executables; rebuilds replace old versions.
current/ retains only the latest run; suites/ retains one version per existing test file.
Test orchestration uses JIT; suites use AOT with assert disabled. Run pub get first.
Release obfuscates by default; Profile does not. Use -obfuscate/-no-obfuscate to override.
Build options use one dash: -C, -o, -target, -mode, -v, -ldflags, -sflags, -kflags.
-C selects the project without changing cwd or PWD. -v shows actual argument arrays per stage.
`bin/utils/gen_snapshot ...` forwards to legacy `bin/dm gen_snapshot ...` with original options.
Use `bin/dmr gen_snapshot --target=<target> --runtime-mode=<mode> ...` to select a backend.
Use `bin/dart --help` for official dartdev commands. Product debugging, mirrors and Native Assets hooks remain unsupported.
Xcode, Android NDK and OHOS Native SDK are supplied by the host and discovered automatically.
No dmr command or public BuildRequest accepts native toolchain paths; old -ndk/-ohos-sdk options are rejected.

## Native toolchain discovery (macOS ARM64 host)

Android: try ANDROID_NDK_HOME, then ANDROID_NDK_ROOT (NDK version directories).
Next try ndk/ under ANDROID_HOME, ANDROID_SDK_ROOT, then \$HOME/Library/Android/sdk.
Within each SDK, use the latest complete NDK by numeric Pkg.Revision in source.properties.
Require source.properties and clang, clang++, llvm-ar, llvm-nm, llvm-strip, llvm-objcopy
under toolchains/llvm/prebuilt/darwin-x86_64/bin.
Ignore empty settings and fall back from invalid/incomplete candidates.
If none works, the error lists searched paths and Android Studio SDK Manager > SDK Tools > NDK (Side by side) installation steps.

OHOS: try OHOS_NATIVE_HOME, then OHOS_NDK_HOME, then
/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native.
For each candidate, try the directory itself, native/, then openharmony/native/.
Require llvm/bin/{clang,clang++,llvm-ar,llvm-nm} and sysroot/usr/lib/aarch64-linux-ohos/libc.so.
Ignore empty settings and fall back from invalid/incomplete candidates.
If none works, the error lists searched paths and DevEco Studio SDK Manager installation steps.

Apple: use /usr/bin/xcrun with DEVELOPER_DIR when set, otherwise xcode-select.
SDK names: macosx (macos-arm64), iphoneos (ios-arm64), iphonesimulator (ios-simulator-arm64).
macOS needs Command Line Tools with the macOS SDK or full Xcode; iOS needs full Xcode and the platform SDK.
Missing Apple tools preserve xcrun diagnostics. Check xcode-select --print-path;
select Xcode with sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer and complete first launch/license setup.

Only the selected target needs a toolchain. exe/c-archive and Profile/Release share discovery rules.
dmr test uses the host Apple toolchain; dmr gen_snapshot only generates snapshots and needs no NDK/Xcode.
OHOS ARM64 exe and c-archive are included by default; Platform.operatingSystem is linux.
''');
    final files = <String, String>{};
    for (final file in Directory(
      out,
    ).listSync(recursive: true).whereType<File>()) {
      files[p.relative(file.path, from: out)] = hashFile(file.path);
    }
    saveJson(p.join(out, 'layout.json'), {
      'schema': 2,
      'layout': 'sdk-directory',
      'evidence_directory': p.relative(evidence, from: out),
      'bootstrap_dm_sha256': hashFile(dm.path),
      'dm_sha256': hashFile(p.join(out, 'bin/dm')),
      'files': files,
    });
    print('DM_SDK_LAYOUT_PASS $out');
  } finally {
    resources.close();
  }
}
