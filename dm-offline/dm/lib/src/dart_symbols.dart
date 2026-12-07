/// Versioned Dart symbol bundles, stored as standard ZIP32 (Deflate) archives.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:native_stack_traces/native_stack_traces.dart';

/// A self-contained symbol set for one AOT program and target.
class DartSymbolBundle {
  final Map<String, dynamic> manifest;
  final Uint8List dwarfBytes;
  final Uint8List? obfuscationBytes;

  DartSymbolBundle._(this.manifest, this.dwarfBytes, this.obfuscationBytes);

  Dwarf get dwarf => _dwarf(dwarfBytes);

  static Dwarf _dwarf(Uint8List bytes) {
    final result = Dwarf.fromBytes(bytes);
    if (result == null || result.isolateStartAddress() == null) {
      throw const FormatException(
        'Symbol bundle has no Dart AOT DWARF information',
      );
    }
    return result;
  }

  static void _map(Uint8List? bytes) {
    if (bytes == null) return;
    final value = jsonDecode(utf8.decode(bytes));
    if (value is! List ||
        value.length.isOdd ||
        value.any((e) => e is! String)) {
      throw const FormatException('Invalid Dart obfuscation map');
    }
  }

  static DartSymbolBundle create({
    required Uint8List dwarfBytes,
    Uint8List? obfuscationBytes,
    required Map<String, dynamic> identity,
  }) {
    final dwarf = _dwarf(dwarfBytes);
    _map(obfuscationBytes);
    final manifest = <String, dynamic>{
      'format': 'dm-dart-symbols',
      'version': 1,
      'target': identity['target'],
      'runtime_mode': identity['runtime_mode'],
      'dart_revision': identity['dart_revision'],
      'program_id': identity['program_id'],
      'runtime_build_id': identity['runtime_build_id'],
      'artifact_sha256': identity['artifact_sha256'],
      'obfuscate': obfuscationBytes != null,
      'build_id': dwarf.buildId('arm64'),
      'files': {
        for (final entry in {
          'program.dwarf': dwarfBytes,
          if (obfuscationBytes != null) 'obfuscation.json': obfuscationBytes,
        }.entries)
          entry.key: {
            'size': entry.value.length,
            'sha256': sha256.convert(entry.value).toString(),
          },
      },
    };
    _identity(manifest);
    return DartSymbolBundle._(manifest, dwarfBytes, obfuscationBytes);
  }

  static void _identity(Map<String, dynamic> manifest) {
    for (final field in [
      'target',
      'runtime_mode',
      'dart_revision',
      'program_id',
      'runtime_build_id',
      'artifact_sha256',
    ]) {
      if (manifest[field] is! String || (manifest[field] as String).isEmpty) {
        throw FormatException('Missing or invalid symbol identity: $field');
      }
    }
    if (!['release', 'profile'].contains(manifest['runtime_mode']) ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(manifest['artifact_sha256'])) {
      throw const FormatException('Invalid symbol build identity');
    }
  }

  Uint8List toBytes() => _Zip.encode({
    'manifest.json': utf8.encode(
      '${const JsonEncoder.withIndent('  ').convert(manifest)}\n',
    ),
    'program.dwarf': dwarfBytes,
    if (obfuscationBytes != null) 'obfuscation.json': obfuscationBytes!,
  });

  static DartSymbolBundle fromFile(String path) =>
      fromBytes(File(path).readAsBytesSync());

  static DartSymbolBundle fromBytes(Uint8List bytes) {
    final files = _Zip.decode(bytes);
    if (!files.containsKey('manifest.json') ||
        !files.containsKey('program.dwarf')) {
      throw const FormatException(
        'Symbol bundle is missing manifest.json or program.dwarf',
      );
    }
    final decoded = jsonDecode(utf8.decode(files['manifest.json']!));
    if (decoded is! Map<String, dynamic> ||
        decoded['format'] != 'dm-dart-symbols') {
      throw const FormatException('Not a dm Dart symbol bundle');
    }
    if (decoded['version'] != 1)
      throw FormatException(
        'Unsupported symbol bundle version: ${decoded['version']}',
      );
    _identity(decoded);
    final entries = decoded['files'];
    final hasMap = files.containsKey('obfuscation.json');
    if (entries is! Map ||
        entries.length != files.length - 1 ||
        decoded['obfuscate'] != hasMap) {
      throw const FormatException('Incomplete symbol bundle file manifest');
    }
    for (final entry in files.entries.where((e) => e.key != 'manifest.json')) {
      final expected = entries[entry.key];
      if (expected is! Map ||
          expected['size'] != entry.value.length ||
          expected['sha256'] != sha256.convert(entry.value).toString()) {
        throw FormatException('Symbol bundle checksum mismatch: ${entry.key}');
      }
    }
    final result = DartSymbolBundle._(
      decoded,
      files['program.dwarf']!,
      files['obfuscation.json'],
    );
    if (decoded['build_id'] != result.dwarf.buildId('arm64')) {
      throw const FormatException('Symbol bundle DWARF build ID mismatch');
    }
    _map(result.obfuscationBytes);
    return result;
  }
}

