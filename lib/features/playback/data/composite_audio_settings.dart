import 'dart:async';

import '../domain/equalizer_settings.dart';
import '../domain/replay_gain_settings.dart';
import 'mpv_equalizer_backend.dart';
import 'mpv_replay_gain_backend.dart';

enum CompositeAudioSettingsArea { equalizer, replayGain }

final class CompositeAudioSettingsFailure {
  const CompositeAudioSettingsFailure({required this.area, this.participantId});

  final CompositeAudioSettingsArea area;
  final Object? participantId;
}

/// A deck's native controls. The callbacks must address the raw deck and must
/// not re-enter the composite settings queue. [confirmSilent] must confirm both
/// paused playback and zero transition gain before a new deck is admitted.
final class CompositeAudioSettingsParticipant {
  const CompositeAudioSettingsParticipant({
    required this.id,
    required this.equalizer,
    required this.replayGain,
    required this.confirmSilent,
    required this.pause,
  });

  final Object id;
  final MpvEqualizerBackend equalizer;
  final MpvReplayGainBackend replayGain;
  final Future<void> Function() confirmSilent;
  final Future<void> Function() pause;
}

/// A single settings owner for the two possible output decks. Each mutation
/// captures native state on every participant before touching the first one.
/// Native snapshots are never replaced by remembered UI defaults.
final class CompositeAudioSettings {
  CompositeAudioSettings() {
    equalizerBackend = _CompositeEqualizer(this);
    replayGainBackend = _CompositeReplayGain(this);
  }

  late final AudioEqualizerBackend equalizerBackend;
  late final AudioReplayGainBackend replayGainBackend;
  final _entries = Map<Object, _ParticipantEntry>.identity();
  final _failures = StreamController<CompositeAudioSettingsFailure>.broadcast(
    sync: true,
  );
  final _equalizerFailures = StreamController<void>.broadcast(sync: true);
  Future<void> _tail = Future.value();
  Future<void> _pendingSafety = Future.value();
  Future<void>? _closing;
  CompositeAudioSettingsParticipant? _registering;
  EqualizerSettings? _equalizer;
  ReplayGainSettings? _replayGain;
  bool _equalizerUnknown = false;
  bool _replayGainUnknown = false;
  int _equalizerEpoch = 0;
  int _replayGainEpoch = 0;
  int _generation = 0;
  bool _accepting = true;
  bool _closed = false;

  Stream<CompositeAudioSettingsFailure> get failures => _failures.stream;
  bool get stateUnknown => _equalizerUnknown || _replayGainUnknown;
  int get generation => _generation;
  int get participantCount => _entries.length;
  EqualizerSettings? get equalizerSettings => _equalizer;
  ReplayGainSettings? get replayGainSettings => _replayGain;

  Future<T> _enqueue<T>(Future<T> Function() action) {
    if (!_accepting) {
      return Future.error(StateError('Composite audio settings are closed'));
    }
    final operation = _tail.then((_) => action());
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }

  /// Admits a silent deck only after both settings have reached the confirmed
  /// generation. A failed registration leaves ownership with its caller.
  Future<void> register(
    CompositeAudioSettingsParticipant participant,
  ) => _enqueue(() async {
    if (_entries.containsKey(participant.id)) {
      throw StateError('Audio settings participant is already registered');
    }
    if (_entries.length >= 2) {
      throw StateError('Only two crossfade decks may be registered');
    }
    _registering = participant;
    final subscription = participant.equalizer.failures.listen(
      (_) => _onEqualizerFailure(participant),
      onError: (Object _, StackTrace _) => _onEqualizerFailure(participant),
    );
    MpvEqualizerSnapshot? equalizerSnapshot;
    MpvReplayGainSnapshot? replayGainSnapshot;
    var touchedEqualizer = false;
    var touchedReplayGain = false;
    final equalizerEpoch = _equalizerEpoch;
    final replayGainEpoch = _replayGainEpoch;
    try {
      await participant.confirmSilent();
      equalizerSnapshot = await participant.equalizer.captureNativeState();
      replayGainSnapshot = await participant.replayGain.captureNativeState();
      final equalizer = _equalizer;
      final replayGain = _replayGain;
      if (equalizer != null) {
        touchedEqualizer = true;
        await participant.equalizer.apply(equalizer);
      }
      if (replayGain != null) {
        touchedReplayGain = true;
        await participant.replayGain.apply(replayGain);
      }
      if (_equalizerEpoch != equalizerEpoch ||
          _replayGainEpoch != replayGainEpoch ||
          stateUnknown) {
        throw StateError('Audio settings health changed during admission');
      }
      _entries[participant.id] = _ParticipantEntry(participant, subscription);
    } catch (error, stack) {
      var rollbackFailed = false;
      if (touchedReplayGain && replayGainSnapshot != null) {
        try {
          await participant.replayGain.restoreNativeState(replayGainSnapshot);
        } catch (_) {
          rollbackFailed = true;
          _markUnknown(CompositeAudioSettingsArea.replayGain, participant.id);
        }
      }
      if (touchedEqualizer && equalizerSnapshot != null) {
        try {
          await participant.equalizer.restoreNativeState(equalizerSnapshot);
        } catch (_) {
          rollbackFailed = true;
          _markUnknown(CompositeAudioSettingsArea.equalizer, participant.id);
        }
      }
      try {
        await participant.pause();
      } catch (_) {
        rollbackFailed = true;
      }
      await subscription.cancel();
      if (rollbackFailed) {
        throw StateError('Failed audio deck admission could not be recovered');
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      _registering = null;
    }
  });

  /// Call only after the owning player has successfully disposed. Removing a
  /// logical playlist item or receiving a stop Future is not that boundary.
  Future<void> unregister(Object id) => _enqueue(() async {
    final entry = _entries.remove(id);
    await entry?.health.cancel();
  });

  Future<void> applyEqualizer(EqualizerSettings target) => _enqueue(() async {
    final epoch = _equalizerEpoch;
    await _transaction<MpvEqualizerSnapshot>(
      area: CompositeAudioSettingsArea.equalizer,
      allowUncapturedRecovery: !target.enabled,
      capture: (p) => p.equalizer.captureNativeState(),
      apply: (p) => p.equalizer.apply(target),
      restore: (p, snapshot) => p.equalizer.restoreNativeState(snapshot),
    );
    if (epoch != _equalizerEpoch) {
      throw const EqualizerStateUnknownException();
    }
    _equalizer = target;
    _equalizerUnknown = false;
    _generation++;
  });

  Future<void> applyReplayGain(ReplayGainSettings target) => _enqueue(() async {
    final epoch = _replayGainEpoch;
    await _transaction<MpvReplayGainSnapshot>(
      area: CompositeAudioSettingsArea.replayGain,
      allowUncapturedRecovery: target.mode == ReplayGainMode.off,
      capture: (p) => p.replayGain.captureNativeState(),
      apply: (p) => p.replayGain.apply(target),
      restore: (p, snapshot) => p.replayGain.restoreNativeState(snapshot),
    );
    if (epoch != _replayGainEpoch) {
      throw const ReplayGainStateUnknownException();
    }
    _replayGain = target;
    _replayGainUnknown = false;
    _generation++;
  });

  Future<void> _transaction<T>({
    required CompositeAudioSettingsArea area,
    required bool allowUncapturedRecovery,
    required Future<T> Function(CompositeAudioSettingsParticipant) capture,
    required Future<void> Function(CompositeAudioSettingsParticipant) apply,
    required Future<void> Function(CompositeAudioSettingsParticipant, T)
    restore,
  }) async {
    final participants = _entries.values.map((e) => e.participant).toList();
    if (participants.isEmpty) {
      throw StateError('No native audio settings participants are registered');
    }
    final snapshots = <T?>[];
    for (final participant in participants) {
      try {
        snapshots.add(await capture(participant));
      } catch (_) {
        if (!allowUncapturedRecovery) {
          _markUnknown(area, participant.id);
          await _pendingSafety;
          _throwUnknown(area);
        }
        snapshots.add(null);
      }
    }
    var touched = 0;
    try {
      for (final participant in participants) {
        // A failed setter may have mutated before reporting failure.
        touched++;
        await apply(participant);
      }
    } catch (error, stack) {
      var rollbackFailed = false;
      for (var i = touched - 1; i >= 0; i--) {
        final snapshot = snapshots[i];
        if (snapshot == null) {
          rollbackFailed = true;
          continue;
        }
        try {
          await restore(participants[i], snapshot);
        } catch (_) {
          rollbackFailed = true;
        }
      }
      if (rollbackFailed) {
        _markUnknown(area);
        await _pendingSafety;
        _throwUnknown(area);
      }
      if (error is EqualizerStateUnknownException ||
          error is ReplayGainStateUnknownException) {
        // An individual backend may have failed its own cached rollback. The
        // composite's earlier native snapshot can still recover it exactly.
        // A separate health event remains latched through its epoch counter.
        throw StateError('Audio update failed; native snapshots were restored');
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Holds the shared settings barrier across a raw play/start operation. The
  /// action must not call an apply/register/gate method on this same object.
  Future<void> runWhenConfirmed(Future<void> Function() action) => _enqueue(
    () async {
      await _pendingSafety;
      if (_entries.isEmpty ||
          _equalizer == null ||
          _replayGain == null ||
          stateUnknown) {
        throw StateError('Composite audio settings have not been confirmed');
      }
      final equalizerEpoch = _equalizerEpoch;
      final replayGainEpoch = _replayGainEpoch;
      await action();
      if (stateUnknown ||
          equalizerEpoch != _equalizerEpoch ||
          replayGainEpoch != _replayGainEpoch) {
        _scheduleSafetyPause();
        await _pendingSafety;
        throw StateError('Audio settings health changed while starting audio');
      }
    },
  );

  Never _throwUnknown(CompositeAudioSettingsArea area) {
    if (area == CompositeAudioSettingsArea.equalizer) {
      throw const EqualizerStateUnknownException();
    }
    throw const ReplayGainStateUnknownException();
  }

  void _onEqualizerFailure(CompositeAudioSettingsParticipant participant) {
    if (!_closed) {
      _markUnknown(CompositeAudioSettingsArea.equalizer, participant.id);
    }
  }

  void _markUnknown(CompositeAudioSettingsArea area, [Object? participantId]) {
    if (_closed) return;
    if (area == CompositeAudioSettingsArea.equalizer) {
      _equalizerUnknown = true;
      _equalizerEpoch++;
      _equalizerFailures.add(null);
    } else {
      _replayGainUnknown = true;
      _replayGainEpoch++;
    }
    _failures.add(
      CompositeAudioSettingsFailure(area: area, participantId: participantId),
    );
    _scheduleSafetyPause();
  }

  void _scheduleSafetyPause() {
    final participants = [
      for (final entry in _entries.values) entry.participant,
      ?_registering,
    ];
    _pendingSafety = _pendingSafety.then((_) async {
      for (final participant in participants) {
        try {
          await participant.pause();
        } catch (_) {
          // Unknown remains latched; one failed device must not prevent the
          // other output deck from receiving its safety pause.
        }
      }
    });
  }

  /// Drains accepted settings work and safety pauses without destroying decks.
  /// The engine remains responsible for disposing each native player.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _accepting = false;
    await _tail;
    await _pendingSafety;
    for (final entry in _entries.values) {
      await entry.health.cancel();
    }
    await _pendingSafety;
    _entries.clear();
    _closed = true;
    await _equalizerFailures.close();
    await _failures.close();
  }
}

final class _ParticipantEntry {
  const _ParticipantEntry(this.participant, this.health);

  final CompositeAudioSettingsParticipant participant;
  final StreamSubscription<void> health;
}

final class _CompositeEqualizer
    implements AudioEqualizerBackend, AudioEqualizerHealth {
  const _CompositeEqualizer(this.owner);

  final CompositeAudioSettings owner;

  @override
  Future<void> apply(EqualizerSettings settings) =>
      owner.applyEqualizer(settings);

  @override
  Stream<void> get failures => owner._equalizerFailures.stream;
}

final class _CompositeReplayGain implements AudioReplayGainBackend {
  const _CompositeReplayGain(this.owner);

  final CompositeAudioSettings owner;

  @override
  Future<void> apply(ReplayGainSettings settings) =>
      owner.applyReplayGain(settings);
}
