import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../../core/network/bounded_range_reader.dart';

/// Extracts complete tag structures, never the large audio payload. The result
/// can be parsed by audio_metadata_reader's existing File-only API.
abstract final class CloudMetadataSnapshot {
  static const maxSnapshotBytes = 8 * 1024 * 1024;
  static const maxCoverBytes = 4 * 1024 * 1024;
  static const maxCommentBytes = 1024 * 1024;

  static bool supports(String extension) => const {
    'flac',
    'mp3',
    'm4a',
    'mp4',
    'alac',
  }.contains(extension.toLowerCase());

  static Future<Uint8List> extract(
    MetadataByteReader reader,
    String extension,
  ) async {
    await reader.read(
      0,
      math.min(64 * 1024, reader.totalSize > 0 ? reader.totalSize : 64 * 1024),
    );
    return switch (extension.toLowerCase()) {
      'flac' => _flac(reader),
      'mp3' => _mp3(reader),
      'm4a' || 'mp4' || 'alac' => _mp4(reader),
      _ => throw const CloudMetadataReadException(
        'unsupported audio container',
      ),
    };
  }

  static Future<Uint8List> _flac(MetadataByteReader reader) async {
    if (ascii.decode(await reader.read(0, 4), allowInvalid: true) != 'fLaC') {
      throw const CloudMetadataReadException('invalid FLAC signature');
    }
    final blocks = <({int type, Uint8List bytes})>[];
    var position = 4;
    var total = 4;
    var complete = false;
    for (var count = 0; count < 128; count++) {
      final header = await reader.read(position, 4);
      _require(header.length == 4);
      final type = header[0] & 0x7f;
      final length = (header[1] << 16) | (header[2] << 8) | header[3];
      _require(position + 4 + length <= reader.totalSize);
      if (type == 0 ||
          (type == 4 && length <= maxCommentBytes) ||
          (type == 6 && length <= maxCoverBytes + 8192)) {
        _require(length > 0 && total + 4 + length <= maxSnapshotBytes);
        final bytes = await reader.read(position + 4, length);
        _require(bytes.length == length);
        if (type == 0) {
          _require(length == 34);
          final rate = ByteData.sublistView(bytes).getUint64(10) >> 44;
          _require(rate > 0 && rate <= 768000);
        } else if (type == 4) {
          _validateVorbis(bytes);
        } else if (type == 6) {
          _validatePicture(bytes);
        }
        blocks.add((type: type, bytes: bytes));
        total += 4 + length;
      }
      position += 4 + length;
      if ((header[0] & 0x80) != 0) {
        complete = true;
        break;
      }
    }
    _require(complete && blocks.isNotEmpty && blocks.first.type == 0);
    final output = BytesBuilder(copy: false)..add(ascii.encode('fLaC'));
    for (var index = 0; index < blocks.length; index++) {
      final block = blocks[index];
      output.add([
        block.type | (index == blocks.length - 1 ? 0x80 : 0),
        (block.bytes.length >> 16) & 0xff,
        (block.bytes.length >> 8) & 0xff,
        block.bytes.length & 0xff,
      ]);
      output.add(block.bytes);
    }
    return output.takeBytes();
  }

  static Future<Uint8List> _mp3(MetadataByteReader reader) async {
    final header = await reader.read(0, 10);
    if (header.length == 10 &&
        ascii.decode(header.sublist(0, 3), allowInvalid: true) == 'ID3') {
      _require(header[3] == 3 || header[3] == 4);
      // Extended headers/unsynchronisation need a dedicated normalization path.
      _require((header[5] & 0xc0) == 0);
      final payloadLength = _synchsafe(header, 6);
      _require(payloadLength + 10 <= maxSnapshotBytes);
      final bytes = await reader.read(0, payloadLength + 10);
      _require(bytes.length == payloadLength + 10);
      var position = 10;
      var frameCount = 0;
      while (position + 10 <= bytes.length) {
        if (bytes[position] == 0) break;
        _require(++frameCount <= 4096);
        final length = header[3] == 4
            ? _synchsafe(bytes, position + 4)
            : ByteData.sublistView(bytes).getUint32(position + 4);
        _require(length > 0 && position + 10 + length <= bytes.length);
        position += 10 + length;
      }
      return bytes;
    }
    _require(reader.totalSize >= 128);
    final tail = await reader.read(reader.totalSize - 128, 128);
    _require(ascii.decode(tail.sublist(0, 3), allowInvalid: true) == 'TAG');
    return tail;
  }

