import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Computes the same full-file SHA-1 exposed by cloud libraries, using a fixed
/// reusable buffer instead of loading an entire audio file into memory.
class LocalContentHasher {
  const LocalContentHasher({this.chunkSize = 64 * 1024})
    : assert(chunkSize > 0);

  final int chunkSize;

  Future<String> hashFile(File file, {void Function()? checkCancelled}) async {
    checkCancelled?.call();
    final reader = await file.open();
    try {
      final output = _DigestSink();
      final input = sha1.startChunkedConversion(output);
      final buffer = Uint8List(chunkSize);
      while (true) {
        checkCancelled?.call();
        final count = await reader.readInto(buffer);
        checkCancelled?.call();
        if (count == 0) break;
        input.add(Uint8List.sublistView(buffer, 0, count));
      }
      input.close();
      return output.digest!.toString();
    } finally {
      await reader.close();
    }
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest value) => digest = value;

  @override
  void close() {}
}
