import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'util.dart';

/// Find the last explicit link-map destination without rewriting user flags.
String? explicitLinkMap(List<String> flags) {
  final linker = <String>[];
  for (var i = 0; i < flags.length; ++i) {
    if (flags[i].startsWith('-Wl,')) {
      linker.addAll(flags[i].substring(4).split(','));
    } else if (flags[i] == '-Xlinker' && i + 1 < flags.length) {
      linker.add(flags[++i]);
    }
  }
  String? result;
  for (var i = 0; i < linker.length; ++i) {
    final flag = linker[i];
    if (['-map', '-Map', '--Map'].contains(flag) && i + 1 < linker.length) {
      result = linker[++i];
    } else if (flag.startsWith('-Map=') || flag.startsWith('--Map=')) {
      result = flag.substring(flag.indexOf('=') + 1);
    }
  }
  return result;
}

/// Durable size-analysis inputs. Work objects and process logs live elsewhere.
class BuildAnalysis {
  final String outputDirectory, program;

  String get directory => p.join(outputDirectory, 'analysis', program);

  String path(String name) => p.join(directory, name);

  BuildAnalysis(this.outputDirectory, this.program) {
    final previous = Directory(directory);
    if (previous.existsSync()) previous.deleteSync(recursive: true);
    previous.createSync(recursive: true);
  }

  void validateInstructions() {
    final sizes = jsonDecode(
      File(path('instructions.json')).readAsStringSync(),
    );
    if (sizes is! List ||
        sizes.isEmpty ||
        sizes.any(
          (entry) =>
              entry is! Map ||
              entry['n'] is! String ||
              entry['s'] is! int ||
              entry['s'] < 0,
        )) {
      fail(
        'Invalid AOT instruction-size analysis: ${path('instructions.json')}',
      );
    }
  }

  Future<void> recordInputs(
    Runner runner,
    String archiveTool,
    List<({String role, String path})> archives,
    List<({String role, String path, String member})> objects,
    Map<String, Object?> tools,
  ) async {
    final inputs = <Map<String, Object?>>[];
    for (final (index, input) in archives.indexed) {
      final members = await runner.run(
        [archiveTool, '-t', input.path],
        '$program-analysis-input-$index.log',
        logStdout: false,
      );
      inputs.add({
        'role': input.role,
        'path': input.path,
        'sha256': hashFile(input.path),
        'members': const LineSplitter()
            .convert(members)
            .where((s) => s.isNotEmpty)
            .toList(),
      });
    }
    saveJson(path('inputs.json'), {
      'schema': 1,
      'archives': inputs,
      'generated_objects': [
        for (final input in objects)
          {
            'role': input.role,
            'name': p.basename(input.path),
            'archive_member': input.member,
            'sha256': hashFile(input.path),
            'bytes': File(input.path).lengthSync(),
          },
      ],
      'tools': tools,
      'note':
          'Archive members describe inputs, not retained final-image bytes. '
          'Use link.map for linked contributions; duplicate member names may have multiple input origins.',
    });
  }

  Map<String, String> finish({
    required String artifact,
    required String target,
    required String mode,
    required String programId,
    required String runtimeBuildId,
    required bool executable,
    required Map<String, String> nativeDebugFiles,
    required Map<String, String> dartDebugFiles,
  }) {
    final files = <String, String>{};
    for (final file
        in Directory(directory).listSync().whereType<File>().toList()
          ..sort((a, b) => a.path.compareTo(b.path))) {
      files[p.relative(file.path, from: outputDirectory)] = hashFile(file.path);
    }
    final index = path('index.json');
    saveJson(index, {
      'schema': 1,
      'program': program,
      'target': target,
      'runtime_mode': mode,
      'program_id': programId,
      'runtime_build_id': runtimeBuildId,
      'artifact': p.relative(artifact, from: outputDirectory),
      'artifact_sha256': hashFile(artifact),
      'artifact_bytes': File(artifact).lengthSync(),
      'kind': executable ? 'executable' : 'combined-static-library',
      'link_map': executable && File(path('link.map')).existsSync()
          ? 'link.map'
          : null,
      'link_map_format': executable && File(path('link.map')).existsSync()
          ? (target.startsWith('macos') ? 'ld64' : 'lld')
          : null,
      'symbols': File(path('symbols.txt')).existsSync() ? 'symbols.txt' : null,
      'symbol_stage': File(path('symbols.txt')).existsSync()
          ? (executable ? 'before-strip' : 'archive')
          : null,
      'instruction_sizes': 'instructions.json',
      'instruction_sizes_format': 'dart-gen-snapshot-instruction-sizes',
      'inputs': 'inputs.json',
      'files': files,
      'native_debug_files': nativeDebugFiles,
      'dart_debug_files': dartDebugFiles,
      'material_paths_relative_to': 'index-directory',
      'build_output_directory': p.relative(outputDirectory, from: directory),
      'artifact_path_relative_to': 'build-output-directory',
      'debug_file_paths_relative_to': 'build-output-directory',
      'file_hash_paths_relative_to': 'build-output-directory',
      'instruction_sizes_note':
          'Snapshot instruction sizes are not final linked section sizes. '
          'Use the link map and final image for native attribution, padding and file-size accounting.',
      'archive_note': executable
          ? null
          : 'No final link has occurred. Generate a link map '
                'and matching native symbols when linking the host application.',
    });
    files[p.relative(index, from: outputDirectory)] = hashFile(index);
    return files;
  }
}
