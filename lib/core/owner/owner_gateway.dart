import 'dart:async';
import 'dart:convert';

import '../../features/library/domain/music_track.dart';
import '../../features/playback/domain/playback_source.dart';
import '../network/cloud115_gateway.dart';
import '../network/cloud115_content_identity.dart';
import '../auth/cloud115_account.dart';
import '../network/open115_exception.dart';
import '../network/open115_models.dart';
import 'owner_model_codec.dart';
import 'owner_rpc.dart';

/// Player-facing cloud projection. It owns no tokens, clients or refresh loop.
final class OwnerGatewayFacade
    implements Cloud115Gateway, Cloud115FreshContentGateway {
  OwnerGatewayFacade({
    required this._rpc,
    required this._sessionEpoch,
    this._account,
  }) {
    _connectionSubscription = _rpc.events.listen(
      (event) {
        if (event.kind == 'connected' ||
            event.kind == 'disconnected' ||
            event.kind == 'unavailable' ||
            event.kind == 'closed') {
          _connectionRevision++;
        }
      },
      onError: (Object _) => _connectionRevision++,
      onDone: () => _connectionRevision++,
    );
  }

  final OwnerRpc _rpc;
  final int Function() _sessionEpoch;
  final Cloud115Account? _account;
  late final StreamSubscription<OwnerRpcEvent> _connectionSubscription;
  int _connectionRevision = 0;
  final _contentObservations = Expando<_ContentObservation>();
  final _registered = <String, MusicTrack>{};
  final _registrationSizes = <String, int>{};
  final _sentForBoot = <String>{};
  String? _registrationBoot;
  int? _registrationEpoch;
  int _registrationBytes = 0;
  bool _disposed = false;

  static const maximumRegistrations = 20000;
  static const maximumRegistrationBytes = 64 * 1024 * 1024;

  @override
  int get sessionEpoch => _sessionEpoch();

  void _checkOpen() {
    if (_disposed || _rpc.isClosed) throw const OwnerUnavailableException();
  }

  @override
  void registerKnownTrack(MusicTrack track) {
    _checkOpen();
    _observeAuthority();
    final encoded = OwnerModelCodec.track(track);
    final bytes = utf8.encode(jsonEncode(encoded)).length;
    final total =
        _registrationBytes - (_registrationSizes[track.id] ?? 0) + bytes;
    if ((!_registered.containsKey(track.id) &&
            _registered.length >= maximumRegistrations) ||
        total > maximumRegistrationBytes) {
      throw const OwnerProtocolException();
    }
    _registered[track.id] = track;
    _registrationSizes[track.id] = bytes;
    _registrationBytes = total;
    _rpc.directive('gateway.register', {'track': encoded});
    _sentForBoot.add(track.id);
  }

  void _observeAuthority() {
    final boot = _rpc.bootId;
    final epoch = sessionEpoch;
    if (_registrationBoot != boot) {
      // A new runtime has no known-track table. Rebuild only the identities
      // needed by a later query; bulk re-registration could fill the outbox.
      _sentForBoot.clear();
    } else if (_registrationEpoch != null && _registrationEpoch != epoch) {
      // An actual in-process account replacement must not reuse registration
      // from the previous account. A boot remap is handled by the branch above.
      _registered.clear();
      _registrationSizes.clear();
      _sentForBoot.clear();
      _registrationBytes = 0;
    }
    _registrationBoot = boot;
    _registrationEpoch = epoch;
  }

  void _restoreRegistrations(Iterable<String> ids) {
    _observeAuthority();
    for (final id in ids.toSet()) {
      final track = _registered[id];
      if (track != null && !_sentForBoot.contains(id)) {
        _rpc.directive('gateway.register', {
          'track': OwnerModelCodec.track(track),
        });
        _sentForBoot.add(id);
      }
    }
  }

  @override
  void invalidateDownloadCache([String? trackId]) {
    _checkOpen();
    if (trackId != null) _id(trackId);
    _rpc.directive('gateway.invalidate', {'trackId': trackId});
  }

  Future<Map<String, Object?>> _call(
    String operation,
    Map<String, Object?> payload, {
    bool Function()? isCancelled,
    void Function(Map<String, Object?> progress)? onProgress,
    Iterable<String> registrationIds = const [],
    bool ensureConnected = true,
  }) async {
    _checkOpen();
    final epoch = sessionEpoch;
    final rpc = _rpc;
    if (ensureConnected && rpc is OwnerRpcReady) {
      await (rpc as OwnerRpcReady).ensureConnected();
    }
    _checkOpen();
    if (epoch != sessionEpoch || (isCancelled?.call() ?? false)) {
      throw _cancelled();
    }
    _restoreRegistrations(registrationIds);
    final boot = _rpc.bootId;
    final connectionRevision = _connectionRevision;
    bool cancelled() =>
        _disposed ||
        _rpc.isClosed ||
        epoch != sessionEpoch ||
        boot != _rpc.bootId ||
        connectionRevision != _connectionRevision ||
        (isCancelled?.call() ?? false);
    if (cancelled()) throw _cancelled();
    final result = await _rpc.call(
      operation,
      payload,
      isCancelled: cancelled,
      onProgress: onProgress == null
          ? null
          : (progress) {
              if (!cancelled()) onProgress(progress);
            },
    );
    if (cancelled()) throw _cancelled();
    return result;
  }

  @override
  Future<List<MusicTrack>> listTracks(String directoryId) =>
      listTracksWithProgress(directoryId);

  @override
  Future<List<MusicTrack>> listTracksWithProgress(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final result = await _call(
      'gateway.listTracks',
      {'directoryId': _directory(directoryId)},
      isCancelled: isCancelled,
      onProgress: onProgress == null
          ? null
          : (value) {
              OwnerModelCodec.fields(value, const {
                'scannedFolders',
                'foundTracks',
              });
              onProgress(
                OwnerModelCodec.integer(value, 'scannedFolders'),
                OwnerModelCodec.integer(value, 'foundTracks'),
              );
            },
    );
    OwnerModelCodec.fields(result, const {'tracks'});
    return _tracks(result['tracks']);
  }

  @override
  Future<List<CloudFolder>> listFolders(String parentId) async {
    final result = await _call('gateway.listFolders', {
      'parentId': _directory(parentId),
    });
    OwnerModelCodec.fields(result, const {'folders'});
    return List<CloudFolder>.unmodifiable(
      OwnerModelCodec.list(result['folders']).map(OwnerModelCodec.readFolder),
    );
  }

  @override
  Future<MusicTrack> getTrack(String trackId) async {
    final result = await _call(
      'gateway.getTrack',
      {'trackId': _id(trackId)},
      registrationIds: [trackId],
    );
    OwnerModelCodec.fields(result, const {'track'});
    return OwnerModelCodec.readTrack(result['track']);
  }

  @override
  bool isContentIdentityCurrent(Cloud115ContentIdentity identity) {
    final observation = _contentObservations[identity];
    final account = _account;
    return observation != null &&
        account != null &&
        !_disposed &&
        !_rpc.isClosed &&
        observation.uiEpoch == sessionEpoch &&
        observation.bootId == _rpc.bootId &&
        observation.connectionRevision == _connectionRevision &&
        identity.ownerBootId == observation.bootId &&
        account.isConnected &&
        !account.disconnectPending &&
        !account.isDisconnecting &&
        account.user?.userId == identity.userId &&
        account.authorizationGeneration == identity.authorizationGeneration &&
        account.appId == identity.appId;
  }

  @override
  Future<Cloud115ContentIdentity> fetchFreshContentIdentity(
    String trackId, {
    bool Function()? isCancelled,
  }) async {
    _checkOpen();
    if (isCancelled?.call() ?? false) throw _cancelled();
    Cloud115FileContent.fileIdForTrack(trackId);
    // Attaching can establish the first boot or replace a lost connection.
    // Only the resulting lease/account state may issue a fresh observation.
    final rpc = _rpc;
    if (rpc is OwnerRpcReady) await (rpc as OwnerRpcReady).ensureConnected();
    _checkOpen();
    if (isCancelled?.call() ?? false) throw _cancelled();
    final account = _account;
    if (account == null ||
        !account.isConnected ||
        account.authorizationGeneration == null ||
        account.disconnectPending ||
        account.isDisconnecting) {
      throw const Open115Exception(
        kind: Open115ErrorKind.apiError,
        message: '115 当前账号尚不可验证',
      );
    }
    final epoch = sessionEpoch;
    final boot = _rpc.bootId;
    final connectionRevision = _connectionRevision;
    final scope = (
      userId: account.user?.userId,
      generation: account.authorizationGeneration,
      appId: account.appId,
    );
    bool current() =>
        epoch == sessionEpoch &&
        boot == _rpc.bootId &&
        connectionRevision == _connectionRevision &&
        account.isConnected &&
        !account.disconnectPending &&
        !account.isDisconnecting &&
        account.user?.userId == scope.userId &&
        account.authorizationGeneration == scope.generation &&
        account.appId == scope.appId;
    // Fresh content must never restore stale database registrations first.
    final result = await _call(
      'gateway.freshContent',
      {'trackId': _id(trackId)},
      isCancelled: () => !current() || (isCancelled?.call() ?? false),
      ensureConnected: false,
    );
    if (!current()) throw _cancelled();
    OwnerModelCodec.fields(result, const {'identity'});
    final decoded = OwnerModelCodec.readContentIdentity(result['identity']);
    if (decoded.file.trackId != trackId) throw const OwnerProtocolException();
    final identity = decoded.forOwnerBoot(boot);
    _contentObservations[identity] = _ContentObservation(
      epoch,
      boot,
      connectionRevision,
    );
    if (!isContentIdentityCurrent(identity)) throw _cancelled();
    return identity;
  }

  @override
  Future<MusicTrack> enrichTrack(
    MusicTrack track, {
    bool Function()? isCancelled,
  }) async {
    final result = await _call('gateway.enrichTrack', {
      'track': OwnerModelCodec.track(track),
    }, isCancelled: isCancelled);
    OwnerModelCodec.fields(result, const {'track'});
    final enriched = OwnerModelCodec.readTrack(result['track']);
    _sameIdentity(track, enriched);
    return enriched;
  }

  @override
  Future<List<MusicTrack>> enrichTracks(
    List<MusicTrack> tracks, {
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
  }) async {
    final input = List<MusicTrack>.of(tracks);
    _checkCollection(input.length);
    final result = await _call(
      'gateway.enrichTracks',
      {'tracks': input.map(OwnerModelCodec.track).toList()},
      isCancelled: isCancelled,
      onProgress: onProgress == null
          ? null
          : (value) {
              OwnerModelCodec.fields(value, const {'completed', 'total'});
              final total = OwnerModelCodec.integer(
                value,
                'total',
                max: input.length,
              );
              final completed = OwnerModelCodec.integer(
                value,
                'completed',
                max: total,
              );
              if (total != input.length) throw const OwnerProtocolException();
              onProgress(completed, total);
            },
    );
    OwnerModelCodec.fields(result, const {'tracks'});
    final enriched = _tracks(result['tracks']);
    _sameTrackOrder(input, enriched);
    return enriched;
  }

  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  }) async {
    if (pickCode != null && pickCode.length > 4096) {
      throw const OwnerProtocolException();
    }
    final result = await _call(
      'gateway.resolve',
      {
        'trackId': _id(trackId),
        'pickCode': pickCode,
        'forceRefresh': forceRefresh,
      },
      registrationIds: [trackId],
    );
    OwnerModelCodec.fields(result, const {'source'});
    final source = OwnerModelCodec.readSource(result['source']);
    if (source.trackId != trackId) throw const OwnerProtocolException();
    return source;
  }

  /// Ends only this projection; the shared runtime owns network resources.
  void dispose() {
    _disposed = true;
    unawaited(_connectionSubscription.cancel());
    _registered.clear();
    _registrationSizes.clear();
    _sentForBoot.clear();
    _registrationBytes = 0;
  }
}

