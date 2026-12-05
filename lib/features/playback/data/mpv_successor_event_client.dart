import 'dart:async';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:media_kit/media_kit.dart';
// Only library discovery is reused. The ABI declarations below are ours and
// are deliberately limited to the stable libmpv client API.
// ignore: implementation_imports
import 'package:media_kit/src/player/native/core/native_library.dart';

enum NativePlaybackEventKind {
  started,
  loadGate,
  loaded,
  property,
  ended,
  failure,
}

final class NativePlaybackEvent {
  const NativePlaybackEvent(
    this.kind, {
    this.entryId,
    this.property,
    this.value,
    this.reason,
    this.errorCode,
    this.hookId,
  });
  final NativePlaybackEventKind kind;
  final int? entryId;
  final String? property;
  final Object? value;
  final int? reason;
  final int? errorCode;
  final int? hookId;
}

/// A separate native event queue; it never consumes media_kit's events.
abstract interface class NativeSuccessorEventClient {
  Stream<NativePlaybackEvent> get events;
  int? get playingEntryId;
  List<int> readPlaylistEntryIds();
  void drain();
  void setPaused(bool paused);
  void continueLoad(int hookId, {required bool allowed});
  Future<void> close();
}

/// Setting this option must include a native readback before borrowed file
/// descriptors enter the playlist. Prefetch bypasses the on_load hook.
abstract interface class NativePrefetchControl {
  void setPrefetchEnabled(bool enabled);
}

