// Round-trip actual obfuscated AOT crashes through every CLI input/output route.
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:native_stack_traces/native_stack_traces.dart';
import 'package:path/path.dart' as p;
import 'package:dm/src/util.dart';
import 'package:dm/src/dart_symbols.dart';

import 'support.dart';

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).absolute.path;
  final dmr = p.join(p.dirname(dm), 'dmr');
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new output directory under build/');
  Directory(out).createSync(recursive: true);
  final checks = <Map<String, dynamic>>[];
  final empty = Directory(p.join(out, 'empty'))..createSync();
  final project = Directory(p.join(out, 'project with spaces'))..createSync();
  saveJson(p.join(project.path, 'pubspec.yaml'), {
    'name': 'symbolize_fixture',
    'environment': {'sdk': '^3.14.0'},
    'executables': {'crash': 'crash'},
  });
  final source = File(p.join(project.path, 'bin/crash.dart'))
    ..parent.createSync(recursive: true);
  source.writeAsStringSync('''@pragma('vm:prefer-inline')
void innerFrame() => throw StateError('SYMBOLIZE_EXPECTED');
@pragma('vm:never-inline')
void outerFrame() => innerFrame();
void main() => outerFrame();
''');
  final sandbox = File(p.join(out, 'decode.sb'))
    ..writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|dwarfdump|atos|llvm-symbolizer|addr2line|unzip|zip|python3)$"))