  static Future<Uint8List> _mp4(MetadataByteReader reader) async {
    Uint8List? fileType;
    Uint8List? movie;
    var offset = 0;
    for (
      var count = 0;
      offset + 8 <= reader.totalSize && count < 128;
      count++
    ) {
      final header = await reader.read(offset, 16);
      _require(header.length >= 8);
      final data = ByteData.sublistView(header);
      var size = data.getUint32(0);
      final type = latin1.decode(header.sublist(4, 8));
      var headerSize = 8;
      if (size == 1) {
        _require(header.length == 16);
        size = data.getUint64(8);
        headerSize = 16;
      } else if (size == 0) {
        size = reader.totalSize - offset;
      }
      _require(size >= headerSize && offset + size <= reader.totalSize);
      if (type == 'ftyp') {
        _require(size <= 64 * 1024);
        fileType = await reader.read(offset, size);
      } else if (type == 'moov') {
        _require(size <= maxSnapshotBytes - (fileType?.length ?? 64 * 1024));
        movie = await reader.read(offset, size);
        _validateMp4Children(movie, headerSize, movie.length, 0);
      }
      if (fileType != null && movie != null) break;
      offset += size;
    }
    _require(fileType != null && movie != null);
    return Uint8List.fromList([...fileType!, ...movie!]);
  }

  static void _validateVorbis(Uint8List bytes) {
    final cursor = _Cursor(bytes);
    cursor.skip(cursor.uint32(Endian.little));
    final count = cursor.uint32(Endian.little);
    _require(count <= 4096);
    for (var i = 0; i < count; i++) {
      final length = cursor.uint32(Endian.little);
      _require(length <= maxCommentBytes);
      cursor.skip(length);
    }
  }

  static void _validatePicture(Uint8List bytes) {
    final cursor = _Cursor(bytes);
    cursor.skip(4);
    final mimeLength = cursor.uint32(Endian.big);
    _require(mimeLength <= 256);
    cursor.skip(mimeLength);
    final descriptionLength = cursor.uint32(Endian.big);
    _require(descriptionLength <= 4096);
    cursor.skip(descriptionLength + 16);
    final imageLength = cursor.uint32(Endian.big);
    _require(imageLength <= maxCoverBytes);
    cursor.skip(imageLength);
    _require(cursor.position == bytes.length);
  }

  static void _validateMp4Children(
    Uint8List bytes,
    int start,
    int end,
    int depth,
  ) {
    _require(depth <= 24);
    var position = start;
    var count = 0;
    while (position + 8 <= end) {
      _require(++count <= 4096);
      final data = ByteData.sublistView(bytes);
      var length = data.getUint32(position);
      final type = latin1.decode(bytes.sublist(position + 4, position + 8));
      var headerSize = 8;
      if (length == 1) {
        _require(position + 16 <= end);
        length = data.getUint64(position + 8);
        headerSize = 16;
      } else if (length == 0) {
        length = end - position;
      }
      _require(length >= headerSize && position + length <= end);
      var childOffset = position + headerSize;
      if (type == 'meta') childOffset += 4;
      if (type == 'stsd') childOffset += 8;
      if (const {
        'moov',
        'trak',
        'mdia',
        'minf',
        'stbl',
        'stsd',
        'udta',
        'meta',
        'ilst',
      }.contains(type)) {
        _validateMp4Children(bytes, childOffset, position + length, depth + 1);
      }
      position += length;
    }
  }

  static int _synchsafe(Uint8List bytes, int position) {
    var value = 0;
    for (var index = 0; index < 4; index++) {
      _require((bytes[position + index] & 0x80) == 0);
      value = (value << 7) | bytes[position + index];
    }
    return value;
  }

  static void _require(bool condition) {
    if (!condition) {
      throw const CloudMetadataReadException(
        'malformed or oversized audio tags',
      );
    }
  }
}

final class _Cursor {
  _Cursor(this.bytes);
  final Uint8List bytes;
  int position = 0;

  int uint32(Endian endian) {
    CloudMetadataSnapshot._require(position + 4 <= bytes.length);
    final value = ByteData.sublistView(bytes).getUint32(position, endian);
    position += 4;
    return value;
  }

  void skip(int length) {
    CloudMetadataSnapshot._require(
      length >= 0 && position + length <= bytes.length,
    );
    position += length;
  }
}
