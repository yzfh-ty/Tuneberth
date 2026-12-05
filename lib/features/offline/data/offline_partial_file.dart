import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// An entity validator usable with If-Range, never a URL or request header bag.
final class OfflineResumeValidator {
  const OfflineResumeValidator._(this.etag, this.lastModified);

  final String? etag;
  final String? lastModified;
  String get ifRange => etag ?? lastModified!;

  static OfflineResumeValidator? fromHeaders(Map<String, String> headers) {
    final tag = headers['etag'];
    if (_strongTag(tag)) return OfflineResumeValidator._(tag, null);
    // A date is a strong validator only when the origin's Date is at least a
    // minute newer. Same-second changes must not splice two representations.
    final modified = _date(headers['last-modified']);
    final date = _date(headers['date']);
    if (modified != null &&
        date != null &&
        date.difference(modified) >= const Duration(seconds: 60)) {
      return OfflineResumeValidator._(null, HttpDate.format(modified));
    }
    return null;
  }

  bool matches(Map<String, String> headers) {
    if (etag != null) return headers['etag'] == etag;
    final returned = _date(headers['last-modified']);
    return returned != null && HttpDate.format(returned) == lastModified;
  }

  Map<String, String> encode() => {
    'etag': ?etag,
    'lastModified': ?lastModified,
  };

  static OfflineResumeValidator? decode(Object? raw) {
    if (raw is! Map) return null;
    final tag = raw['etag'];
    if (tag is String && _strongTag(tag) && raw['lastModified'] == null) {
      return OfflineResumeValidator._(tag, null);
    }
    final modified = raw['lastModified'];
    if (tag == null && modified is String) {
      final date = _date(modified);
      if (date != null && HttpDate.format(date) == modified) {
        return OfflineResumeValidator._(null, modified);
      }
    }
    return null;
  }

  static bool _strongTag(String? value) =>
      value != null &&
      value.length >= 2 &&
      value.length <= 1024 &&
      value.startsWith('"') &&
      value.endsWith('"') &&
      value
          .substring(1, value.length - 1)
          .codeUnits
          .every(
            (code) =>
                code == 0x21 ||
                (code >= 0x23 && code <= 0x7e) ||
                (code >= 0x80 && code <= 0xff),
          );

  static DateTime? _date(String? value) {
    if (value == null || value.length > 128) return null;
    try {
      return HttpDate.parse(value);
    } on HttpException {
      return null;
    } on FormatException {
      return null;
    }
  }
}

/// Strict single byte range. Unknown/multipart ranges cannot be appended.
final class OfflineResponseRange {
  const OfflineResponseRange(this.start, this.end, this.total);

  final int start;
  final int end;
  final int total;
  int get length => end - start + 1;

  static OfflineResponseRange? tryParse(String? value) {
    if (value == null || value.length > 100) return null;
    final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(value);
    if (match == null) return null;
    final start = int.tryParse(match[1]!);
    final end = int.tryParse(match[2]!);
    final total = int.tryParse(match[3]!);
    if (start == null ||
        end == null ||
        total == null ||
        start < 0 ||
        end < start ||
        total <= end) {
      return null;
    }
    return OfflineResponseRange(start, end, total);
  }
}

/// Bounded, independently checksummed checkpoints for an untrusted partial.
///
/// Metadata contains only file identity, lengths, an entity validator and block
/// digests. A crash may leave extra uncheckpointed bytes; those are never reused.
/// All writer/cleanup calls must remain under the manager's directory/run lock.
final class OfflinePartialFile {
  OfflinePartialFile({
    required this.part,
    required this.identity,
    required this.expectedSize,
    required this.hasExpectedSha1,
    required this.maximumBytes,
  });

  static const blockBytes = 4 * 1024 * 1024;
  static const _maximumMetadataBytes = 384 * 1024;
  static final _digestPattern = RegExp(r'^[a-f0-9]{64}$');

  final File part;
  final String identity;
  final int expectedSize;
  final bool hasExpectedSha1;
  final int maximumBytes;
  final _blocks = <String>[];
  final _tail = <int>[];
  RandomAccessFile? _writer;
  int receivedBytes = 0;
  int totalBytes = 0;
  OfflineResumeValidator? validator;

  File get metadata => File('${part.path}.resume.json');
  File get _temporary => File('${metadata.path}.tmp');
  bool get resumable => hasExpectedSha1 || validator != null;

  /// Cheap startup inspection. Full block verification occurs before reuse.
  Future<int> inspectProgress() async {
    final saved = await _readCheckpoint();
    if (saved == null) return 0;
    return saved.received;
  }

