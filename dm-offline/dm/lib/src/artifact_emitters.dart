import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'build_model.dart';
import 'build_analysis.dart';
import 'host.dart';
import 'util.dart';

/// Standalone host and final-image operations live only in this emitter.
/// Supply hostSource to use a different C host with the same runtime API.
class ExecutableEmitter implements ArtifactEmitter {
  final String? hostSource, outputFile;

  ExecutableEmitter({this.hostSource, this.outputFile});

  @override
  bool get executable => true;

  @override
  Future<BuildArtifact> emit(
    BuildContext context,
    CompiledProgram program,
  ) async {
    final native = context.native;
    late String artifact;
    final nativeDebugFiles = <String, String>{};

    final host = p.join(program.workDirectory, 'host.o');
    var hostSource = this.hostSource ?? native.resources.path('standalone.c');
    if (program.nativeCommands.isNotEmpty) {
      final source = File(hostSource).readAsStringSync();
      hostSource = p.join(program.workDirectory, 'host.c');
      File(hostSource)
          .writeAsStringSync(toolHost(source, program.nativeCommands));
    }
    await native.runner.run([
      native.cc,
      ...native.compileFlags,
      '-std=c11',
      '-Wall',
      '-Wextra',
      '-Werror',
      '-O2',
      '-g',
      '-I${native.resources.path('include')}',
      '-c',
      hostSource,
      '-o',
      host,
    ], '${program.name}-host.log');
    artifact = outputFile == null
        ? p.join(native.outputDirectory, program.name)
        : File(outputFile!).absolute.path;
    final bundleFlags = (context.request.bundleSdk)
        ? [
            '-Xlinker',
            '-sectcreate',
            '-Xlinker',
            '__DATA',
            '-Xlinker',
            '__dm_resources',
            '-Xlinker',
            native.resources.pack(),
          ]
        : <String>[];
    final analysis = program.analysisDirectory;
    final userMap = explicitLinkMap(context.request.linkerFlags);
    // Separate linker arguments preserve paths containing commas and spaces.
    final mapFlags = analysis == null || userMap != null
        ? <String>[]
        : [
            '-Xlinker',
            native.elf ? '-Map' : '-map',
            '-Xlinker',
            p.join(analysis, 'link.map'),
          ];
    if (context.request.verbose)
      stderr.writeln(
        '[link] ldflags = ${jsonEncode(context.request.linkerFlags)}',
      );
    await native.runner.run([
      native.cxx,
      ...native.compileFlags,
      host,
      program.archivePath,
      ...native.linkFlags,
      ...program.ffiFlags,
      ...context.request.linkerFlags,
      if ((context.request.bundleSdk) &&
          native.runtime['native_debug_info'] != 'embedded-dwarf')
        '-Wl,-x',
      if (!native.elf) '-Wl,-exported_symbol,_main',
      ...bundleFlags,
      ...mapFlags,
      '-o',
      artifact,
    ], '${program.name}-link.log');
    if (analysis != null) {
      if (userMap != null &&
          !p.equals(
            File(userMap).absolute.path,
            File(p.join(analysis, 'link.map')).absolute.path,
          )) {
        File(userMap).copySync(p.join(analysis, 'link.map'));
      }
      final inputsFile = p.join(analysis, 'inputs.json');
      final inputs = readJson(inputsFile);
      (inputs['generated_objects'] as List).add({
        'role': 'standalone-host',
        'name': 'host.o',
        'sha256': hashFile(host),
        'bytes': File(host).lengthSync(),
      });
      saveJson(inputsFile, inputs);
      final symbols = await native.runner.run(
        [native.nm!, '-a', '-n', artifact],
        '${program.name}-analysis-symbols.log',
        logStdout: false,
      );
      File(p.join(analysis, 'symbols.txt')).writeAsStringSync(symbols);
      if (!File(p.join(analysis, 'link.map')).existsSync())
        fail('Linker did not produce the analysis map');
    }
    if (native.runtime['native_debug_info'] == 'embedded-dwarf') {
      // File-output adapters preserve their existing adjacent-symbol contract.
      // Project builds keep native/Dart symbols apart from code and analysis.
      final symbolStem = outputFile != null
          ? artifact
          : p.join(native.outputDirectory, 'symbols/native', program.name);
      Directory(p.dirname(symbolStem)).createSync(recursive: true);
      // The temporary program.archivePath archive must still exist while dsymutil reads
      // its DWARF. These native symbols are separate from Dart AOT DWARF.
      if (native.elf) {
        final llvm = p.dirname(native.cc);
        final symbols = '$symbolStem.sym';
        await native.runner.run([
          p.join(llvm, 'llvm-objcopy'),
          '--only-keep-debug',
          artifact,
          symbols,
        ], '${program.name}-native-symbols.log');
        await native.runner.run([
          p.join(llvm, 'llvm-strip'),
          '--strip-unneeded',
          artifact,
        ], '${program.name}-strip.log');
        await native.runner.run([
          p.join(llvm, 'llvm-objcopy'),
          '--add-gnu-debuglink=$symbols',
          artifact,
        ], '${program.name}-debuglink.log');
        nativeDebugFiles[p.relative(symbols, from: native.outputDirectory)] =
            hashFile(symbols);
      } else {
        final symbols = Directory('$symbolStem.dSYM');
        if (symbols.existsSync()) symbols.deleteSync(recursive: true);
        await native.runner.run([
          '/usr/bin/xcrun',
          'dsymutil',
          artifact,
          '-o',
          symbols.path,
        ], '${program.name}-native-symbols.log');
        for (final file
            in symbols.listSync(recursive: true).whereType<File>()) {
          nativeDebugFiles[p.relative(
            file.path,
            from: native.outputDirectory,
          )] = hashFile(
            file.path,
          );
        }
        await native.runner.run([
          '/usr/bin/xcrun',
          'strip',
          '-S',
          '-x',
          artifact,
        ], '${program.name}-strip.log');
      }
    }
    if (!native.elf)
      await native.runner.run([
        '/usr/bin/codesign',
        '--force',
        '--sign',
        '-',
        artifact,
      ], '${program.name}-sign.log');

    return BuildArtifact(
      artifact,
      p.join(native.outputDirectory, '${program.name}.manifest.json'),
      nativeDebugFiles,
    );
  }
}