/// Stable C ABI from mpv/client.h (event IDs 6/7/8, property 22).
///
/// Each START_FILE carries mpv's unique playlist_entry_id. A fresh observation
/// userdata namespace is installed only after that entry's FILE_LOADED. Old
/// observation replies retain their old entry identity and are discarded by
/// the engine. Every published value is additionally checked against a native
/// playing-entry snapshot; high-level optimistic playlist edits are irrelevant.
final class MpvSuccessorEventClient
    implements NativeSuccessorEventClient, NativePrefetchControl {
  MpvSuccessorEventClient._(this._api, this._client) {
    for (var id = 1; id <= 25; id++) {
      _api.requestEvent(
        _client,
        id,
        const {1, 6, 7, 8, 22, 24, 25}.contains(id) ? 1 : 0,
      );
    }
    final hook = 'on_load'.toNativeUtf8();
    try {
      if (_api.hookAdd(_client, 1, hook.cast(), -100) < 0) {
        throw StateError('Native load admission hook unavailable');
      }
    } finally {
      calloc.free(hook);
    }
    _timer = Timer.periodic(const Duration(milliseconds: 8), (_) => drain());
  }

  static Future<MpvSuccessorEventClient> attach(NativePlayer player) async {
    final api = _MpvApi(DynamicLibrary.open(NativeLibrary.path));
    final version = api.version();
    final major = version >> 16;
    final minor = version & 0xffff;
    if (major < 1 || (major == 1 && minor < 108)) {
      throw UnsupportedError(
        'Native playlist entry identities are unavailable',
      );
    }
    final name = 'tuneberth-successor'.toNativeUtf8();
    Pointer<Void> client;
    try {
      client = api.createClient(
        Pointer.fromAddress(await player.handle),
        name.cast(),
      );
    } finally {
      calloc.free(name);
    }
    if (client == nullptr) throw StateError('Native event client unavailable');
    MpvSuccessorEventClient result;
    try {
      result = MpvSuccessorEventClient._(api, client);
    } catch (_) {
      api.destroy(client);
      rethrow;
    }
    try {
      result._setVerified('gapless-audio', 'yes');
      result._setVerified('prefetch-playlist', 'yes');
      return result;
    } catch (_) {
      await result.close();
      rethrow;
    }
  }

  final _MpvApi _api;
  final Pointer<Void> _client;
  final _events = StreamController<NativePlaybackEvent>.broadcast(sync: true);
  final _replies = <int, ({int entryId, String property})>{};
  Timer? _timer;
  int _replyGeneration = 0;
  int? _loadingEntry;
  bool _closed = false;
  bool _draining = false;
  Future<void>? _closeFuture;

  @override
  Stream<NativePlaybackEvent> get events => _events.stream;

  int? _integer(String property) {
    if (_closed) return null;
    final name = property.toNativeUtf8();
    final value = calloc<Int64>();
    try {
      if (_api.getProperty(_client, name.cast(), 4, value.cast()) < 0) {
        return null;
      }
      return value.value;
    } finally {
      calloc.free(value);
      calloc.free(name);
    }
  }

  @override
  int? get playingEntryId {
    if (_closed) return null;
    // With at most two slots, native automatic advance is monotonic. Dart
    // cleanup cannot reindex the list during these synchronous C calls.
    final before = _integer('playlist-playing-pos');
    if (before == null || before < 0) return null;
    final id = _integer('playlist/$before/id');
    final after = _integer('playlist-playing-pos');
    return before == after ? id : null;
  }

  @override
  List<int> readPlaylistEntryIds() {
    if (_closed) throw StateError('Native event client closed');
    final count = _integer('playlist-count');
    if (count == null || count < 0 || count > 3) {
      throw StateError('Unexpected native playlist shape');
    }
    return [
      for (var index = 0; index < count; index++)
        _integer('playlist/$index/id') ??
            (throw StateError('Missing native entry identity')),
    ];
  }

  String _string(String property) {
    if (_closed) throw StateError('Native event client closed');
    final name = property.toNativeUtf8();
    try {
      final value = _api.getString(_client, name.cast());
      if (value == nullptr) throw StateError('Native property unavailable');
      try {
        return value.cast<Utf8>().toDartString();
      } finally {
        _api.free(value.cast());
      }
    } finally {
      calloc.free(name);
    }
  }

  void _setVerified(String property, String value) {
    if (_closed) throw StateError('Native event client closed');
    final name = property.toNativeUtf8();
    final data = value.toNativeUtf8();
    try {
      if (_api.setString(_client, name.cast(), data.cast()) < 0 ||
          _string(property) != value) {
        throw StateError('Native continuous-play option unconfirmed');
      }
    } finally {
      calloc.free(data);
      calloc.free(name);
    }
  }

  @override
  void setPaused(bool paused) => _setVerified('pause', paused ? 'yes' : 'no');

  @override
  void setPrefetchEnabled(bool enabled) =>
      _setVerified('prefetch-playlist', enabled ? 'yes' : 'no');

  @override
  void continueLoad(int hookId, {required bool allowed}) {
    // Destroying our handle has already released its outstanding hooks.
    if (_closed) return;
    try {
      if (!allowed) {
        // Still attempt stop if pause's acknowledgement could not be read.
        try {
          setPaused(true);
        } finally {
          final stop = 'stop'.toNativeUtf8();
          final arguments = calloc<Pointer<Int8>>(2);
          arguments[0] = stop.cast();
          try {
            if (_api.command(_client, arguments) < 0) {
              throw StateError('Rejected native load could not be stopped');
            }
          } finally {
            calloc.free(arguments);
            calloc.free(stop);
          }
        }
      }
    } finally {
      // Leaving a hook registered after its consumer fails blocks every later
      // load, including the ordinary media_kit fallback. Always release it.
      if (!_closed && _api.hookContinue(_client, hookId) < 0) {
        _closeNativeHandle();
        throw StateError('Native load hook could not be released');
      }
    }
  }

  void _clearObservations() {
    for (final reply in _replies.keys) {
      _api.unobserve(_client, reply);
    }
    _replies.clear();
  }

  void _observeLoaded(int entryId) {
    _clearObservations();
    final generation = ++_replyGeneration;
    const properties = <(String, int)>[
      ('time-pos', 5),
      ('duration', 5),
      ('pause', 3),
      ('paused-for-cache', 3),
      ('eof-reached', 3),
    ];
    for (var index = 0; index < properties.length; index++) {
      final (property, format) = properties[index];
      final reply = generation * 16 + index;
      final name = property.toNativeUtf8();
      try {
        if (_api.observe(_client, reply, name.cast(), format) < 0) {
          throw StateError('Native timeline observation unavailable');
        }
        _replies[reply] = (entryId: entryId, property: property);
      } finally {
        calloc.free(name);
      }
    }
  }

  @override
  void drain() {
    if (_closed || _draining) return;
    _draining = true;
    try {
      for (var count = 0; count < 512; count++) {
        // A synchronous listener can close this client while handling an event.
        if (_closed) return;
        final event = _api.waitEvent(_client, 0).ref;
        switch (event.id) {
          case 0:
            return;
          case 6:
            final id = event.data.cast<_MpvStartFile>().ref.entryId;
            _loadingEntry = id;
            _clearObservations();
            _events.add(
              NativePlaybackEvent(NativePlaybackEventKind.started, entryId: id),
            );
          case 8:
            final id = _loadingEntry;
            if (id == null) continue;
            _observeLoaded(id);
            _events.add(
              NativePlaybackEvent(NativePlaybackEventKind.loaded, entryId: id),
            );
          case 7:
            final end = event.data.cast<_MpvEndFile>().ref;
            _events.add(
              NativePlaybackEvent(
                NativePlaybackEventKind.ended,
                entryId: end.entryId,
                reason: end.reason,
                errorCode: end.error,
              ),
            );
          case 22:
            final reply = _replies[event.reply];
            if (reply == null) continue;
            final property = event.data.cast<_MpvProperty>().ref;
            if (property.data == nullptr) continue;
            Object value;
            if (property.format == 3) {
              value = property.data.cast<Int32>().value != 0;
            } else if (property.format == 5) {
              value = property.data.cast<Double>().value;
            } else {
              continue;
            }
            _events.add(
              NativePlaybackEvent(
                NativePlaybackEventKind.property,
                entryId: reply.entryId,
                property: reply.property,
                value: value,
              ),
            );
          case 25:
            final hook = event.data.cast<_MpvHook>().ref;
            _events.add(
              NativePlaybackEvent(
                NativePlaybackEventKind.loadGate,
                entryId: _loadingEntry,
                hookId: hook.id,
              ),
            );
          case 1:
          case 24:
            throw StateError('Native playback event stream was interrupted');
        }
      }
      throw StateError('Native playback event queue exceeded its bound');
    } catch (_) {
      try {
        setPaused(true);
      } catch (_) {}
      // mpv_destroy removes this client's hooks and releases any pending one.
      // Merely cancelling the timer would strand on_load in the shared core.
      _closeNativeHandle();
      _events.add(const NativePlaybackEvent(NativePlaybackEventKind.failure));
      unawaited(_closeEventStream());
    } finally {
      _draining = false;
    }
  }

  void _closeNativeHandle() {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    _timer = null;
    try {
      _clearObservations();
    } finally {
      // This destroys only our client handle, never the owning player's core.
      _api.destroy(_client);
    }
  }

  Future<void> _closeEventStream() => _closeFuture ??= Future<void>.microtask(
    // A listener may request close from inside a synchronous controller event.
    // Defer stream closure until that event has finished being dispatched.
    () async => _events.close(),
  );

  @override
  Future<void> close() {
    _closeNativeHandle();
    return _closeEventStream();
  }
}