''');

  Future<(String, String)> run(
    List<String> command, {
    String? input,
    int expected = 0,
    bool decode = false,
  }) async {
    final actual = decode
        ? ['/usr/bin/sandbox-exec', '-f', sandbox.path, ...command]
        : command;
    final process = await Process.start(
      actual.first,
      actual.skip(1).toList(),
      workingDirectory: decode ? empty.path : project.path,
      environment: decode
          ? {
              'ANDROID_NDK_HOME': '/missing',
              'OHOS_NATIVE_HOME': '/missing',
              'DEVELOPER_DIR': '/missing',
            }
          : null,
    );
    final stdout = process.stdout.transform(utf8.decoder).join();
    final stderr = process.stderr.transform(utf8.decoder).join();
    if (input != null) process.stdin.write(input);
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(minutes: 3),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final result = (await stdout, await stderr);
    final log = '${checks.length.toString().padLeft(3, '0')}.log';
    File(p.join(out, log)).writeAsStringSync('${result.$1}${result.$2}');
    checks.add({
      'command': command,
      'exit_code': code,
      'expected': expected,
      'passed': code == expected,
      'log': log,
    });
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': hashFile(dm),
      'checks': checks,
    });
    if (code != expected)
      fail('Symbolize command failed: $command (exit $code)\n$result');
    return result;
  }

  Future<(String, String)> decode(
    List<String> args, {
    String? input,
    int expected = 0,
  }) => run(
    [dmr, 'symbolize', ...args],
    input: input,
    expected: expected,
    decode: true,
  );

  await run([dm, 'dart', 'pub', 'get', '--offline']);
  final help = await decode(['-help']);
  for (final flag in ['-h']) {
    if (await decode([flag]) != help) fail('Symbolize help differs');
  }
  if (await run([dmr, 'help', 'symbolize'], decode: true) != help)
    fail('Help topic differs');
  final unknown = await decode(['-unknown'], expected: 64);
  if (!unknown.$2.contains('Unknown option')) fail('Missing usage error');
  await decode([], expected: 64);
  await decode(['--help'], expected: 64);
  for (final mode in ['release', 'profile']) {
    final app = p.join(out, mode);
    await run([
      dmr,
      'build',
      '-C',
      project.path,
      '-o',
      app,
      '-mode',
      mode,
      if (mode == 'profile') '-obfuscate',
    ]);
    final manifest = readJson(p.join(app, 'crash.manifest.json'));
    if (manifest['obfuscate'] != true ||
        manifest['dart_stack_traces'] != 'dwarf')
      fail('Expected obfuscated DWARF stacks');
    final debug = p.join(
      app,
      (manifest['symbol_files']['dart'] as Map).keys
          .whereType<String>()
          .singleWhere((f) => f.endsWith('.dmsym')),
    );
    final bundle = DartSymbolBundle.fromFile(debug);
    final dwarf = bundle.dwarf;
    if (bundle.manifest['artifact_sha256'] != hashFile(p.join(app, 'crash')) ||
        bundle.manifest['program_id'] != manifest['program_id'] ||
        bundle.obfuscationBytes == null ||
        manifest['dart_symbol_bundle'] != p.relative(debug, from: app))
      fail('Incomplete symbol identity');
    final symbols = Directory(p.dirname(debug))
        .listSync()
        .whereType<File>()
        .toList();
    if (symbols.length != 1 ||
        !symbols.single.path.endsWith('.dmsym') ||
        Directory(p.join(app, 'work')).existsSync()) {
      fail('Loose symbols or intermediate files survived successful build');
    }
    await run(['/usr/bin/unzip', '-t', debug]);
    final crash = await run([p.join(app, 'crash')], expected: 255);
    final raw = '${crash.$1}${crash.$2}';
    if (!raw.contains('_kDartSnapshotText+0x') || raw.contains('outerFrame ('))
      fail('Expected address-only crash');
    final input = File(p.join(out, '$mode stack.log'))
      ..writeAsStringSync('before log\n$raw\nafter log\n');
    final reference =
        '${(await input.openRead().transform(utf8.decoder).transform(const LineSplitter()).transform(DwarfStackTraceDecoder(dwarf)).toList()).join('\n')}\n';
    if (!reference.contains('outerFrame') ||
        !reference.contains('innerFrame') ||
        !RegExp(r'crash\.dart:\d+').hasMatch(reference))
      fail('Cannot restore original source frames');
    final inputs = <List<String>>[
      ['-i', input.path],
      [input.path],
      [],
      ['-i', '-'],
      ['-'],
      ['-text', input.readAsStringSync()],
      ['-text=${input.readAsStringSync()}'],
    ];
    for (final flags in inputs) {
      final actual = await decode([
        '-d',
        debug,
        ...flags,
      ], input: input.readAsStringSync());
      if (actual.$1 != reference || actual.$2.isNotEmpty)
        fail('Decoded output differs: $flags');
    }
    if ((await run([
          dm,
          'run',
          'symbolize',
          '-d',
          debug,
          input.path,
        ], decode: true)).$1 !=
        reference)
      fail('Direct dm route differs');
    final output = File(p.join(out, '$mode output/restored.txt'));
    final saved = await decode([
      '-d=$debug',
      '-i=${input.path}',
      '-o=${output.path}',
      '-v',
    ]);
    if (saved.$1.isNotEmpty ||
        !saved.$2.contains('input=') ||
        output.readAsStringSync() != reference)
      fail('File output/verbose failed');
    output.writeAsStringSync('old version');
    await decode(['-d', debug, input.path, '-o', output.path]);
    if (output.readAsStringSync() != reference) fail('Output was not replaced');
    final stdout = await decode([
      '-d',
      debug,
      '-i',
      input.path,
      '-o',
      '-',
      '-v',
    ]);
    if (stdout.$1 != reference || !stdout.$2.contains('output=stdout'))
      fail('Verbose polluted stdout');
    final internal =
        '${(await input.openRead().transform(utf8.decoder).transform(const LineSplitter()).transform(DwarfStackTraceDecoder(dwarf, includeInternalFrames: true)).toList()).join('\n')}\n';
    if ((await decode(['-d', debug, input.path, '-internal-frames'])).$1 !=
        internal)
      fail('Internal frames differ');
    final repeated =
        'prefix 中文\r\n${raw.replaceAll('\n', '\r\n')}\r\nbetween\r\n$raw\nafter\n';
    final combined = (await decode(['-d', debug], input: repeated)).$1;
    if (!combined.startsWith('prefix 中文\n') ||
        !combined.endsWith('after\n') ||
        'outerFrame'.allMatches(combined).length != 2)
      fail('Multiple/CRLF stacks failed');
    if ((await decode(['-d', debug, '-text', 'ordinary 中文\r\nlog'])).$1 !=
        'ordinary 中文\nlog\n')
      fail('Ordinary log changed');
    if ((await decode(['-d', debug, '-text', ''])).$1.isNotEmpty)
      fail('Empty text changed');
    final unresolved = '#0 abs 1 <unknown>'; // No header, symbol or virtual PC.
    if ((await decode(['-d', debug, '-text', unresolved])).$1 !=
        '$unresolved\n')
      fail('Unresolved frame lost');
    for (final flags in [
      ['-i', input.path, input.path],
      ['-i', '-', '-text', 'x'],
      ['one', 'two'],
      ['-d', debug],
      ['-o'],
      ['-i='],
      ['-v=true'],
    ]) {
      await decode(['-d', debug, ...flags], expected: 64);
    }
    final inputHash = hashFile(input.path), debugHash = hashFile(debug);
    await decode(['-d', debug, input.path, '-o', input.path], expected: 1);
    await decode(['-d', debug, input.path, '-o', debug], expected: 1);
    final link = Link(p.join(out, '$mode input-link'))..createSync(input.path);
    await decode(['-d', debug, input.path, '-o', link.path], expected: 1);
    final hardlink = p.join(out, '$mode input-hardlink');
    await run(['/bin/ln', input.path, hardlink]);
    await decode(['-d', debug, input.path, '-o', hardlink], expected: 1);
    if (hashFile(input.path) != inputHash || hashFile(debug) != debugHash)
      fail('Source files overwritten');
    await decode(['-d', debug, '-i', p.join(out, 'missing')], expected: 1);
    await decode([
      '-d',
      debug,
      input.path,
      '-o',
      output.parent.path,
    ], expected: 1);
    final invalid = File(p.join(out, '$mode invalid.log'))
      ..writeAsBytesSync([0xff, 0xfe]);
    await decode([
      '-d',
      debug,
      '-i',
      invalid.path,
      '-o',
      output.path,
    ], expected: 1);
    if (output.readAsStringSync() != reference ||
        output.parent.listSync().length != 1)
      fail('Failed decoding changed output or leaked temporary files');
    final rawDwarf = File(p.join(out, '$mode raw.dwarf'))
      ..writeAsBytesSync(bundle.dwarfBytes);
    await decode(['-d', rawDwarf.path, '-text', raw], expected: 1);
    if (mode == 'release') {
      await run([
        'python3',
        '-c',
        r'''import json, pathlib, sys, zipfile
source, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
with zipfile.ZipFile(source) as z:
    original = {name: z.read(name) for name in z.namelist()}
for kind in ('version', 'missing-map', 'missing-dwarf', 'checksum', 'payload', 'build-id', 'identity', 'duplicate', 'unexpected', 'truncated'):
    files = dict(original)
    manifest = json.loads(files['manifest.json'])
    if kind == 'version': manifest['version'] = 999
    if kind == 'missing-map': del files['obfuscation.json']
    if kind == 'missing-dwarf': del files['program.dwarf']
    if kind == 'checksum': manifest['files']['program.dwarf']['sha256'] = '0' * 64
    if kind == 'payload': files['program.dwarf'] = files['program.dwarf'][:-1] + bytes([files['program.dwarf'][-1] ^ 1])
    if kind == 'build-id': manifest['build_id'] = 'not-the-dwarf-build-id'
    if kind == 'identity': del manifest['program_id']
    if kind == 'unexpected': files['../escape'] = b'x'
    files['manifest.json'] = json.dumps(manifest).encode()
    dest = out / (kind + '.dmsym')
    with zipfile.ZipFile(dest, 'w', compression=zipfile.ZIP_DEFLATED) as z:
        for name, data in files.items(): z.writestr(name, data)
        if kind == 'duplicate': z.writestr('program.dwarf', files['program.dwarf'])
    if kind == 'truncated': dest.write_bytes(dest.read_bytes()[:-1])
# Standard ZIP_STORED is supported as well as the default Deflate.
with zipfile.ZipFile(out / 'stored.dmsym', 'w', compression=zipfile.ZIP_STORED) as z:
    for name, data in original.items(): z.writestr(name, data)
