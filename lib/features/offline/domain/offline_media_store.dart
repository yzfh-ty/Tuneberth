import 'dart:convert';

enum OfflineMediaStoreKind { privateFiles, androidSaf }

enum OfflineMediaPublicationPhase { creating, created, copying, verified }

const maximumOfflineMediaBytes = 16 * 1024 * 1024 * 1024;
const maximumOfflineStorageGeneration = 9007199254740991;
final _storeToken = RegExp(r'^[a-f0-9]{32}$');
final _mediaDigest = RegExp(r'^[a-f0-9]{40}$');

void _exactKeys(Map value, Set<String> keys) {
  if (value.length != keys.length || !keys.containsAll(value.keys)) {
    throw const FormatException('Invalid offline media record');
  }
}

String _text(Object? value, {int maximum = 16384}) {
  if (value is! String ||
      value.isEmpty ||
      value.length > maximum ||
      value.contains('\u0000')) {
    throw const FormatException('Invalid offline media text');
  }
  return value;
}

String _token(Object? value) {
  final text = _text(value, maximum: 32);
  if (!_storeToken.hasMatch(text)) {
    throw const FormatException('Invalid media identity');
  }
  return text;
}

String _contentUri(Object? value) {
  final text = _text(value);
  final uri = Uri.tryParse(text);
  if (uri == null ||
      !uri.isScheme('content') ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.path.isEmpty) {
    throw const FormatException('Invalid media document URI');
  }
  return text;
}

int _positive(Object? value, int maximum) {
  if (value is! int || value <= 0 || value > maximum) {
    throw const FormatException('Invalid offline media number');
  }
  return value;
}

int _nonNegative(Object? value, int maximum) {
  if (value is! int || value < 0 || value > maximum) {
    throw const FormatException('Invalid offline media number');
  }
  return value;
}

/// A native, persistently read/write-authorized managed tree. The Android
/// grant timestamp is distinct from the Owner's storage configuration epoch.
final class OfflineNativeStore {
  const OfflineNativeStore({
    required this.treeUri,
    required this.rootUri,
    required this.markerUri,
    required this.storeId,
    required this.grantPersistedAtMillis,
  });

  final String treeUri;
  final String rootUri;
  final String markerUri;
  final String storeId;
  final int grantPersistedAtMillis;

  Map<String, Object?> toJson() {
    final result = <String, Object?>{
      'version': 1,
      'treeUri': treeUri,
      'rootUri': rootUri,
      'markerUri': markerUri,
      'storeId': storeId,
      'grantPersistedAtMillis': grantPersistedAtMillis,
    };
    fromJson(result);
    return result;
  }

  static OfflineNativeStore fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('Invalid native media store');
    _exactKeys(raw, {
      'version',
      'treeUri',
      'rootUri',
      'markerUri',
      'storeId',
      'grantPersistedAtMillis',
    });
    if (raw['version'] is! int || raw['version'] != 1) {
      throw const FormatException('Unsupported native media store');
    }
    final tree = _contentUri(raw['treeUri']);
    final root = _contentUri(raw['rootUri']);
    final marker = _contentUri(raw['markerUri']);
    if (Uri.parse(tree).authority != Uri.parse(root).authority ||
        Uri.parse(root).authority != Uri.parse(marker).authority) {
      throw const FormatException('Media store provider mismatch');
    }
    return OfflineNativeStore(
      treeUri: tree,
      rootUri: root,
      markerUri: marker,
      storeId: _token(raw['storeId']),
      grantPersistedAtMillis: _nonNegative(
        raw['grantPersistedAtMillis'],
        maximumOfflineStorageGeneration,
      ),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OfflineNativeStore &&
      treeUri == other.treeUri &&
      rootUri == other.rootUri &&
      markerUri == other.markerUri &&
      storeId == other.storeId &&
      grantPersistedAtMillis == other.grantPersistedAtMillis;
  @override
  int get hashCode =>
      Object.hash(treeUri, rootUri, markerUri, storeId, grantPersistedAtMillis);
}

/// A document whose ownership was acknowledged by the native store. This is
/// not content verification and must never independently authorize playback.
final class OfflineNativeDocument {
  const OfflineNativeDocument({
    required this.documentUri,
    required this.documentId,
    required this.creationId,
    required this.storeId,
    required this.ownershipProof,
  });

