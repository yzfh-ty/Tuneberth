import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_download_projection.dart';

OfflineDownload entry(
  String id, {
  String title = '',
  String artist = '',
  String album = '',
  String fileName = '',
  OfflineDownloadStatus status = OfflineDownloadStatus.completed,
  int size = 4,
  int received = 4,
  int total = 4,
}) => OfflineDownload(
  id: id,
  accountId: 'fixture',
  track: MusicTrack(
    id: '115:$id',
    sourceId: id,
    sourceType: MusicSourceType.cloud115,
    title: title,
    artist: artist,
    album: album,
    fileName: fileName,
    fileSize: size,
  ),
  status: status,
  filePath: '/unopened/$id.flac',
  receivedBytes: received,
  totalBytes: total,
);

List<String> ids(List<OfflineDownload> entries) =>
    entries.map((entry) => entry.id).toList();

void main() {
  test('filters active stages together and preserves the source order', () {
    final source = [
      for (final status in OfflineDownloadStatus.values)
        entry(status.name, status: status),
    ];
    final projection = OfflineDownloadProjection();
    expect(
      ids(projection.project(source)),
      OfflineDownloadStatus.values.map((status) => status.name),
    );
    expect(ids(projection.project(source, filter: OfflineEntryFilter.active)), [
      'queued',
      'downloading',
      'verifying',
    ]);
    expect(ids(projection.project(source, filter: OfflineEntryFilter.paused)), [
      'paused',
    ]);
    expect(
      ids(projection.project(source, filter: OfflineEntryFilter.completed)),
      ['completed'],
    );
    expect(ids(projection.project(source, filter: OfflineEntryFilter.failed)), [
      'failed',
    ]);
    expect(
      ids(projection.project(source, filter: OfflineEntryFilter.cancelled)),
      ['cancelled'],
    );
  });

  test('search reuses track token semantics across all supported metadata', () {
    final source = [
      entry(
        'a',
        title: 'Night Journey',
        artist: 'Vocal Artist',
        album: 'Sea Album',
        fileName: 'master.flac',
      ),
      entry(
        'b',
        title: 'Other',
        artist: 'Another',
        album: 'Elsewhere',
        fileName: 'journey.wav',
      ),
    ];
    final projection = OfflineDownloadProjection();
    expect(
      ids(projection.project(source, query: ' NIGHT  artist sea master ')),
      ['a'],
    );
    expect(ids(projection.project(source, query: 'journey')), ['a', 'b']);
    expect(projection.project(source, query: 'night missing'), isEmpty);
  });

  test('paused membership follows pause resume and cancellation snapshots', () {
    final first = entry(
      'a',
      title: 'Night A',
      status: OfflineDownloadStatus.downloading,
      received: 1,
    );
    final second = entry(
      'b',
      title: 'Night B',
      status: OfflineDownloadStatus.paused,
      received: 2,
    );
    final projection = OfflineDownloadProjection();
    expect(
      ids(
        projection.project([first, second], filter: OfflineEntryFilter.paused),
      ),
      ['b'],
    );
    final paused = first.copyWith(status: OfflineDownloadStatus.paused);
    final progressed = second.copyWith(receivedBytes: 3);
    final result = projection.project(
      [paused, progressed],
      query: 'night',
      filter: OfflineEntryFilter.paused,
    );
    expect(ids(result), ['a', 'b']);
    expect(identical(result.last, progressed), isTrue);
    expect(
      projection.project([
        paused.copyWith(status: OfflineDownloadStatus.queued),
        progressed.copyWith(status: OfflineDownloadStatus.cancelled),
      ], filter: OfflineEntryFilter.paused),
      isEmpty,
    );
    expect(OfflineEntryFilter.active.matches(paused), isFalse);
    expect(OfflineEntryFilter.paused.matches(paused), isTrue);
  });

  test('title artist and size sorting retain source order on equal keys', () {
    final source = [
      entry('z', title: 'Beta', artist: 'Same', received: 8),
      entry('y', title: 'alpha', artist: 'Zed', received: 4),
      entry('x', title: 'ALPHA', artist: 'Same', received: 4),
    ];
    final projection = OfflineDownloadProjection();
    expect(ids(projection.project(source, sort: OfflineEntrySort.title)), [
      'y',
      'x',
      'z',
    ]);
    expect(ids(projection.project(source, sort: OfflineEntrySort.artist)), [
      'z',
      'x',
      'y',
    ]);
    expect(ids(projection.project(source, sort: OfflineEntrySort.size)), [
      'y',
      'x',
      'z',
    ]);
    expect(ids(projection.project(source)), ['z', 'y', 'x']);
    expect(
      ids(
        projection.project(
          source.reversed.toList(),
          sort: OfflineEntrySort.title,
        ),
      ),
      ['x', 'y', 'z'],
    );
  });

  test(
    'cache reuses snapshots and normalized queries without copying metadata',
    () {
      final original = entry('a', title: 'Night');
      final source = [original];
      final projection = OfflineDownloadProjection();
      final first = projection.project(source, query: ' night ');
      expect(
        identical(first, projection.project(source, query: 'NIGHT')),
        isTrue,
      );
      expect(identical(first.single, original), isTrue);
      expect(identical(first.single.track, original.track), isTrue);
      expect(() => first.add(original), throwsUnsupportedError);
    },
  );

  test(
    'known total progress refreshes references while retaining display order',
    () {
      final first = entry(
        'a',
        status: OfflineDownloadStatus.downloading,
        received: 1,
        total: 20,
      );
      final second = entry(
        'b',
        status: OfflineDownloadStatus.failed,
        total: 10,
      );
      final projection = OfflineDownloadProjection();
      expect(
        ids(projection.project([first, second], sort: OfflineEntrySort.size)),
        ['b', 'a'],
      );
      final progressed = first.copyWith(receivedBytes: 18);
      final result = projection.project([
        progressed,
        second,
      ], sort: OfflineEntrySort.size);
      expect(ids(result), ['b', 'a']);
      expect(identical(result.last, progressed), isTrue);
      expect(identical(result.last.track, first.track), isTrue);
      expect(result.last.receivedBytes, 18);
    },
  );

  test(
    'unknown total progress and completion invalidate the relevant size key',
    () {
      final unknown = entry(
        'a',
        status: OfflineDownloadStatus.downloading,
        size: 0,
        total: 0,
        received: 1,
      );
      final known = entry('b', status: OfflineDownloadStatus.failed, total: 5);
      final projection = OfflineDownloadProjection();
      expect(
        ids(projection.project([unknown, known], sort: OfflineEntrySort.size)),
        ['a', 'b'],
      );
      expect(
        ids(
          projection.project([
            unknown.copyWith(receivedBytes: 10),
            known,
          ], sort: OfflineEntrySort.size),
        ),
        ['b', 'a'],
      );
      final completed = unknown.copyWith(
        status: OfflineDownloadStatus.completed,
        receivedBytes: 2,
        totalBytes: 99,
      );
      expect(OfflineDownloadProjection.sizeOf(completed), 2);
      expect(
        ids(
          projection.project([completed, known], sort: OfflineEntrySort.size),
        ),
        ['a', 'b'],
      );
    },
  );

  test('status metadata additions and removal invalidate only the ordered projection', () {
    final failed = entry(
      'a',
      title: 'Alpha',
      status: OfflineDownloadStatus.failed,
    );
    final completed = entry('b', title: 'Beta');
    final projection = OfflineDownloadProjection();
    expect(
      ids(
        projection.project([
          failed,
          completed,
        ], filter: OfflineEntryFilter.completed),
      ),
      ['b'],
    );
    expect(
      ids(
        projection.project([
          failed.copyWith(status: OfflineDownloadStatus.completed),
          completed,
        ], filter: OfflineEntryFilter.completed),
      ),
      ['a', 'b'],
    );
    expect(projection.project([failed], query: 'changed'), isEmpty);
    final changed = entry('a', title: 'Changed');
    expect(ids(projection.project([changed], query: 'changed')), ['a']);
    expect(ids(projection.project([changed, completed])), ['a', 'b']);
    expect(ids(projection.project([completed])), ['b']);
  });
}