class ArchiveEmitter implements ArtifactEmitter {
  @override
  bool get executable => false;

  @override
  Future<BuildArtifact> emit(
    BuildContext context,
    CompiledProgram program,
  ) async {
    final native = context.native;
    late String artifact;

    artifact = program.archivePath;
    final legacyHeader = File(p.join(native.outputDirectory, 'dm_runtime.h'));
    if (legacyHeader.existsSync()) legacyHeader.deleteSync();
    final headers = Directory(native.resources.path('include'));
    for (final file in headers.listSync(recursive: true).whereType<File>()) {
      final relative = p.relative(file.path, from: headers.path);
      if (relative.startsWith('internal/')) continue;
      final output = File(p.join(native.outputDirectory, relative));
      output.parent.createSync(recursive: true);
      file.copySync(output.path);
    }
    File(p.join(native.outputDirectory, 'dm_program.h')).writeAsStringSync('''
#ifndef DM_GENERATED_PROGRAM_H_
#define DM_GENERATED_PROGRAM_H_
#include "dm_api.h"
#ifdef __cplusplus
extern "C" {
#endif
/* Snapshot bytes/instructions are owned by the linked program image. */
extern const uint8_t dm_program_snapshot_data[] __asm__(kSnapshotDataAsmSymbol);
extern const uint8_t dm_program_snapshot_instructions[] __asm__(kSnapshotTextAsmSymbol);
#ifdef __cplusplus
}
#endif
#endif
''');
    saveJson(p.join(native.outputDirectory, 'bindings.json'), {
      'bindings': program.bindings,
    });

    return BuildArtifact(
      artifact,
      p.join(native.outputDirectory, '${program.name}.manifest.json'),
      const {},
    );
  }
}
