import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';

PlaybackSessionSnapshot _session({
  List<String> queue = const ['a', 'b', 'a', 'c'],
  int index = 2,
  Duration position = const Duration(microseconds: 12000123),
  List<String> nextUp = const ['c', 'b'],
  PlaybackShuffleSnapshot? shuffle,
}) => PlaybackSessionSnapshot(
  queueIds: queue,
  currentIndex: index,
  position: position,
  nextUpIds: nextUp,
  shuffle: shuffle,
);

void main() {
  group('PlaybackSessionSnapshot.remapIdentities', () {
    test(
      'preserves queue occurrences, selected occurrence and microseconds',
      () {
        final original = _session();

        final result = original.remapIdentities({
          'a': 'merged',
          'b': 'merged',
          'c': 'remaining',
        });

        expect(result.queueIds, ['merged', 'merged', 'merged', 'remaining']);
        expect(result.currentIndex, 2);
        expect(result.queueIds[result.currentIndex], 'merged');
        expect(result.position.inMicroseconds, 12000123);
        expect(result.nextUpIds, ['remaining']);
        expect(result.shuffle, isNull);
        expect(identical(result, original), isFalse);
        expect(PlaybackSessionSnapshot.tryDecode(result.encode()), isNotNull);
      },
    );

    test('deduplicates next-up stably and excludes the mapped current ID', () {
      final original = _session(
        queue: const ['a', 'b', 'c', 'd', 'e'],
        index: 1,
        nextUp: const ['e', 'c', 'a', 'd', 'b'],
      );

      final result = original.remapIdentities({
        'a': 'selected',
        'b': 'selected',
        'c': 'second',
        'd': 'second',
        'e': 'first',
      });

      expect(result.queueIds, [
        'selected',
        'selected',
        'second',
        'second',
        'first',
      ]);
      expect(result.currentIndex, 1);
      expect(result.nextUpIds, ['first', 'second']);
    });

    test('keeps every shuffle history occurrence and its exact cursor', () {
      final original = _session(
        queue: const ['a', 'b', 'a', 'c', 'd', 'e'],
        index: 2,
        nextUp: const ['e', 'c', 'd', 'b'],
        shuffle: PlaybackShuffleSnapshot(
          historyIds: const ['c', 'b', 'a', 'b', 'a', 'e'],
          cursor: 4,
          remainingIds: const ['d', 'b', 'c', 'e'],
        ),
      );

      final result = original.remapIdentities({
        'a': 'selected',
        'b': 'selected',
        'c': 'other',
        'd': 'other',
        'e': 'last',
      });

      expect(result.queueIds, [
        'selected',
        'selected',
        'selected',
        'other',
        'other',
        'last',
      ]);
      expect(result.currentIndex, 2);
      expect(result.position.inMicroseconds, 12000123);
      expect(result.nextUpIds, ['last', 'other']);
      expect(result.shuffle!.historyIds, [
        'other',
        'selected',
        'selected',
        'selected',
        'selected',
        'last',
      ]);
      expect(result.shuffle!.cursor, 4);
      expect(result.shuffle!.historyIds[result.shuffle!.cursor], 'selected');
      expect(result.shuffle!.remainingIds, ['other', 'last']);
      final decoded = PlaybackSessionSnapshot.tryDecode(result.encode());
      expect(decoded, isNotNull);
      expect(decoded!.encode(), result.encode());
    });

    test('supports collapsing the whole queue to one identity', () {
      final original = _session(
        nextUp: const ['a', 'b', 'c'],
        shuffle: PlaybackShuffleSnapshot(
          historyIds: const ['b', 'a', 'a', 'c'],
          cursor: 2,
          remainingIds: const ['b', 'c'],
        ),
      );

      final result = original.remapIdentities({
        'a': 'one',
        'b': 'one',
        'c': 'one',
      });

      expect(result.queueIds, ['one', 'one', 'one', 'one']);
      expect(result.currentIndex, 2);
      expect(result.nextUpIds, isEmpty);
      expect(result.shuffle!.historyIds, ['one', 'one', 'one', 'one']);
      expect(result.shuffle!.cursor, 2);
      expect(result.shuffle!.remainingIds, isEmpty);
    });

    test('maps directly once rather than following mapping chains', () {
      final original = _session(
        queue: const ['a', 'b', 'c'],
        index: 1,
        nextUp: const ['a', 'c'],
      );

      final result = original.remapIdentities({'a': 'b', 'b': 'c', 'c': 'd'});

      expect(result.queueIds, ['b', 'c', 'd']);
      expect(result.currentIndex, 1);
      expect(result.nextUpIds, ['b', 'd']);
    });

    test('requires an explicit mapping for every distinct queue ID', () {
      final original = _session(nextUp: const []);

      expect(
        () => original.remapIdentities({'a': 'a', 'b': 'b'}),
        throwsFormatException,
      );
      expect(() => original.remapIdentities({}), throwsFormatException);
    });

    test('ignores extra mapping keys, including invalid unused targets', () {
      final result = _session().remapIdentities({
        'a': 'a',
        'b': 'b',
        'c': 'c',
        'unused': '',
      });

      expect(result.queueIds, ['a', 'b', 'a', 'c']);
      expect(result.nextUpIds, ['c', 'b']);
    });

    test('leaves the source snapshot and mutable mapping unchanged', () {
      final original = _session(
        shuffle: PlaybackShuffleSnapshot(
          historyIds: const ['b', 'a', 'a'],
          cursor: 2,
          remainingIds: const ['c', 'b'],
        ),
      );
      final before = original.encode();
      final identities = {'a': 'one', 'b': 'one', 'c': 'two'};
      final mappingBefore = Map<String, String>.of(identities);

      final result = original.remapIdentities(identities);

      expect(original.encode(), before);
      expect(identities, mappingBefore);
      identities['a'] = 'changed-later';
      expect(result.queueIds, ['one', 'one', 'one', 'two']);
      expect(result.shuffle!.historyIds, ['one', 'one', 'one']);
      expect(() => result.queueIds.add('extra'), throwsUnsupportedError);
      expect(() => result.nextUpIds.add('extra'), throwsUnsupportedError);
      expect(
        () => result.shuffle!.historyIds.add('extra'),
        throwsUnsupportedError,
      );
      expect(
        () => result.shuffle!.remainingIds.add('extra'),
        throwsUnsupportedError,
      );
    });

    test('accepts maximum ID length and exact duration boundary', () {
      final target = List.filled(512, 'x').join();
      final original = _session(
        queue: const ['a'],
        index: 0,
        nextUp: const [],
        position: const Duration(microseconds: 31536000000000),
      );

      final result = original.remapIdentities({'a': target});

      expect(result.queueIds, [target]);
      expect(result.position.inMicroseconds, 31536000000000);
      expect(PlaybackSessionSnapshot.tryDecode(result.encode()), isNotNull);
    });

    for (final target in ['', List.filled(513, 'x').join()]) {
      test('rejects a used target with ${target.length} code units', () {
        expect(
          () => _session().remapIdentities({'a': target, 'b': 'b', 'c': 'c'}),
          throwsFormatException,
        );
      });
    }

    test(
      'rejects a mapped snapshot above the complete encoding size limit',
      () {
        final original = _session(
          queue: List.filled(10000, 'a'),
          index: 9999,
          nextUp: const [],
        );
        expect(PlaybackSessionSnapshot.tryDecode(original.encode()), isNotNull);

        expect(
          () => original.remapIdentities({'a': List.filled(512, 'x').join()}),
          throwsFormatException,
        );
      },
    );

    final invalidSources = <String, PlaybackSessionSnapshot>{
      'empty queue': _session(queue: const [], index: 0, nextUp: const []),
      'empty queue identity': _session(
        queue: const [''],
        index: 0,
        nextUp: const [],
      ),
      'overlong queue identity': _session(
        queue: [List.filled(513, 'a').join()],
        index: 0,
        nextUp: const [],
      ),
      'too many queue occurrences': _session(
        queue: List.filled(10001, 'a'),
        index: 0,
        nextUp: const [],
      ),
      'negative selected index': _session(index: -1),
      'selected index past the queue': _session(index: 4),
      'negative position': _session(position: const Duration(microseconds: -1)),
      'position beyond the maximum': _session(
        position: const Duration(microseconds: 31536000000001),
      ),
      'unknown next-up identity': _session(nextUp: const ['missing']),
      'duplicate next-up identities': _session(nextUp: const ['b', 'b']),
      'empty shuffle history': _session(
        shuffle: PlaybackShuffleSnapshot(
          historyIds: const [],
          cursor: 0,
          remainingIds: const [],
        ),
      ),
      'unknown shuffle history identity': _session(
        shuffle: PlaybackShuffleSnapshot(
          historyIds: const ['missing', 'a'],
          cursor: 1,
          remainingIds: const [],
        ),
      ),
      'negative shuffle cursor': _session(
        shuffle: PlaybackShuffleSnapshot(
          historyIds: const ['a'],
          cursor: -1,
          remainingIds: const [],
        ),
      ),
      'shuffle cursor past history': _session(
        shuffle: PlaybackShuffleSnapshot(
          historyIds: const ['a'],
          cursor: 1,
          remainingIds: const [],
        ),
      ),
      'mismatched shuffle current identity': _session(
        shuffle: PlaybackShuffleSnapshot(
          historyIds: const ['b'],
          cursor: 0,
          remainingIds: const [],
        ),
      ),
      'unknown shuffle remaining identity': _session(
        shuffle: PlaybackShuffleSnapshot(
          historyIds: const ['a'],
          cursor: 0,
          remainingIds: const ['missing'],
        ),
      ),
      'duplicate shuffle remaining identities': _session(
        shuffle: PlaybackShuffleSnapshot(
          historyIds: const ['a'],
          cursor: 0,
          remainingIds: const ['b', 'b'],
        ),
      ),
      'current identity in shuffle remaining': _session(
        shuffle: PlaybackShuffleSnapshot(
          historyIds: const ['a'],
          cursor: 0,
          remainingIds: const ['a'],
        ),
      ),
      'too much shuffle history': _session(
        shuffle: PlaybackShuffleSnapshot(
          historyIds: List.filled(10001, 'a'),
          cursor: 0,
          remainingIds: const [],
        ),
      ),
      'oversized original encoding': _session(
        queue: List.filled(10000, List.filled(512, 'a').join()),
        index: 0,
        nextUp: const [],
      ),
    };

    for (final entry in invalidSources.entries) {
      test('rejects ${entry.key} before mapping can repair it', () {
        final original = entry.value;
        final before = original.encode();
        final identities = {
          for (final id in original.queueIds) id: 'one',
          // Deliberately allow a mapping that would hide unknown-list errors
          // if validation were deferred until after mapping.
          'missing': 'one',
        };
        final mappingBefore = Map<String, String>.of(identities);

        expect(
          () => original.remapIdentities(identities),
          throwsFormatException,
        );
        expect(original.encode(), before);
        expect(identities, mappingBefore);
      });
    }
  });
}