final class _MpvEvent extends Struct {
  @Int32()
  external int id;
  @Int32()
  external int error;
  @Uint64()
  external int reply;
  external Pointer<Void> data;
}

final class _MpvStartFile extends Struct {
  @Int64()
  external int entryId;
}

final class _MpvEndFile extends Struct {
  @Int32()
  external int reason;
  @Int32()
  external int error;
  @Int64()
  external int entryId;
}

final class _MpvProperty extends Struct {
  external Pointer<Int8> name;
  @Int32()
  external int format;
  external Pointer<Void> data;
}

final class _MpvHook extends Struct {
  external Pointer<Int8> name;
  @Uint64()
  external int id;
}

final class _MpvApi {
  _MpvApi(DynamicLibrary library)
    : version = library.lookupFunction<UnsignedLong Function(), int Function()>(
        'mpv_client_api_version',
      ),
      createClient = library
          .lookupFunction<
            Pointer<Void> Function(Pointer<Void>, Pointer<Int8>),
            Pointer<Void> Function(Pointer<Void>, Pointer<Int8>)
          >('mpv_create_client'),
      destroy = library
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('mpv_destroy'),
      requestEvent = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32, Int32),
            int Function(Pointer<Void>, int, int)
          >('mpv_request_event'),
      getProperty = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Int8>, Int32, Pointer<Void>),
            int Function(Pointer<Void>, Pointer<Int8>, int, Pointer<Void>)
          >('mpv_get_property'),
      getString = library
          .lookupFunction<
            Pointer<Int8> Function(Pointer<Void>, Pointer<Int8>),
            Pointer<Int8> Function(Pointer<Void>, Pointer<Int8>)
          >('mpv_get_property_string'),
      setString = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Int8>, Pointer<Int8>),
            int Function(Pointer<Void>, Pointer<Int8>, Pointer<Int8>)
          >('mpv_set_property_string'),
      observe = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Uint64, Pointer<Int8>, Int32),
            int Function(Pointer<Void>, int, Pointer<Int8>, int)
          >('mpv_observe_property'),
      unobserve = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Uint64),
            int Function(Pointer<Void>, int)
          >('mpv_unobserve_property'),
      waitEvent = library
          .lookupFunction<
            Pointer<_MpvEvent> Function(Pointer<Void>, Double),
            Pointer<_MpvEvent> Function(Pointer<Void>, double)
          >('mpv_wait_event'),
      hookAdd = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Uint64, Pointer<Int8>, Int32),
            int Function(Pointer<Void>, int, Pointer<Int8>, int)
          >('mpv_hook_add'),
      hookContinue = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Uint64),
            int Function(Pointer<Void>, int)
          >('mpv_hook_continue'),
      command = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Pointer<Int8>>),
            int Function(Pointer<Void>, Pointer<Pointer<Int8>>)
          >('mpv_command'),
      free = library
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('mpv_free');

  final int Function() version;
  final Pointer<Void> Function(Pointer<Void>, Pointer<Int8>) createClient;
  final void Function(Pointer<Void>) destroy;
  final int Function(Pointer<Void>, int, int) requestEvent;
  final int Function(Pointer<Void>, Pointer<Int8>, int, Pointer<Void>)
  getProperty;
  final Pointer<Int8> Function(Pointer<Void>, Pointer<Int8>) getString;
  final int Function(Pointer<Void>, Pointer<Int8>, Pointer<Int8>) setString;
  final int Function(Pointer<Void>, int, Pointer<Int8>, int) observe;
  final int Function(Pointer<Void>, int) unobserve;
  final Pointer<_MpvEvent> Function(Pointer<Void>, double) waitEvent;
  final int Function(Pointer<Void>, int, Pointer<Int8>, int) hookAdd;
  final int Function(Pointer<Void>, int) hookContinue;
  final int Function(Pointer<Void>, Pointer<Pointer<Int8>>) command;
  final void Function(Pointer<Void>) free;
}
