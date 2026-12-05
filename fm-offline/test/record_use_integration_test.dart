import 'dart:convert';
import 'dart:io' as io;

import 'package:file/local.dart' as local;
import 'package:flutter_tools/src/artifacts.dart';
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/build_system/build_system.dart';
import 'package:flutter_tools/src/build_system/targets/icon_tree_shaker.dart';
import 'package:flutter_tools/src/devfs.dart';
import 'package:process/process.dart';
import 'package:record_use/record_use.dart';
import 'package:test/test.dart';

import '../build/workspace/flutter/packages/flutter_tools/test/src/fakes.dart';

class _HostArtifacts extends FakeArtifacts {
  _HostArtifacts(this.fontSubset);
  final String fontSubset;

  @override
  String getArtifactPath(
    Artifact artifact, {
    TargetPlatform? platform,
    BuildMode? mode,
    EnvironmentType? environmentType,
  }) => artifact == Artifact.fontSubset
      ? fontSubset
      : throw StateError('Unexpected artifact: $artifact');
}

void main() {
  final root = io.Platform.environment['FM_TEST_ROOT']!;
  final sdk = io.Platform.environment['FM_TEST_DM_SDK']!;
  const fs = local.LocalFileSystem();
  const processes = LocalProcessManager();
  final flutter = '$root/build/workspace/flutter';
  final output = fs.directory('$root/build/tests/record-use');
  output.createSync(recursive: true);
  final config = jsonDecode(
    fs
        .file('$root/build/tests/flutter-tools/package_config.json')
        .readAsStringSync(),
  ) as Map<String, dynamic>;
  final packages = config['packages'] as List<dynamic>;
  for (final entry in <String, String>{
    'flutter': '$flutter/packages/flutter',
    'sky_engine': '$root/build/artifacts/fm_host_tools_arm64/sky_engine',
  }.entries) {
    packages.removeWhere((dynamic item) => item['name'] == entry.key);
    packages.add(<String, String>{
      'name': entry.key,
      'rootUri': Uri.directory(entry.value).toString(),
      'packageUri': 'lib/',
      'languageVersion': '3.10',
    });
  }
  final packageConfig = output.childFile('package_config.json')
    ..writeAsStringSync(jsonEncode(config));

  for (final target in <String>['android', 'ios']) {
    for (final scenario in <String>[
      'const',
      'non-const',
      'dynamic',
      'package-font',
    ]) {
      test('$target Release $scenario records icons and subsets real font', () async {
        final scenarioDirectory = output.childDirectory('$target-$scenario')
          ..createSync(recursive: true);
        final artifacts = _HostArtifacts(
          '$root/build/artifacts/fm_host_tools_arm64/font-subset',
        );
        final logger = BufferLogger.test();
        final environment = Environment.test(
          scenarioDirectory,
          buildDir: scenarioDirectory,
          defines: <String, String>{
            kBuildMode: 'release',
            kIconTreeShakerFlag: 'true',
          },
          fileSystem: fs,
          logger: logger,
          artifacts: artifacts,
          processManager: processes,
        );
        final directory = environment.buildDir..createSync(recursive: true);
        final recordingsFile = directory.childFile('recorded_uses.json');
        if (recordingsFile.existsSync()) {
          recordingsFile.deleteSync();
        }
        final String expression = switch (scenario) {
          'const' => "const IconData(0xe88a, fontFamily: 'MaterialIcons')",
          'non-const' => "IconData(0xe88a, fontFamily: 'MaterialIcons')",
          'dynamic' => "IconData(DateTime.now().millisecondsSinceEpoch, fontFamily: 'MaterialIcons')",
          _ => "const IconData(0xe88a, fontFamily: 'MaterialIcons', fontPackage: 'fm_icons')",
        };
        final source = directory.childFile('main.dart')
          ..writeAsStringSync('''
import 'package:flutter/src/widgets/icon_data.dart';
@staticIconProvider
abstract final class UnusedIcons {
  static const unused = IconData(0xe8b6, fontFamily: 'MaterialIcons');
}
void main() {
  final icon = $expression;
  print(icon);
}
''');
        final kernel = directory.childFile('app.dill');
        final platform =
            '$root/build/artifacts/fm_${target}_release_arm64/flutter_patched_sdk';
        final command = <String>[
          '$sdk/bin/dartaotruntime',
          '$sdk/bin/snapshots/frontend_server_aot.dart.snapshot',
          '--sdk-root=$platform',
          '--platform=platform_strong.dill',
          '--target=flutter',
          '--target-os=$target',
          '--aot',
          '--tfa',
          '-Ddart.vm.product=true',
          '--packages=${packageConfig.path}',
          '--output-dill=${kernel.path}',
          '--recorded-uses=${recordingsFile.path}',
          source.path,
        ];
        final compiled = await processes.run(command);
        directory
            .childFile('frontend.log')
            .writeAsStringSync('${compiled.stdout}\n${compiled.stderr}');
        expect(
          compiled.exitCode,
          0,
          reason: '${compiled.stdout}\n${compiled.stderr}',
        );
        expect(recordingsFile.existsSync(), isTrue);
        final recordings = Recordings.fromJson(
          jsonDecode(recordingsFile.readAsStringSync()) as Map<String, Object?>,
        );
        final iconUses = recordings.instances.entries
            .where(
              (entry) =>
                  entry.key is Class && (entry.key as Class).name == 'IconData',
            )
            .expand((entry) => entry.value)
            .toList();
        expect(
          iconUses,
          hasLength(1),
          reason: 'Unused static icon must not be retained',
        );
        final reference = iconUses.single;
        if (scenario == 'dynamic') {
          expect(reference, isA<InstanceCreationReference>());
          expect(
            (reference as InstanceCreationReference).positionalArguments.first,
            isA<NonConstant>(),
          );
        } else if (reference is InstanceConstantReference) {
          expect(reference.instanceConstant, isA<InstanceConstant>());
          expect(
            ((reference.instanceConstant as InstanceConstant)
                        .fields['codePoint']!
                    as IntConstant)
                .value,
            0xe88a,
          );
        } else {
          expect(reference, isA<InstanceCreationReference>());
          expect(
            ((reference as InstanceCreationReference).positionalArguments.first
                    as IntConstant)
                .value,
            0xe88a,
          );
        }
        final family = scenario == 'package-font'
            ? 'packages/fm_icons/MaterialIcons'
            : 'MaterialIcons';
        final shaker = IconTreeShaker(
          environment,
          DevFSStringContent(
            jsonEncode(<Object>[
              <String, Object>{
                'family': family,
                'fonts': <Object>[
                  <String, String>{'asset': 'fonts/icons.otf'},
                ],
              },
            ]),
          ),
          processManager: processes,
          logger: logger,
          fileSystem: fs,
          artifacts: artifacts,
          targetPlatform: target == 'android'
              ? TargetPlatform.android_arm64
              : TargetPlatform.ios,
        );
        final font = fs.file(
          '$root/build/sdk/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
        );
        final subset = directory.childFile('icons.otf');
        if (subset.existsSync()) {
          subset.deleteSync();
        }
        final action = shaker.subsetFont(
          input: font,
          outputPath: subset.path,
          relativePath: 'fonts/icons.otf',
        );
        if (scenario == 'dynamic') {
          await expectLater(action, throwsA(isA<Exception>()));
          expect(
            logger.errorText,
            contains('non-constant instances of IconData'),
          );
          expect(subset.existsSync(), isFalse);
        } else {
          expect(await action, isTrue);
          expect(
            subset.lengthSync(),
            allOf(greaterThan(0), lessThan(font.lengthSync())),
          );
          expect(logger.traceText, contains('using codepoints 59530'));
        }
        directory
            .childFile('result.json')
            .writeAsStringSync(
              jsonEncode(<String, Object>{
                'target': '$target-arm64-release',
                'scenario': scenario,
                'frontendCommand': command,
                'recordedIconInstances': iconUses.length,
                'dynamicRejected': scenario == 'dynamic',
                if (subset.existsSync()) 'subsetBytes': subset.lengthSync(),
                'passed': true,
                'fullApplicationAcceptance': false,
                'removedKernelBytes': kernel.lengthSync(),
              }),
            );
        kernel.deleteSync();
      }, timeout: const Timeout(Duration(minutes: 2)));
    }
  }
}