  final String documentUri;
  final String documentId;
  final String creationId;
  final String storeId;
  final String ownershipProof;

  Map<String, Object?> toJson() {
    final result = <String, Object?>{
      'version': 1,
      'documentUri': documentUri,
      'documentId': documentId,
      'creationId': creationId,
      'storeId': storeId,
      'ownershipProof': ownershipProof,
    };
    fromJson(result);
    return result;
  }

  static OfflineNativeDocument fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('Invalid media document');
    _exactKeys(raw, {
      'version',
      'documentUri',
      'documentId',
      'creationId',
      'storeId',
      'ownershipProof',
    });
    if (raw['version'] is! int || raw['version'] != 1) {
      throw const FormatException('Unsupported media document');
    }
    return OfflineNativeDocument(
      documentUri: _contentUri(raw['documentUri']),
      documentId: _text(raw['documentId'], maximum: 8192),
      creationId: _token(raw['creationId']),
      storeId: _token(raw['storeId']),
      ownershipProof: _text(raw['ownershipProof'], maximum: 4096),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OfflineNativeDocument &&
      documentUri == other.documentUri &&
      documentId == other.documentId &&
      creationId == other.creationId &&
      storeId == other.storeId &&
      ownershipProof == other.ownershipProof;
  @override
  int get hashCode =>
      Object.hash(documentUri, documentId, creationId, storeId, ownershipProof);
}

final class OfflineMediaStoreDescriptor {
  const OfflineMediaStoreDescriptor({
    required this.kind,
    required this.storeId,
    required this.storageGeneration,
    this.nativeStore,
  });

  final OfflineMediaStoreKind kind;
  final String storeId;
  final int storageGeneration;
  final OfflineNativeStore? nativeStore;

  Map<String, Object?> toJson() {
    final result = <String, Object?>{
      'version': 1,
      'kind': kind.name,
      'storeId': storeId,
      'storageGeneration': storageGeneration,
      'nativeStore': nativeStore?.toJson(),
    };
    fromJson(result);
    return result;
  }

  static OfflineMediaStoreDescriptor fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('Invalid media store descriptor');
    }
    _exactKeys(raw, {
      'version',
      'kind',
      'storeId',
      'storageGeneration',
      'nativeStore',
    });
    if (raw['version'] is! int || raw['version'] != 1) {
      throw const FormatException('Unsupported media store descriptor');
    }
    final kind = OfflineMediaStoreKind.values
        .where((v) => v.name == raw['kind'])
        .firstOrNull;
    if (kind == null) throw const FormatException('Invalid media store kind');
    final native = raw['nativeStore'] == null
        ? null
        : OfflineNativeStore.fromJson(raw['nativeStore']);
    final id = _token(raw['storeId']);
    if ((kind == OfflineMediaStoreKind.androidSaf) != (native != null) ||
        (native != null && native.storeId != id)) {
      throw const FormatException('Media store descriptor mismatch');
    }
    return OfflineMediaStoreDescriptor(
      kind: kind,
      storeId: id,
      storageGeneration: _positive(
        raw['storageGeneration'],
        maximumOfflineStorageGeneration,
      ),
      nativeStore: native,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OfflineMediaStoreDescriptor &&
      kind == other.kind &&
      storeId == other.storeId &&
      storageGeneration == other.storageGeneration &&
      nativeStore == other.nativeStore;
  @override
  int get hashCode =>
      Object.hash(kind, storeId, storageGeneration, nativeStore);
}

/// Only a complete size/SHA-1 readback can produce a playable reference.
final class OfflineMediaReference {
  const OfflineMediaReference({
    required this.descriptor,
    required this.document,
    required this.byteSize,
    required this.sha1,
  });
  final OfflineMediaStoreDescriptor descriptor;
  final OfflineNativeDocument document;
  final int byteSize;
  final String sha1;
  Uri get uri => Uri.parse(document.documentUri);

  Map<String, Object?> toJson() {
    final result = <String, Object?>{
      'version': 1,
      'descriptor': descriptor.toJson(),
      'document': document.toJson(),
      'byteSize': byteSize,
      'sha1': sha1,
    };
    fromJson(result);
    return result;
  }