// Deliberately small ZIP32 profile: fixed flat names, no extraction, encryption,
// ZIP64 or multipart archives. Compression uses Dart's standard raw Deflate.
class _Zip {
  static const names = {'manifest.json', 'program.dwarf', 'obfuscation.json'};
  static final _crcTable = List<int>.generate(256, (value) {
    var crc = value;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xedb88320 : 0);
    }
    return crc;
  });

  static int _crc(List<int> bytes) {
    var crc = 0xffffffff;
    for (final byte in bytes) {
      crc = (crc >> 8) ^ _crcTable[(crc ^ byte) & 0xff];
    }
    return crc ^ 0xffffffff;
  }

  static Uint8List encode(Map<String, List<int>> files) {
    final output = BytesBuilder(), central = BytesBuilder();
    for (final entry in files.entries) {
      final name = utf8.encode(entry.key), data = entry.value;
      final packed = ZLibCodec(raw: true).encode(data), crc = _crc(data);
      final offset = output.length;
      if (data.length >= 0xffffffff ||
          packed.length >= 0xffffffff ||
          offset >= 0xffffffff) {
        throw const FormatException('Symbol bundle exceeds ZIP32 size limits');
      }
      final local = ByteData(30);
      local.setUint32(0, 0x04034b50, Endian.little);
      local.setUint16(4, 20, Endian.little);
      local.setUint16(8, 8, Endian.little);
      local.setUint16(
        12,
        33,
        Endian.little,
      ); // 1980-01-01; deterministic output.
      local.setUint32(14, crc, Endian.little);
      local.setUint32(18, packed.length, Endian.little);
      local.setUint32(22, data.length, Endian.little);
      local.setUint16(26, name.length, Endian.little);
      output
        ..add(local.buffer.asUint8List())
        ..add(name)
        ..add(packed);
      final header = ByteData(46);
      header.setUint32(0, 0x02014b50, Endian.little);
      header.setUint16(4, 20, Endian.little);
      header.setUint16(6, 20, Endian.little);
      header.setUint16(10, 8, Endian.little);
      header.setUint16(14, 33, Endian.little);
      header.setUint32(16, crc, Endian.little);
      header.setUint32(20, packed.length, Endian.little);
      header.setUint32(24, data.length, Endian.little);
      header.setUint16(28, name.length, Endian.little);
      header.setUint32(42, offset, Endian.little);
      central
        ..add(header.buffer.asUint8List())
        ..add(name);
    }
    final end = ByteData(22);
    end.setUint32(0, 0x06054b50, Endian.little);
    end.setUint16(8, files.length, Endian.little);
    end.setUint16(10, files.length, Endian.little);
    end.setUint32(12, central.length, Endian.little);
    end.setUint32(16, output.length, Endian.little);
    return (output
          ..add(central.takeBytes())
          ..add(end.buffer.asUint8List()))
        .takeBytes();
  }

  static Map<String, Uint8List> decode(Uint8List bytes) {
    Never invalid() => throw const FormatException(
      'Invalid .dmsym ZIP container; expected a complete dm symbol bundle',
    );

    if (bytes.length < 22) invalid();
    final view = ByteData.sublistView(bytes);

    int u16(int at) => view.getUint16(at, Endian.little);

    int u32(int at) => view.getUint32(at, Endian.little);

    final end = bytes.length - 22;
    if (u32(end) != 0x06054b50 ||
        u16(end + 4) != 0 ||
        u16(end + 6) != 0 ||
        u16(end + 8) != u16(end + 10) ||
        u16(end + 20) != 0)
      invalid();
    final count = u16(end + 10), start = u32(end + 16), size = u32(end + 12);
    if (count < 2 || count > 3 || start + size != end) invalid();
    var at = start, nextLocal = 0;
    final result = <String, Uint8List>{};
    for (var i = 0; i < count; i++) {
      if (at + 46 > end || u32(at) != 0x02014b50) invalid();
      final flags = u16(at + 8), method = u16(at + 10), crc = u32(at + 16);
      final packed = u32(at + 20),
          length = u32(at + 24),
          nameLength = u16(at + 28);
      final extra = u16(at + 30), comment = u16(at + 32), local = u32(at + 42);
      if (at + 46 + nameLength + extra + comment > end ||
          u16(at + 34) != 0 ||
          flags & ~0x800 != 0 ||
          ![0, 8].contains(method) ||
          local != nextLocal ||
          local + 30 > start)
        invalid();
      final nameBytes = Uint8List.sublistView(
        bytes,
        at + 46,
        at + 46 + nameLength,
      );
      final name = utf8.decode(nameBytes);
      if (!names.contains(name) ||
          result.containsKey(name) ||
          u32(local) != 0x04034b50 ||
          u16(local + 6) != flags ||
          u16(local + 8) != method ||
          u32(local + 14) != crc ||
          u32(local + 18) != packed ||
          u32(local + 22) != length ||
          u16(local + 26) != nameLength)
        invalid();
      final dataAt = local + 30 + nameLength + u16(local + 28);
      if (dataAt + packed > start ||
          utf8.decode(bytes.sublist(local + 30, local + 30 + nameLength)) !=
              name)
        invalid();
      final data = Uint8List.sublistView(bytes, dataAt, dataAt + packed);
      final Uint8List unpacked;
      if (method == 0) {
        unpacked = data;
      } else {
        final sink = _LimitedBytes(length);
        ZLibDecoder(raw: true).startChunkedConversion(sink)
          ..add(data)
          ..close();
        unpacked = sink.bytes.takeBytes();
      }
      if (unpacked.length != length || _crc(unpacked) != crc) invalid();
      result[name] = unpacked;
      nextLocal = dataAt + packed;
      at += 46 + nameLength + extra + comment;
    }
    if (at != end || nextLocal != start) invalid();
    return result;
  }
}

class _LimitedBytes implements Sink<List<int>> {
  final int limit;
  final bytes = BytesBuilder(copy: false);

  _LimitedBytes(this.limit);

  @override
  void add(List<int> chunk) {
    if (bytes.length + chunk.length > limit)
      throw const FormatException('Invalid symbol ZIP entry size');
    bytes.add(chunk);
  }

  @override
  void close() {}
}