/// Executes cloud requests in the existing single account runtime. Calls are
/// not queued behind one another; cancellation and session fences are local to
/// each operation, so a slow scan cannot delay account revocation.
final class OwnerGatewayHandler implements OwnerRpcHandler {
  OwnerGatewayHandler({required this._gateway});
  final Cloud115Gateway _gateway;

  static const _operations = {
    'gateway.register',
    'gateway.invalidate',
    'gateway.getTrack',
    'gateway.listFolders',
    'gateway.listTracks',
    'gateway.enrichTrack',
    'gateway.enrichTracks',
    'gateway.resolve',
    'gateway.freshContent',
  };

  @override
  bool accepts(String operation) => _operations.contains(operation);

  @override
  Future<Map<String, Object?>> handle(
    String operation,
    Map<String, Object?> payload,
    OwnerCallContext context,
  ) async {
    if (!accepts(operation)) throw const OwnerProtocolException();
    final epoch = _gateway.sessionEpoch;
    bool cancelled() => context.isCancelled() || epoch != _gateway.sessionEpoch;
    void check() {
      if (cancelled()) throw _cancelled();
    }

    void progress(Map<String, Object?> value) {
      if (!cancelled()) context.progress(value);
    }

    check();
    final Map<String, Object?> result;
    switch (operation) {
      case 'gateway.register':
        OwnerModelCodec.fields(payload, const {'track'});
        _gateway.registerKnownTrack(
          OwnerModelCodec.readTrack(payload['track']),
        );
        return const {};
      case 'gateway.invalidate':
        OwnerModelCodec.fields(payload, const {'trackId'});
        final trackId = payload['trackId'];
        if (trackId != null && trackId is! String) {
          throw const OwnerProtocolException();
        }
        _gateway.invalidateDownloadCache(
          trackId == null ? null : _id(trackId as String),
        );
        return const {};
      case 'gateway.getTrack':
        OwnerModelCodec.fields(payload, const {'trackId'});
        final track = await _gateway.getTrack(_payloadId(payload, 'trackId'));
        result = {'track': OwnerModelCodec.track(track)};
      case 'gateway.freshContent':
        OwnerModelCodec.fields(payload, const {'trackId'});
        final gateway = _gateway;
        if (gateway is! Cloud115FreshContentGateway) {
          throw const Open115Exception(
            kind: Open115ErrorKind.apiError,
            message: '115 当前来源不支持完整内容验证',
          );
        }
        final freshGateway = gateway as Cloud115FreshContentGateway;
        final id = _payloadId(payload, 'trackId');
        final identity = await freshGateway.fetchFreshContentIdentity(
          id,
          isCancelled: cancelled,
        );
        check();
        // Epoch alone is insufficient: appId or durable authorization scope
        // may change without a matching epoch increment in some owner paths.
        if (!freshGateway.isContentIdentityCurrent(identity)) {
          throw _cancelled();
        }
        if (identity.file.trackId != id) throw const OwnerProtocolException();
        result = {'identity': OwnerModelCodec.contentIdentity(identity)};
      case 'gateway.listFolders':
        OwnerModelCodec.fields(payload, const {'parentId'});
        final folders = await _gateway.listFolders(
          _directory(
            OwnerModelCodec.text(payload, 'parentId', maxLength: 4096),
          ),
        );
        _checkCollection(folders.length);
        result = {'folders': folders.map(OwnerModelCodec.folder).toList()};
      case 'gateway.listTracks':
        OwnerModelCodec.fields(payload, const {'directoryId'});
        final tracks = await _gateway.listTracksWithProgress(
          _directory(
            OwnerModelCodec.text(payload, 'directoryId', maxLength: 4096),
          ),
          isCancelled: cancelled,
          onProgress: (folders, tracks) =>
              progress({'scannedFolders': folders, 'foundTracks': tracks}),
        );
        _checkCollection(tracks.length);
        result = {'tracks': tracks.map(OwnerModelCodec.track).toList()};
      case 'gateway.enrichTrack':
        OwnerModelCodec.fields(payload, const {'track'});
        final input = OwnerModelCodec.readTrack(payload['track']);
        _gateway.registerKnownTrack(input);
        final enriched = await _gateway.enrichTrack(
          input,
          isCancelled: cancelled,
        );
        _sameIdentity(input, enriched);
        result = {'track': OwnerModelCodec.track(enriched)};
      case 'gateway.enrichTracks':
        OwnerModelCodec.fields(payload, const {'tracks'});
        final input = _tracks(payload['tracks']);
        for (final track in input) {
          _gateway.registerKnownTrack(track);
        }
        final enriched = await _gateway.enrichTracks(
          input,
          isCancelled: cancelled,
          onProgress: (completed, total) =>
              progress({'completed': completed, 'total': total}),
        );
        _sameTrackOrder(input, enriched);
        result = {'tracks': enriched.map(OwnerModelCodec.track).toList()};
      case 'gateway.resolve':
        OwnerModelCodec.fields(payload, const {
          'trackId',
          'pickCode',
          'forceRefresh',
        });
        final id = _payloadId(payload, 'trackId');
        final pickCode = payload['pickCode'] == null
            ? null
            : OwnerModelCodec.text(payload, 'pickCode', maxLength: 4096);
        final source = await _gateway.resolvePlayback(
          id,
          pickCode: pickCode,
          forceRefresh: OwnerModelCodec.boolean(payload, 'forceRefresh'),
        );
        if (source.trackId != id) throw const OwnerProtocolException();
        result = {'source': OwnerModelCodec.source(source)};
      default:
        throw const OwnerProtocolException();
    }
    check();
    return result;
  }
}

