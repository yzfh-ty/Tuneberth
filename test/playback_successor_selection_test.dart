import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/domain/playback_successor_selection.dart';

void main() {
  PlaybackSuccessorSelection? select({
    List<String> queue = const ['a', 'b', 'c'],
    int current = 0,
    bool repeatOne = false,
    bool repeatAll = false,
    bool shuffle = false,
    bool auto = true,
    List<String> nextUp = const [],
    List<String> history = const ['a'],
    int cursor = 0,
    List<String> remaining = const ['b', 'c'],
    int Function(int)? choose,
  }) => selectPlaybackSuccessor(
    queueIds: queue,
    currentIndex: current,
    repeatOne: repeatOne,
    repeatAll: repeatAll,
    shuffle: shuffle,
    autoAdvance: auto,
    nextUp: nextUp,
    shuffleHistory: history,
    shuffleCursor: cursor,
    shuffleRemaining: remaining,
    choose: choose ?? (_) => 0,
  );

  test('sequential ending has no successor, repeat all wraps', () {
    expect(select()!.index, 1);
    expect(select(current: 2), isNull);
    expect(select(current: 2, repeatAll: true)!.index, 0);
    expect(select(queue: [], current: -1), isNull);
    expect(select(current: 9), isNull);
  });

  test('repeat one only intercepts automatic advance', () {
    final automatic = select(repeatOne: true, nextUp: ['c'])!;
    expect(automatic.index, 0);
    expect(automatic.reason, SuccessorSelectionReason.repeatOne);
    expect(select(repeatOne: true, auto: false, nextUp: ['c'])!.index, 2);
  });

  test('next-up skips invalid and current ids without consuming input', () {
    final nextUp = ['missing', 'a', 'c', 'b'];
    final result = select(nextUp: nextUp, shuffle: true)!;
    expect(result.index, 2);
    expect(result.nextUpConsumed, 3);
    expect(nextUp, ['missing', 'a', 'c', 'b']);
  });

  test('shuffle returns forward history before drawing another candidate', () {
    final result = select(
      shuffle: true,
      history: ['a', 'missing', 'c', 'b'],
      choose: (_) => throw StateError('must not redraw history'),
    )!;
    expect(result.index, 2);
    expect(result.historyCursor, 2);
    expect(result.rememberShuffle, isFalse);
  });

  test('shuffle draws once, removes duplicates and preserves the bag', () {
    final remaining = ['a', 'missing', 'b', 'b', 'c'];
    var calls = 0;
    final result = select(
      shuffle: true,
      remaining: remaining,
      choose: (bound) {
        calls++;
        expect(bound, 2);
        return 1;
      },
    )!;
    expect(result.index, 2);
    expect(result.remainingAfter, ['b']);
    expect(calls, 1);
    expect(remaining, ['a', 'missing', 'b', 'b', 'c']);
    expect(() => result.remainingAfter.add('a'), throwsUnsupportedError);
  });

  test('shuffle exhausted cycle excludes current and refills once', () {
    final result = select(shuffle: true, remaining: ['a', 'missing'])!;
    expect(result.index, 1);
    expect(result.remainingAfter, ['c']);
    expect(select(queue: ['a'], shuffle: true)!.index, 0);
    expect(select(queue: ['a', 'a'], shuffle: true)!.index, 0);
  });

  test(
    'an invalid random index is rejected instead of selecting wrong audio',
    () {
      expect(
        () => select(shuffle: true, choose: (bound) => bound),
        throwsRangeError,
      );
    },
  );
}
