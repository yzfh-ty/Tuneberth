import 'dart:async';
import 'dart:math' as math;

import 'package:media_kit/media_kit.dart';

import '../domain/equalizer_settings.dart';

/// Owns a native planar adapter and its labelled equalizer graph, leaving other
/// libmpv audio filters untouched.
///
/// media_kit's command Future does not propagate libmpv's command error code.
/// Read back the full filter option after each mutation before reporting that a
/// curve was applied; restore the last verified curve if a mutation is rejected.
final class MpvEqualizerBackend
    implements AudioEqualizerBackend, AudioEqualizerHealth {
  MpvEqualizerBackend({
    required this.command,
    required this.readFilters,
    required this.applyPreampDb,
    this.readPreampDb,
  });

  factory MpvEqualizerBackend.fromPlayer(
    Player player, {
    required Future<void> Function(double) applyPreampDb,
    Future<double> Function()? readPreampDb,
  }) {
    final native = player.platform;
    if (native is! NativePlayer) {
      throw UnsupportedError('Equalizer requires a native audio player');
    }
    return MpvEqualizerBackend(
      command: native.command,
      readFilters: () => native.getProperty('af'),
      applyPreampDb: applyPreampDb,
      readPreampDb: readPreampDb,
    );
  }

  static const filterLabel = 'tuneberth-eq';
  static const formatFilterLabel = 'tuneberth-eq-format';
  static const _formatFilter = '@$formatFilterLabel:format=format=floatp';
  static const _prefix = '@$filterLabel:lavfi=graph=';
  final Future<void> Function(List<String>) command;
  final Future<String> Function() readFilters;
  final Future<void> Function(double) applyPreampDb;

  /// Reads the gain owner's confirmed EQ contribution, rather than deriving it
  /// from user volume or a crossfade envelope. Needed before first mutation.
  final Future<double> Function()? readPreampDb;
  String? _lastGraph;
  double _lastPreampDb = 0;
  bool _preampConfirmed = false;
  Future<void> _tail = Future.value();
  Future<void>? _closing;
  bool _accepting = true;
  final _failures = StreamController<void>.broadcast(sync: true);
  bool _closed = false;

  @override
  Stream<void> get failures => _failures.stream;

  /// A configured lavfi graph can still fail when the decoder supplies frames.
  /// Its presence in the `af` option is not evidence that it processed audio.
  void reportProcessingFailure() {
    if (!_closed) _failures.add(null);
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _accepting = false;
    await _tail;
    _closed = true;
    await _failures.close();
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    if (!_accepting) {
      return Future.error(StateError('Equalizer backend is closed'));
    }
    final operation = _tail.then((_) => action());
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }

  /// Captures only this backend's labelled filters and confirmed gain owner.
  /// Unrelated filters remain owned by their original processors.
  Future<MpvEqualizerSnapshot> captureNativeState() => _enqueue(() async {
    final filters = await readFilters();
    final graph = _ownGraph(filters);
    final adapter = _hasFormatAdapter(filters);
    if ((_hasFilter(filters, filterLabel) && graph == null) ||
        (_hasFilter(filters, formatFilterLabel) && !adapter) ||
        (graph != null && !adapter)) {
      throw StateError('Native equalizer state could not be captured');
    }
    final read = readPreampDb;
    if (read == null && !_preampConfirmed) {
      throw StateError('Equalizer preamp has not been confirmed');
    }
    final preampDb = read == null ? _lastPreampDb : await read();
    if (!preampDb.isFinite || preampDb > 0) {
      throw StateError('Native equalizer preamp could not be captured');
    }
    _lastGraph = graph;
    _lastPreampDb = preampDb;
    _preampConfirmed = true;
    return MpvEqualizerSnapshot._(graph, adapter, preampDb);
  });

  /// Restores a captured canonical native state, including adapter-only state.
  /// The snapshot cannot be constructed from UI defaults or raw option text.
  Future<void> restoreNativeState(MpvEqualizerSnapshot snapshot) => _enqueue(
    () async {
      try {
        await applyPreampDb(math.min(snapshot.preampDb, _lastPreampDb));
        await _write(snapshot._graph);
        if (snapshot._graph == null && snapshot._hasFormatAdapter) {
          await command(['af', 'add', _formatFilter]);
        }
        final filters = await readFilters();
        if (_ownGraph(filters) != snapshot._graph ||
            _hasFormatAdapter(filters) != snapshot._hasFormatAdapter ||
            (_hasFilter(filters, filterLabel) && snapshot._graph == null)) {
          throw StateError('Equalizer snapshot restoration was not confirmed');
        }
        await applyPreampDb(snapshot.preampDb);
        final read = readPreampDb;
        if (read != null) {
          final actual = await read();
          if (!actual.isFinite || (actual - snapshot.preampDb).abs() > 0.0001) {
            throw StateError('Equalizer preamp restoration was not confirmed');
          }
        }
        _lastGraph = snapshot._graph;
        _lastPreampDb = snapshot.preampDb;
        _preampConfirmed = true;
      } catch (_) {
        _preampConfirmed = false;
        reportProcessingFailure();
        throw const EqualizerStateUnknownException();
      }
    },
  );

  @override
  Future<void> apply(EqualizerSettings settings) =>
      _enqueue(() => _apply(settings));

  Future<void> _apply(EqualizerSettings settings) async {
    if (_closed) throw StateError('Equalizer backend is closed');
    final graph = settings.enabled ? buildFilterGraph(settings) : null;
    final preampDb = settings.enabled ? settings.effectivePreampDb : 0.0;
    try {
      // Lower volume before introducing boosts. Restore it only after cuts or
      // filter removal, avoiding a transient full-volume boosted signal.
      await applyPreampDb(math.min(preampDb, _lastPreampDb));
      await _write(graph);
      await applyPreampDb(preampDb);
      _lastGraph = graph;
      _lastPreampDb = preampDb;
      _preampConfirmed = true;
    } catch (error, stack) {
      // Rejected filters must not silently replace the last audible curve.
      try {
        await applyPreampDb(math.min(preampDb, _lastPreampDb));
        await _write(_lastGraph);
        await applyPreampDb(_lastPreampDb);
      } catch (_) {
        _preampConfirmed = false;
        reportProcessingFailure();
        throw const EqualizerStateUnknownException();
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<void> _write(String? graph) async {
    if (graph == null) {
      await _removeFilter(filterLabel);
      await _removeFilter(formatFilterLabel);
      return;
    }
    var filters = await readFilters();
    if (!_hasFormatAdapter(filters)) {
      // FFmpeg's equalizer requires planar samples. Minimal media_kit builds
      // omit libavfilter's aresample, so let mpv convert outside the graph.
      // Remove a surviving graph before rebuilding a missing/wrong adapter so
      // the adapter is always placed before the graph in the native chain.
      await _removeFilter(filterLabel);
      await _removeFilter(formatFilterLabel);
      await command(['af', 'add', _formatFilter]);
      filters = await readFilters();
      if (!_hasFormatAdapter(filters)) {
        throw StateError('Equalizer format adapter was not confirmed');
      }
    }
    // Adding a filter with an existing label replaces that labelled filter.
    await command(['af', 'add', '@$filterLabel:lavfi=[$graph]']);
    filters = await readFilters();
    if (_ownGraph(filters) != graph || !_hasFormatAdapter(filters)) {
      throw StateError('Equalizer filter application was not confirmed');
    }
  }

  Future<void> _removeFilter(String label) async {
    if (_hasFilter(await readFilters(), label)) {
      await command(['af', 'remove', '@$label']);
    }
    if (_hasFilter(await readFilters(), label)) {
      throw StateError('Equalizer filter removal was not confirmed');
    }
  }

  static bool _hasFilter(String filters, String label) =>
      RegExp('(^|,)@${RegExp.escape(label)}:').hasMatch(filters);

  static bool _hasFormatAdapter(String filters) =>
      RegExp('(^|,)${RegExp.escape(_formatFilter)}(?=,|\$)').hasMatch(filters);

  static String? _ownGraph(String filters) {
    final match = RegExp('(^|,)${RegExp.escape(_prefix)}').firstMatch(filters);
    if (match == null) return null;
    final value = filters.substring(match.end);
    // mpv's option printer length-quotes graph values containing delimiters.
    // This graph only contains ASCII, so byte length equals String.length.
    final lengthMatch = RegExp(r'^%(\d+)%').firstMatch(value);
    if (lengthMatch == null) return value.split(',').first;
    final length = int.tryParse(lengthMatch.group(1)!);
    final start = lengthMatch.end;
    if (length == null || length > value.length - start) return null;
    return value.substring(start, start + length);
  }

  /// Use explicit planar-float processing, with conversion handled by mpv's
  /// native `format` adapter. Its minimal FFmpeg graph needs only `equalizer`;
  /// apply attenuation through the player's existing volume control.
  static String? buildFilterGraph(EqualizerSettings settings) {
    final filters = [
      for (var i = 0; i < settings.gains.length; i++)
        if (settings.gains[i] != 0)
          'equalizer=f=${EqualizerSettings.frequenciesHz[i]}:t=o:w=1:'
              'g=${settings.gains[i].toStringAsFixed(3)}:r=f32',
    ];
    return filters.isEmpty ? null : filters.join(',');
  }
}

/// Typed rollback state obtained from [MpvEqualizerBackend.captureNativeState].
/// The private constructor prevents substituting a guessed application curve.
final class MpvEqualizerSnapshot {
  const MpvEqualizerSnapshot._(
    this._graph,
    this._hasFormatAdapter,
    this.preampDb,
  );

  final String? _graph;
  final bool _hasFormatAdapter;
  final double preampDb;
}