final class _ContentObservation {
  const _ContentObservation(this.uiEpoch, this.bootId, this.connectionRevision);
  final int uiEpoch;
  final String bootId;
  final int connectionRevision;
}

String _id(String value) {
  if (value.isEmpty || value.length > 4096) {
    throw const OwnerProtocolException();
  }
  return value;
}

String _payloadId(Map<String, Object?> value, String key) =>
    _id(OwnerModelCodec.text(value, key, maxLength: 4096));

String _directory(String value) {
  if (value.length > 4096) throw const OwnerProtocolException();
  final clean = value.trim();
  return clean.isEmpty ? '0' : clean;
}

void _checkCollection(int count) {
  if (count > OwnerModelCodec.maximumCollectionLength) {
    throw const OwnerProtocolException();
  }
}

List<MusicTrack> _tracks(Object? value) => List<MusicTrack>.unmodifiable(
  OwnerModelCodec.list(value).map(OwnerModelCodec.readTrack),
);

void _sameIdentity(MusicTrack original, MusicTrack result) {
  if (original.id != result.id ||
      original.sourceId != result.sourceId ||
      original.sourceType != result.sourceType) {
    throw const OwnerProtocolException();
  }
}

void _sameTrackOrder(List<MusicTrack> original, List<MusicTrack> result) {
  if (original.length != result.length) throw const OwnerProtocolException();
  for (var index = 0; index < original.length; index++) {
    _sameIdentity(original[index], result[index]);
  }
}

Open115Exception _cancelled() => const Open115Exception(
  kind: Open115ErrorKind.cancelled,
  message: '账号状态已变更或云端操作已取消',
);
