import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'util.dart';

// Build inputs carried by dm: platform Kernel, runtime/command link archives,
// headers and notices. Tool executable files are never placed in this container.
const marker = 'DM_RESOURCES_V1!\n';

class Resources {
  final String root;
  final String? container;
  final Directory? temporary;
  final bool sdkLayout;

  Resources(
    this.root, {
    this.container,
    this.temporary,
    this.sdkLayout = false,
  });

  static Resources directory(String root) => Resources(
    root,
    sdkLayout: readJson(p.join(root, 'sdk.json'))['layout'] == 'sdk-directory',
  );

  static Resources open({String? development, String? executablePath}) {
    if (development != null) {
      final root = Directory(development).absolute.path;
      if (!File(p.join(root, 'sdk.json')).existsSync())
        fail('Invalid development SDK resources: $root');
      return directory(root);
    }
    final executable = File(executablePath ?? Platform.resolvedExecutable)
        .resolveSymbolicLinksSync();
    final sdkRoot = p.dirname(p.dirname(executable));
    if (File(p.join(sdkRoot, 'sdk.json')).existsSync() &&
        readJson(p.join(sdkRoot, 'sdk.json'))['layout'] == 'sdk-directory') {
      return directory(sdkRoot);
    }
    final file = File(executable);
    final stream = file.openSync();
    try {
      final size = stream.lengthSync();
      // Locate the custom section in a Mach-O executable (also used by seed).
      final header = stream.readSync(32);
      final h = ByteData.sublistView(header);
      if (h.getUint32(0, Endian.little) != 0xfeedfacf)
        fail('dm requires a macOS arm64 host');
      final ncmds = h.getUint32(16, Endian.little);
      var offset = 32;
      for (var i = 0; i < ncmds; ++i) {
        stream.setPositionSync(offset);
        final command = ByteData.sublistView(stream.readSync(8));
        final kind = command.getUint32(0, Endian.little);
        final length = command.getUint32(4, Endian.little);
        if (length < 8 || offset + length > size)
          fail('Invalid Mach-O load command');
        if (kind == 0x19) {
          // LC_SEGMENT_64
          stream.setPositionSync(offset);
          final segment = ByteData.sublistView(stream.readSync(length));
          final sections = segment.getUint32(64, Endian.little);
          for (var j = 0; j < sections; ++j) {
            final pos = 72 + 80 * j;
            final name = String.fromCharCodes(
              segment.buffer.asUint8List(pos, 16).takeWhile((v) => v != 0),
            );
            if (name == '__dm_resources') {
              final start = segment.getUint32(pos + 48, Endian.little);
              final count = segment.getUint64(pos + 40, Endian.little);
              if (start + count > size) fail('Truncated resources');
              stream.setPositionSync(start);
              return unpack(stream.readSync(count));
            }
          }
        }
        offset += length;
      }
      fail(
        'SDK data not found beside bin/dm. Keep dm in its SDK directory, or use --sdk <bootstrap resource directory> for a maintenance build.',
      );
    } finally {
      stream.closeSync();
    }
  }

  static Resources unpack(Uint8List bytes) {
    if (ascii.decode(bytes.sublist(0, marker.length)) != marker)
      fail('Invalid resources header');
    final header = ByteData.sublistView(bytes);
    final indexLength = header.getUint32(marker.length, Endian.little);
    final indexStart = marker.length + 4;
    final indexEnd = indexStart + indexLength;
    final index = jsonDecode(
      utf8.decode(bytes.sublist(indexStart, indexEnd)),
    ) as Map<String, dynamic>;
    final compressed = bytes.sublist(indexEnd);
    if (hashBytes(compressed) != index['payload_sha256'])
      fail('Resource payload checksum mismatch');
    final payload = gzip.decode(compressed);
    final temporary = Directory.systemTemp.createTempSync('dm-sdk-');
    try {
      for (final entry in index['files'] as List) {
        final name = entry['path'] as String;
        final destination = p.normalize(p.join(temporary.path, name));
        if (!p.isWithin(temporary.path, destination) || p.isAbsolute(name))
          fail('Invalid resource path');
        final offset = entry['offset'] as int;
        final size = entry['size'] as int;
        if (offset < 0 || size < 0 || offset + size > payload.length)
          fail('Invalid resource bounds: $name');
        final data = payload.sublist(offset, offset + size);
        if (hashBytes(data) != entry['sha256'])
          fail('Resource checksum mismatch: $name');
        final file = File(destination)..parent.createSync(recursive: true);
        file.writeAsBytesSync(data);
      }
      final resources = Resources(temporary.path, temporary: temporary);
      return resources;
    } catch (_) {
      temporary.deleteSync(recursive: true);
      rethrow;
    }
  }

  String path(String relative) {
    if (sdkLayout) {
      if (relative == 'dart-sdk') return root;
      if (relative.startsWith('dart-sdk/'))
        return p.join(root, relative.substring(9));
      if (relative.startsWith('platform/'))
        return p.join(root, 'lib/_internal', relative.substring(9));
      if (relative == 'standalone.c')
        return p.join(root, 'lib/_internal/dm/standalone.c');
    }
    return p.join(root, relative);
  }

  String pack() {
    if (sdkLayout)
      fail(
        'SDK distributions do not carry bootstrap archives; use a bootstrap resource directory with --sdk.',
      );
    final existing = path('resources.dm');
    if (File(existing).existsSync()) return existing;
    final bytes = BytesBuilder(copy: false);
    final files = <Map<String, dynamic>>[];
    for (final file
        in Directory(root)
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path))) {
      if (p.equals(file.path, existing)) continue;
      final data = file.readAsBytesSync();
      files.add({
        'path': p.relative(file.path, from: root),
        'offset': bytes.length,
        'size': data.length,
        'sha256': hashBytes(data),
      });
      bytes.add(data);
    }
    final payload = gzip.encode(bytes.takeBytes());
    final index = utf8.encode(
      jsonEncode({
        'schema': 1,
        'payload_sha256': hashBytes(payload),
        'files': files,
      }),
    );
    final length = ByteData(4)..setUint32(0, index.length, Endian.little);
    final output = File(existing).openSync(mode: FileMode.write);
    try {
      output.writeFromSync(ascii.encode(marker));
      output.writeFromSync(length.buffer.asUint8List());
      output.writeFromSync(index);
      output.writeFromSync(payload);
    } finally {
      output.closeSync();
    }
    return existing;
  }

  void close() {
    if (temporary != null && temporary!.existsSync())
      temporary!.deleteSync(recursive: true);
  }
}