  Future<_Checkpoint?> _readCheckpoint() async {
    try {
      if (await FileSystemEntity.type(part.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await FileSystemEntity.type(metadata.path, followLinks: false) !=
              FileSystemEntityType.file) {
        return null;
      }
      if (await metadata.length() > _maximumMetadataBytes) return null;
      final raw = jsonDecode(await metadata.readAsString());
      if (raw is! Map || raw['version'] != 1 || raw['id'] != identity) {
        return null;
      }
      final received = raw['received'];
      final total = raw['total'];
      final blocks = raw['blocks'];
      final tail = raw['tail'];
      final decodedValidator = OfflineResumeValidator.decode(raw['validator']);
      if (received is! int ||
          received <= 0 ||
          received > maximumBytes ||
          total is! int ||
          total < 0 ||
          total > maximumBytes ||
          (total > 0 && received > total) ||
          (expectedSize > 0 && total != expectedSize) ||
          (!hasExpectedSha1 && decodedValidator == null) ||
          blocks is! List ||
          blocks.length != received ~/ blockBytes ||
          blocks.any(
            (item) => item is! String || !_digestPattern.hasMatch(item),
          ) ||
          tail is! String ||
          (received % blockBytes == 0
              ? tail.isNotEmpty
              : !_digestPattern.hasMatch(tail)) ||
          await part.length() < received) {
        return null;
      }
      return _Checkpoint(
        received,
        total,
        blocks.cast<String>(),
        tail,
        decodedValidator,
      );
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  /// Validate every reused byte; feed the caller's whole-file checksum/prefix.
  Future<void> restore({
    required void Function() checkCurrent,
    required void Function(List<int>) onPrefixBytes,
  }) async {
    final saved = await _readCheckpoint();
    checkCurrent();
    if (saved == null) {
      await discard();
      return;
    }
    final block = <int>[];
    var blockIndex = 0;
    var checkedBytes = 0;
    var valid = true;
    await for (final chunk in part.openRead(0, saved.received)) {
      checkCurrent();
      checkedBytes += chunk.length;
      var offset = 0;
      while (offset < chunk.length) {
        final count = (blockBytes - block.length).clamp(
          0,
          chunk.length - offset,
        );
        block.addAll(chunk.getRange(offset, offset + count));
        offset += count;
        if (block.length == blockBytes) {
          if (sha256.convert(block).toString() != saved.blocks[blockIndex++]) {
            valid = false;
            break;
          }
          block.clear();
        }
      }
      if (!valid) break;
    }
    checkCurrent();
    valid = valid && checkedBytes == saved.received;
    if (valid && block.isNotEmpty) {
      valid = sha256.convert(block).toString() == saved.tail;
    }
    if (!valid) {
      await discard();
      return;
    }
    receivedBytes = saved.received;
    totalBytes = saved.total;
    validator = saved.validator;
    _blocks.addAll(saved.blocks);
    _tail.addAll(block);
    // Only validated bytes can contribute to the final full-file checksum.
    await for (final chunk in part.openRead(0, receivedBytes)) {
      checkCurrent();
      onPrefixBytes(chunk);
    }
    checkCurrent();
  }

  Future<void> begin({
    required int total,
    required OfflineResumeValidator? entityValidator,
    required bool append,
  }) async {
    await _writer?.close();
    _writer = null;
    if (!append) {
      await discard();
      totalBytes = total;
      validator = entityValidator;
    } else {
      totalBytes = total;
      validator ??= entityValidator;
    }
    final type = await FileSystemEntity.type(part.path, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw const FileSystemException('Invalid offline partial');
    }
    _writer = await part.open(mode: FileMode.append);
    await _writer!.truncate(receivedBytes);
    await _writer!.setPosition(receivedBytes);
  }

  Future<void> append(
    List<int> bytes, {
    required void Function() checkCurrent,
  }) async {
    var offset = 0;
    while (offset < bytes.length) {
      checkCurrent();
      final count = (blockBytes - _tail.length).clamp(0, bytes.length - offset);
      await _writer!.writeFrom(bytes, offset, offset + count);
      _tail.addAll(bytes.getRange(offset, offset + count));
      offset += count;
      receivedBytes += count;
      if (_tail.length == blockBytes) {
        _blocks.add(sha256.convert(_tail).toString());
        _tail.clear();
        await checkpoint();
      }
    }
  }

  Future<void> checkpoint() async {
    await _writer?.flush();
    if (receivedBytes == 0 || !resumable) return;
    final payload = jsonEncode({
      'version': 1,
      'id': identity,
      'received': receivedBytes,
      'total': totalBytes,
      'validator': validator?.encode(),
      'blocks': _blocks,
      'tail': _tail.isEmpty ? '' : sha256.convert(_tail).toString(),
    });
    if (utf8.encode(payload).length > _maximumMetadataBytes) {
      throw const FileSystemException('Offline checkpoint is too large');
    }
    if (await FileSystemEntity.type(_temporary.path, followLinks: false) ==
        FileSystemEntityType.link) {
      await Link(_temporary.path).delete();
    }
    await _temporary.writeAsString(payload, flush: true);
    await _temporary.rename(metadata.path);
  }

  Future<void> close({required bool preserve}) async {
    try {
      if (preserve) await checkpoint();
    } finally {
      await _writer?.close();
      _writer = null;
    }
    if (!preserve || !resumable || receivedBytes == 0) await discard();
  }

  /// Complete bytes may be promoted even when the server offers no validator.
  Future<void> finish() async {
    try {
      await checkpoint();
    } finally {
      await _writer?.close();
      _writer = null;
    }
  }

  Future<void> discard() async {
    await _writer?.close();
    _writer = null;
    for (final file in [part, metadata, _temporary]) {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.file) await file.delete();
      if (type == FileSystemEntityType.link) await Link(file.path).delete();
    }
    receivedBytes = 0;
    totalBytes = 0;
    validator = null;
    _blocks.clear();
    _tail.clear();
  }

  Future<void> removeMetadata() async {
    for (final file in [metadata, _temporary]) {
      if (await file.exists()) await file.delete();
    }
  }
}

final class _Checkpoint {
  const _Checkpoint(
    this.received,
    this.total,
    this.blocks,
    this.tail,
    this.validator,
  );

  final int received;
  final int total;
  final List<String> blocks;
  final String tail;
  final OfflineResumeValidator? validator;
}
