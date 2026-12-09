/// Why a queue entry was selected. Preparing an entry never consumes it.
enum SuccessorSelectionReason {
  repeatOne,
  nextUp,
  shuffleHistory,
  shuffleRemaining,
  sequence,
  repeatAll,
}

/// A pure queue decision shared by native preparation and ordinary next().
///
/// Queue revisions and native occurrence tokens belong to the coordinator.
/// This value records only the changes to commit once playback actually moves.
final class PlaybackSuccessorSelection {
  PlaybackSuccessorSelection({
    required this.index,
    required this.reason,
    this.historyCursor,
    Iterable<String> remainingAfter = const [],
    this.nextUpConsumed = 0,
  }) : remainingAfter = List.unmodifiable(remainingAfter);

  final int index;
  final SuccessorSelectionReason reason;
  final int? historyCursor;
  final List<String> remainingAfter;
  final int nextUpConsumed;

  bool get rememberShuffle => reason != SuccessorSelectionReason.shuffleHistory;
}

/// Computes the next entry without changing queue, history or random bags.
///
/// [choose] is called at most once. Owners may retain the returned decision
/// across cancelled preparation so seek/pause does not draw another shuffle.
PlaybackSuccessorSelection? selectPlaybackSuccessor({
  required List<String> queueIds,
  required int currentIndex,
  required bool repeatOne,
  required bool repeatAll,
  required bool shuffle,
  bool shuffleRepeats = true,
  required bool autoAdvance,
  required List<String> nextUp,
  required List<String> shuffleHistory,
  required int shuffleCursor,
  required List<String> shuffleRemaining,
  required int Function(int upperBound) choose,
}) {
  if (queueIds.isEmpty || currentIndex < 0 || currentIndex >= queueIds.length) {
    return null;
  }
  if (autoAdvance && repeatOne) {
    return PlaybackSuccessorSelection(
      index: currentIndex,
      reason: SuccessorSelectionReason.repeatOne,
    );
  }
  for (var cursor = 0; cursor < nextUp.length; cursor++) {
    final index = queueIds.indexOf(nextUp[cursor]);
    if (index >= 0 && index != currentIndex) {
      return PlaybackSuccessorSelection(
        index: index,
        reason: SuccessorSelectionReason.nextUp,
        nextUpConsumed: cursor + 1,
      );
    }
  }
  if (shuffle) {
    if (queueIds.length == 1) {
      return !shuffleRepeats
          ? null
          : PlaybackSuccessorSelection(
              index: 0,
              reason: SuccessorSelectionReason.shuffleRemaining,
            );
    }
    for (
      var cursor = shuffleCursor + 1;
      cursor < shuffleHistory.length;
      cursor++
    ) {
      final index = queueIds.indexOf(shuffleHistory[cursor]);
      if (index >= 0) {
        return PlaybackSuccessorSelection(
          index: index,
          reason: SuccessorSelectionReason.shuffleHistory,
          historyCursor: cursor,
        );
      }
    }
    final currentId = queueIds[currentIndex];
    final known = queueIds.toSet();
    var candidates = shuffleRemaining
        .where((id) => id != currentId && known.contains(id))
        .toSet()
        .toList();
    if (candidates.isEmpty) {
      if (!shuffleRepeats) return null;
      candidates = known.where((id) => id != currentId).toList();
    }
    if (candidates.isEmpty) {
      return PlaybackSuccessorSelection(
        index: currentIndex,
        reason: SuccessorSelectionReason.shuffleRemaining,
      );
    }
    final picked = choose(candidates.length);
    if (picked < 0 || picked >= candidates.length) {
      throw RangeError.index(picked, candidates, 'choose');
    }
    final selected = candidates.removeAt(picked);
    return PlaybackSuccessorSelection(
      index: queueIds.indexOf(selected),
      reason: SuccessorSelectionReason.shuffleRemaining,
      remainingAfter: candidates,
    );
  }
  if (currentIndex + 1 < queueIds.length) {
    return PlaybackSuccessorSelection(
      index: currentIndex + 1,
      reason: SuccessorSelectionReason.sequence,
    );
  }
  return repeatAll
      ? PlaybackSuccessorSelection(
          index: 0,
          reason: SuccessorSelectionReason.repeatAll,
        )
      : null;
}