  static OfflineMediaReference fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('Invalid media reference');
    _exactKeys(raw, {'version', 'descriptor', 'document', 'byteSize', 'sha1'});
    if (raw['version'] is! int ||
        raw['version'] != 1 ||
        raw['sha1'] is! String ||
        !_mediaDigest.hasMatch(raw['sha1'] as String)) {
      throw const FormatException('Invalid media reference fingerprint');
    }
    final descriptor = OfflineMediaStoreDescriptor.fromJson(raw['descriptor']);
    final document = OfflineNativeDocument.fromJson(raw['document']);
    if (descriptor.kind != OfflineMediaStoreKind.androidSaf ||
        descriptor.storeId != document.storeId ||
        Uri.parse(descriptor.nativeStore!.treeUri).authority !=
            Uri.parse(document.documentUri).authority) {
      throw const FormatException('Media reference store mismatch');
    }
    return OfflineMediaReference(
      descriptor: descriptor,
      document: document,
      byteSize: _positive(raw['byteSize'], maximumOfflineMediaBytes),
      sha1: raw['sha1'] as String,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OfflineMediaReference &&
      descriptor == other.descriptor &&
      document == other.document &&
      byteSize == other.byteSize &&
      sha1 == other.sha1;
  @override
  int get hashCode => Object.hash(descriptor, document, byteSize, sha1);
}

/// Private write-ahead state. A created/copying document is owned but not
/// playable. Unknown creation results stay explicit, never matched by name.
final class OfflineMediaPublication {
  const OfflineMediaPublication({
    required this.descriptor,
    required this.creationId,
    this.phase = OfflineMediaPublicationPhase.creating,
    this.document,
    this.copiedBytes = 0,
  });
  final OfflineMediaStoreDescriptor descriptor;
  final String creationId;
  final OfflineMediaPublicationPhase phase;
  final OfflineNativeDocument? document;
  final int copiedBytes;

  OfflineMediaPublication copyWith({
    OfflineMediaPublicationPhase? phase,
    OfflineNativeDocument? document,
    int? copiedBytes,
  }) => OfflineMediaPublication(
    descriptor: descriptor,
    creationId: creationId,
    phase: phase ?? this.phase,
    document: document ?? this.document,
    copiedBytes: copiedBytes ?? this.copiedBytes,
  );

  Map<String, Object?> toJson() {
    final result = <String, Object?>{
      'version': 1,
      'descriptor': descriptor.toJson(),
      'creationId': creationId,
      'phase': phase.name,
      'document': document?.toJson(),
      'copiedBytes': copiedBytes,
    };
    fromJson(result);
    return result;
  }

  static OfflineMediaPublication fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('Invalid publication');
    _exactKeys(raw, {
      'version',
      'descriptor',
      'creationId',
      'phase',
      'document',
      'copiedBytes',
    });
    if (raw['version'] is! int || raw['version'] != 1) {
      throw const FormatException('Unsupported publication');
    }
    final descriptor = OfflineMediaStoreDescriptor.fromJson(raw['descriptor']);
    final id = _token(raw['creationId']);
    final phase = OfflineMediaPublicationPhase.values
        .where((v) => v.name == raw['phase'])
        .firstOrNull;
    final document = raw['document'] == null
        ? null
        : OfflineNativeDocument.fromJson(raw['document']);
    final bytes = raw['copiedBytes'];
    if (descriptor.kind != OfflineMediaStoreKind.androidSaf ||
        phase == null ||
        bytes is! int ||
        bytes < 0 ||
        bytes > maximumOfflineMediaBytes ||
        ((phase == OfflineMediaPublicationPhase.creating ||
                phase == OfflineMediaPublicationPhase.created) &&
            bytes != 0) ||
        (phase == OfflineMediaPublicationPhase.creating) !=
            (document == null) ||
        (document != null &&
            (document.creationId != id ||
                document.storeId != descriptor.storeId ||
                Uri.parse(document.documentUri).authority !=
                    Uri.parse(descriptor.nativeStore!.treeUri).authority))) {
      throw const FormatException('Inconsistent publication');
    }
    return OfflineMediaPublication(
      descriptor: descriptor,
      creationId: id,
      phase: phase,
      document: document,
      copiedBytes: bytes,
    );
  }
}

String offlineMediaCanonicalJson(Map<String, Object?> value) =>
    jsonEncode(value);
