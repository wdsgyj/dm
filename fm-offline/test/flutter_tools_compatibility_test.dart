import 'dart:convert';
import 'dart:io' as io;

import 'package:code_assets/code_assets.dart';
import 'package:data_assets/data_assets.dart';
import 'package:devtools_shared/devtools_server.dart' as devtools;
import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/io.dart' as flutter_io;
import 'package:flutter_tools/src/isolated/native_assets/android/native_assets.dart';
import 'package:flutter_tools/src/isolated/native_assets/dart_hook_result.dart';
import 'package:flutter_tools/src/isolated/native_assets/ios/native_assets.dart';
import 'package:flutter_tools/src/isolated/native_assets/native_assets.dart';
import 'package:flutter_tools/src/isolated/native_assets/native_assets_manifest.dart';
import 'package:flutter_tools/src/widget_preview/persistent_preferences.dart';
import 'package:test/test.dart';

FlutterCodeAsset codeAsset(
  String name,
  OS os,
  LinkMode mode, {
  Uri? file,
  Architecture architecture = Architecture.arm64,
}) => FlutterCodeAsset(
  codeAsset: CodeAsset(
    package: 'fm_test',
    name: name,
    linkMode: mode,
    file: file,
  ),
  os: os,
  architecture: architecture,
);

void main() {
  test('network wrapper preserves InterfaceAddress and subnet information', () {
    final address = _InterfaceAddress();
    final original = _NetworkInterface(<io.InterfaceAddress>[address]);
    final wrapped = flutter_io.NetworkInterface(original);
    final List<io.InterfaceAddress> addresses = wrapped.addresses;
    expect(addresses, same(original.addresses));
    expect(addresses.single.prefixLength, 24);
    expect(addresses.single.address, '192.0.2.1');
    expect(addresses.single.broadcast!.address, '192.0.2.255');
    expect(wrapped.name, original.name);
    expect(wrapped.index, original.index);
  });

  test('DevTools preference path and saved values survive reopening', () {
    final fs = MemoryFileSystem.test();
    final preferences = PersistentPreferences(fs: fs);
    expect(
      preferences.file.path,
      fs.path.join(devtools.FileSystemExtension.devToolsDir, '.widget-preview'),
    );
    preferences['enabled'] = true;
    preferences['selectedFile'] = '/project/lib/main.dart';
    final reopened = PersistentPreferences(fs: fs);
    expect(reopened['enabled'], isTrue);
    expect(reopened['selectedFile'], '/project/lib/main.dart');
    reopened.remove('enabled');
    expect(PersistentPreferences(fs: fs)['enabled'], isNull);
    expect(jsonDecode(preferences.file.readAsStringSync()), <String, Object>{
      'selectedFile': '/project/lib/main.dart',
    });
  });

  test('Android arm64 copies bundled bytes into the JNI directory', () async {
    final fs = MemoryFileSystem.test();
    final source = fs.file('/input/libfm.so')..createSync(recursive: true);
    source.writeAsBytesSync(<int>[0x7f, 0x45, 0x4c, 0x46, 1, 2, 3]);
    final asset = codeAsset(
      'native',
      OS.android,
      DynamicLoadingBundled(),
      file: source.uri,
    );
    final locations = assetTargetLocationsAndroid(<FlutterCodeAsset>[asset]);
    final installed = await copyNativeCodeAssetsAndroid(
      Uri.directory('/output/'),
      locations,
      fs,
    );
    expect(installed.single.path, '/output/jniLibs/lib/arm64-v8a/libfm.so');
    expect(installed.single.readAsBytesSync(), source.readAsBytesSync());
    expect(
      NativeAssetsManifest.fromTargetLocations(locations).toJson(),
      <String, Object>{
        'format-version': <int>[1, 0, 0],
        'native-assets': <String, Object>{
          'android_arm64': <String, Object>{
            asset.codeAsset.id: <String>['absolute', 'libfm.so'],
          },
        },
      },
    );
  });

  test(
    'iOS arm64 separates framework bundle path from runtime install name',
    () {
      final asset = codeAsset(
        'native',
        OS.iOS,
        DynamicLoadingBundled(),
        file: Uri.file('/input/libfm.dylib'),
      );
      final locations = assetTargetLocationsIOS(<FlutterCodeAsset>[asset]);
      expect(locations[asset]!.bundlePath!.path, 'fm.framework/fm');
      expect(
        (locations[asset]!.runtimePath as NativeAssetAbsolutePath).path,
        '@rpath/fm.framework/fm',
      );
      final manifest = NativeAssetsManifest.fromTargetLocations(locations);
      final encoded = manifest.toJson();
      expect(encoded, <String, Object>{
        'format-version': <int>[1, 0, 0],
        'native-assets': <String, Object>{
          'ios_arm64': <String, Object>{
            asset.codeAsset.id: <String>['absolute', '@rpath/fm.framework/fm'],
          },
        },
      });
      expect(NativeAssetsManifest.fromJson(encoded).toJson(), encoded);
    },
  );

  test('iOS resolves equal framework names without losing asset identity', () {
    final first = codeAsset(
      'first',
      OS.iOS,
      DynamicLoadingBundled(),
      file: Uri.file('/first/libfoo.dylib'),
    );
    final second = codeAsset(
      'second',
      OS.iOS,
      DynamicLoadingBundled(),
      file: Uri.file('/second/libfoo.dylib'),
    );
    final locations = assetTargetLocationsIOS(<FlutterCodeAsset>[
      first,
      second,
    ]);
    expect(locations[first]!.bundlePath!.path, 'foo.framework/foo');
    expect(locations[second]!.bundlePath!.path, 'foo1.framework/foo1');
    expect(
      (locations[second]!.runtimePath as NativeAssetAbsolutePath).path,
      '@rpath/foo1.framework/foo1',
    );
  });

  for (final os in <OS>[OS.android, OS.iOS]) {
    test(
      '$os keeps process, executable and system assets out of the bundle',
      () {
        final assets = <FlutterCodeAsset>[
          codeAsset('process', os, LookupInProcess()),
          codeAsset('executable', os, LookupInExecutable()),
          codeAsset(
            'system',
            os,
            DynamicLoadingSystem(Uri.file('/usr/lib/libfm.so')),
          ),
        ];
        final locations = os == OS.android
            ? assetTargetLocationsAndroid(assets)
            : assetTargetLocationsIOS(assets);
        expect(
          locations.values.every((value) => value.bundlePath == null),
          isTrue,
        );
        final targetAssets = NativeAssetsManifest.fromTargetLocations(locations)
            .assets['${os.name}_arm64']!;
        expect(targetAssets[assets[0].codeAsset.id]!.toJson(), <String>[
          'process',
        ]);
        expect(targetAssets[assets[1].codeAsset.id]!.toJson(), <String>[
          'executable',
        ]);
        expect(targetAssets[assets[2].codeAsset.id]!.toJson(), <String>[
          'system',
          '/usr/lib/libfm.so',
        ]);
      },
    );
  }

  test(
    'hook cache round-trip retains OS, architecture, assets and dependencies',
    () {
      final assets = <FlutterCodeAsset>[
        for (final os in <OS>[OS.android, OS.iOS])
          codeAsset(
            'native',
            os,
            DynamicLoadingBundled(),
            file: Uri.file('/input/libfm.so'),
          ),
      ];
      final result = DartHooksResult(
        buildStart: DateTime.utc(2026, 12, 4),
        buildEnd: DateTime.utc(2026, 12, 4, 0, 1),
        codeAssets: assets,
        dataAssets: <DataAsset>[
          DataAsset(
            package: 'fm_test',
            name: 'data',
            file: Uri.file('/input/data.bin'),
          ),
        ],
        dependencies: <Uri>[Uri.file('/project/hook/build.dart')],
      );
      final encoded = result.toJson();
      final decoded = DartHooksResult.fromJson(encoded);
      expect(decoded.toJson(), encoded);
      expect(decoded.codeAssets.map((asset) => asset.targetString), <String>[
        'android_arm64',
        'ios_arm64',
      ]);
      expect(decoded.dependencies, result.dependencies);
      expect(
        decoded.filesToBeBundled,
        containsAll(<Uri>[
          Uri.file('/input/libfm.so'),
          Uri.file('/input/data.bin'),
        ]),
      );
    },
  );
}

class _NetworkInterface implements io.NetworkInterface {
  _NetworkInterface(this.addresses);

  @override
  final List<io.InterfaceAddress> addresses;
  @override
  String get name => 'fm0';
  @override
  int get index => 1;
}

class _InterfaceAddress implements io.InterfaceAddress {
  @override
  String get address => '192.0.2.1';
  @override
  int get prefixLength => 24;
  @override
  io.InternetAddress get broadcast => io.InternetAddress('192.0.2.255');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