''',
        debug,
        out,
      ]);
      for (final kind in [
        'version',
        'missing-map',
        'missing-dwarf',
        'checksum',
        'payload',
        'build-id',
        'identity',
        'duplicate',
        'unexpected',
        'truncated',
      ]) {
        await decode([
          '-d',
          p.join(out, '$kind.dmsym'),
          '-text',
          raw,
          '-o',
          output.path,
        ], expected: 1);
        if (output.readAsStringSync() != reference)
          fail('Invalid bundle replaced existing output');
      }
      final stored = await decode([
        '-d',
        p.join(out, 'stored.dmsym'),
        '-i',
        input.path,
      ]);
      if (stored.$1 != reference)
        fail('Standard ZIP stored entries not accepted');
    }
    final id = dwarf.buildId('arm64');
    if (id != null) {
      final mismatch = raw.replaceAll(
        RegExp(r"build_id(?:: |=)'[\da-f]+'"),
        "build_id: '${id == '0000' ? '1111' : '0000'}'",
      );
      if (mismatch == raw) fail('No build ID in crash');
      await decode([
        '-d',
        debug,
        '-text',
        mismatch,
        '-o',
        output.path,
      ], expected: 1);
      if (output.readAsStringSync() != reference)
        fail('Mismatched symbols replaced output');
    }
  }
  // Cross targets need no device or native linker: generate their real AOT
  // DWARF with the integrated frontend/backend and symbolize a source PC.
  // This validates file formats and address decoding, not device execution.
  final cross = Directory(p.join(out, 'cross'))..createSync();
  for (final target in {
    'android-arm64': 'android',
    'ios-arm64': 'ios',
    'ios-simulator-arm64': 'ios',
    'ohos-arm64': 'linux',
  }.entries) {
    for (final mode in ['release', 'profile']) {
      final stem = p.join(cross.path, '${target.key}-$mode');
      final platform = p.join(
        p.dirname(p.dirname(dm)),
        'lib/_internal',
        'vm_platform${mode == 'release' ? '_product' : ''}.dill',
      );
      await run([
        dm,
        'gen_kernel',
        '--platform',
        platform,
        '--aot',
        '--no-support-mirrors',
        '--target-os=${target.value}',
        '-Ddart.vm.product=${mode == 'release'}',
        '--packages=${p.join(project.path, '.dart_tool/package_config.json')}',
        '-o',
        '$stem.dill',
        source.path,
      ]);
      await run([
        dmr,
        'gen_snapshot',
        '--target=${target.key}',
        '--runtime-mode=$mode',
        '--snapshot_kind=app-aot-assembly',
        '--assembly=$stem.S',
        '--strip',
        '--obfuscate',
        '--dwarf-stack-traces',
        '--save-debugging-info=$stem.dwarf',
        '$stem.dill',
      ]);
      final bundle = DartSymbolBundle.create(
        dwarfBytes: File('$stem.dwarf').readAsBytesSync(),
        identity: {
          'target': target.key,
          'runtime_mode': mode,
          'dart_revision': 'test-locked-sdk',
          'program_id': hashFile('$stem.dill'),
          'runtime_build_id': 'test-backend',
          'artifact_sha256': hashFile('$stem.S'),
        },
      );
      File('$stem.dmsym').writeAsBytesSync(bundle.toBytes());
      final dwarf = bundle.dwarf;
      int? pc;
      for (var offset = 0; offset < 1024 * 1024; offset += 4) {
        final frames = dwarf.callInfoForPCOffset(
          PCOffset(offset, InstructionsSection.isolate, architecture: 'arm64'),
        );
        if (frames != null &&
            frames.any(
              (frame) =>
                  frame.toString().contains('outerFrame') &&
                  frame.toString().contains('crash.dart:'),
            )) {
          pc = offset;
          break;
        }
      }
      if (pc == null) fail('No business PC in ${target.key}/$mode DWARF');
      const base = 0x10000000;
      final text =
          'os: ${target.value} arch: arm64 comp: no sim: no\n'
          'isolate_dso_base: ${base.toRadixString(16)}, vm_dso_base: 0\n'
          'isolate_instructions: ${base.toRadixString(16)}, vm_instructions: 0\n'
          '#00 abs ${(base + pc).toRadixString(16)} _kDartSnapshotText+0x${pc.toRadixString(16)}';
      final result = await decode(['-d', '$stem.dmsym', '-text', text]);
      if (!result.$1.contains('outerFrame') ||
          !result.$1.contains('crash.dart:'))
        fail('Cross-target decode failed: ${target.key}/$mode');
    }
  }
  final invalid = File(p.join(out, 'not-dwarf'))..writeAsStringSync('{}');
  await decode(['-d', invalid.path, '-text', 'x'], expected: 1);
  await decode(['-d', p.join(out, 'missing.dwarf'), '-text', 'x'], expected: 1);
  if (empty.listSync().isNotEmpty)
    fail('Decode created files in the current directory');
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'checks': checks,
  });
  print('DM_SYMBOLIZE_PASS ${checks.length} checks');
}
