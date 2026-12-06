import 'dart:async';
import 'dart:math';

import 'package:bili_core/api.dart' show BiliHTTPError, FavFolderPage;
import 'package:bili_core/devlog.dart';
import 'package:bilifast/favourites/favourites_api.dart';
import 'package:bilifast/video/queue/play_queue.dart';
import 'package:bilifast/video/queue/queue_sources.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../playback/fakes.dart';

QueueItem _item(int n) => QueueItem(bvid: 'BV$n', title: 'video $n');

PlayQueue _queue({
  int count = 3,
  String? playing,
  QueueLoader? loader,
  bool hasMore = false,
  Logger? logger,
  FakeTimers? timers,
}) => PlayQueue(
  kind: QueueKind.folder,
  title: 'Test',
  items: [for (var n = 1; n <= count; n++) _item(n)],
  playing: playing,
  loader: loader,
  hasMore: hasMore,
  random: Random(1),
  logger: logger,
  startTimer: timers?.start,
);

List<String> _bvids(PlayQueue queue) => [for (final item in queue.items) item.bvid];

/// A folder whose every page answers no videos while saying it has more.
class _EmptyFolderApi implements FavouritesApi {
  final asked = <int>[];

  @override
  Future<FavFolderPage> folderVideos({required int folderId, required int page, int pageSize = 20}) async {
    asked.add(page);
    return const FavFolderPage(videos: [], hasMore: true);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A folder of [pages] pages of [size] videos (BV1, BV2, ...), page 1 already loaded; [asked] records each page asked.
({PlayQueue queue, List<int> asked}) _folder({
  int pages = 3,
  int size = 2,
  String playing = 'BV1',
  FakeTimers? timers,
  Logger? logger,
  Set<int> failing = const {},
}) {
  final asked = <int>[];
  final queue = PlayQueue(
    kind: QueueKind.folder,
    title: 'Test',
    items: [for (var n = 1; n <= size; n++) _item(n)],
    hasMore: pages > 1,
    playing: playing,
    random: Random(2),
    startTimer: timers?.start,
    logger: logger,
    loader: (page) async {
      asked.add(page);
      if (failing.contains(page)) throw const BiliHTTPError(412);
      return (items: [for (var n = (page - 1) * size + 1; n <= page * size; n++) _item(n)], hasMore: page < pages);
    },
  );
  return (queue: queue, asked: asked);
}

void main() {
  test('the next video follows the one playing, and the last has none unless it loops', () {
    final queue = _queue(playing: 'BV1');
    expect(queue.next()?.bvid, 'BV2');
    queue.setPlaying('BV3');
    expect(queue.next(), isNull);
    expect(queue.next(loop: true)?.bvid, 'BV1');
    expect(queue.previous()?.bvid, 'BV2');
  });

  test('倒序 turns the list and what comes next', () {
    final queue = _queue(playing: 'BV2')..setOrder(QueueOrder.reverse);
    expect([for (final item in queue.items) item.bvid], ['BV3', 'BV2', 'BV1']);
    expect(queue.next()?.bvid, 'BV1');
  });

  test('随机 keeps every video once and holds its order until the order is set again', () {
    final queue = _queue(count: 8, playing: 'BV1')..setOrder(QueueOrder.shuffle);
    final first = [for (final item in queue.items) item.bvid];
    expect(first.toSet(), {for (var n = 1; n <= 8; n++) 'BV$n'});
    expect([for (final item in queue.items) item.bvid], first);
  });

  test('a video that is not in the list has nothing after it', () {
    expect(_queue(playing: 'BV9').next(), isNull);
    expect(_queue().next(), isNull);
  });

  test('loading more adds the next page once, without videos already listed', () async {
    final asked = <int>[];
    final queue = _queue(
      hasMore: true,
      loader: (page) async {
        asked.add(page);
        return (items: [_item(3), _item(4)], hasMore: false);
      },
    );
    var notified = 0;
    queue.addListener(() => notified += 1);
    final loading = queue.loadMore();
    expect(queue.loading, isTrue);
    await queue.loadMore();
    await loading;
    expect(asked, [2]);
    expect([for (final item in queue.items) item.bvid], ['BV1', 'BV2', 'BV3', 'BV4']);
    expect(queue.hasMore, isFalse);
    expect(notified, 2);
    await queue.loadMore();
    expect(asked, [2]);
  });

  test('随机 starts from the video playing, so a pass from it reaches every video once', () {
    final queue = _queue(count: 8, playing: 'BV5')..setOrder(QueueOrder.shuffle);
    expect(queue.items.first.bvid, 'BV5');
    final seen = <String>[];
    for (var item = queue.items.first; ; item = queue.next()!) {
      seen.add(item.bvid);
      queue.setPlaying(item.bvid);
      if (queue.next() == null) break;
    }
    expect(seen.toSet(), hasLength(8));
    expect(seen, hasLength(8));
  });

  test('a failed page logs one line without its text, stops the paging until a tap and keeps what came', () async {
    final logs = MemorySink();
    final folder = _folder(
      failing: {2},
      logger: Logger(session: 'test')..add(logs),
    );
    final queue = folder.queue;
    await queue.loadMore();
    expect(folder.asked, [2]);
    expect(queue.failed, isTrue, reason: 'told apart from the end of the list');
    expect(queue.hasMore, isFalse, reason: 'nothing asks by itself');
    expect(queue.stalled, isFalse);
    expect(queue.loading, isFalse);
    expect(_bvids(queue), ['BV1', 'BV2']);
    final failed = logs.events.where((event) => event.msg == 'queue page failed').toList();
    expect(failed, hasLength(1));
    expect(failed.single.f.map((key, value) => MapEntry(key, value.toJson())), {
      'kind': 'folder',
      'page': 2,
      'error': 'BiliHTTPError',
      'code': 412,
    });

    await queue.loadMore();
    queue.setPlaying('BV2');
    expect(await queue.fetchNext(), isNull);
    queue.setOrder(QueueOrder.reverse);
    await settle();
    expect(folder.asked, [2], reason: 'never a retry by itself');
    queue.setOrder(QueueOrder.forward);
    expect(await queue.fetchNext(loop: true), isNull, reason: 'the last loaded is not the list’s last: no going round');
  });

  test('made while its list’s own last page is fresh, the queue waits a gap before its first page', () async {
    final timers = FakeTimers();
    final asked = <int>[];
    final queue = PlayQueue(
      kind: QueueKind.folder,
      title: 'Test',
      items: [_item(1)],
      playing: 'BV1',
      hasMore: true,
      cooling: true,
      startTimer: timers.start,
      loader: (page) async {
        asked.add(page);
        return (items: [_item(2)], hasMore: false);
      },
    );
    addTearDown(queue.dispose);
    final paging = queue.loadMore();
    await settle();
    expect(asked, isEmpty);
    timers.activeWith(PlayQueue.pageGap)!.fire();
    await paging;
    expect(asked, [2]);
  });

  test('retry asks the failed page once, a second after the failure, then paging goes on; a copy keeps the '
      'failure', () async {
    final timers = FakeTimers();
    final failing = {2};
    final folder = _folder(failing: failing, playing: 'BV2', timers: timers);
    final queue = folder.queue;
    await queue.loadMore();
    final copy = queue.copy();
    expect(copy.failed, isTrue);
    expect(copy.hasMore, isFalse);
    await copy.loadMore();
    expect(folder.asked, [2], reason: 'the copy asks nothing by itself either');
    copy.dispose();

    var notified = 0;
    queue.addListener(() => notified += 1);
    final retried = queue.retry();
    expect(queue.failed, isFalse);
    expect(queue.loading, isTrue);
    await settle();
    expect(folder.asked, [2], reason: 'a tap straight after the failure waits out the gap');
    timers.activeWith(PlayQueue.pageGap)!.fire();
    await retried;
    expect(folder.asked, [2, 2], reason: 'failed again: asked once');
    expect(queue.failed, isTrue);
    expect(notified, greaterThan(0));

    failing.clear();
    final again = queue.retry();
    timers.activeWith(PlayQueue.pageGap)!.fire();
    await again;
    expect(folder.asked, [2, 2, 2]);
    expect(queue.failed, isFalse);
    expect(queue.hasMore, isTrue);
    expect(_bvids(queue), ['BV1', 'BV2', 'BV3', 'BV4']);
    await queue.retry();
    expect(folder.asked, [2, 2, 2], reason: 'nothing failed, nothing to retry');
  });

  test("a loader's mapping that throws (a TypeError) fails the page as any error, logged by its type", () async {
    final logs = MemorySink();
    final queue = _queue(
      playing: 'BV3',
      hasMore: true,
      logger: Logger(session: 'test')..add(logs),
      loader: (page) async => (
        items: [
          _item((<String, Object?>{'n': 'x'})['n']! as int),
        ],
        hasMore: false,
      ),
    );
    expect(await queue.fetchNext(), isNull);
    expect(queue.failed, isTrue);
    expect(queue.hasMore, isFalse);
    final line = logs.events.singleWhere((event) => event.msg == 'queue page failed');
    expect(line.f['error']?.toJson(), contains('TypeError'));
    expect(line.f.containsKey('code'), isFalse);
  });

  test('a load that throws something else logs its type alone', () async {
    final logs = MemorySink();
    final queue = _queue(
      hasMore: true,
      logger: Logger(session: 'test')..add(logs),
      loader: (page) async => throw Exception('https://api.bilibili.com/x/v3/fav/resource/list?media_id=1'),
    );
    await queue.loadMore();
    final line = logs.events.singleWhere((event) => event.msg == 'queue page failed');
    expect(line.f['error']?.toJson(), '_Exception');
    expect(line.f.containsKey('code'), isFalse);
  });

  group('倒序 and 随机 over a folder with more pages', () {
    late FakeTimers timers;

    setUp(() => timers = FakeTimers());

    Future<void> gap() async {
      timers.activeWith(PlayQueue.pageGap)!.fire();
      await settle();
    }

    test('load the rest first: a page at once, then one a second, loading meanwhile', () async {
      final folder = _folder(timers: timers);
      final queue = folder.queue..setOrder(QueueOrder.reverse);
      expect(queue.loading, isTrue);
      await settle();
      expect(folder.asked, [2]);
      expect(timers.activeWith(PlayQueue.pageGap), isNotNull, reason: 'the next call waits a second');
      expect(_bvids(queue), ['BV4', 'BV3', 'BV2', 'BV1']);
      await gap();
      expect(folder.asked, [2, 3]);
      expect(queue.hasMore, isFalse);
      expect(queue.loading, isFalse);
      expect(_bvids(queue).first, 'BV6', reason: "the list's true last comes first");
      expect(timers.active, isEmpty);
    });

    test('at most ${PlayQueue.restPagesPerRun} pages a run; the sheet asking again goes on', () async {
      final folder = _folder(pages: 30, size: 1, timers: timers);
      final queue = folder.queue..setOrder(QueueOrder.reverse);
      await settle();
      for (var n = 1; n < PlayQueue.restPagesPerRun; n++) {
        await gap();
      }
      expect(folder.asked, [for (var page = 2; page <= 11; page++) page]);
      expect(queue.loading, isFalse);
      expect(queue.hasMore, isTrue);

      unawaited(queue.loadMore());
      await settle();
      expect(folder.asked.last, 11, reason: 'a second after the last answer, even for a new run');
      expect(queue.loading, isTrue);
      await gap();
      expect(folder.asked.last, 12);
      queue.dispose();
    });

    test('a failure stops the run there, keeping the pages that came', () async {
      final folder = _folder(pages: 5, timers: timers, failing: {3});
      final queue = folder.queue..setOrder(QueueOrder.shuffle);
      await settle();
      await gap();
      expect(folder.asked, [2, 3]);
      expect(queue.loading, isFalse);
      expect(queue.hasMore, isFalse);
      expect(queue.items.map((item) => item.bvid).toSet(), {'BV1', 'BV2', 'BV3', 'BV4'});
      await gap();
      expect(folder.asked, [2, 3], reason: 'the gap after the failure asks nothing by itself');
    });

    test('back to 正序, the run stops', () async {
      final folder = _folder(pages: 5, timers: timers);
      final queue = folder.queue..setOrder(QueueOrder.reverse);
      await settle();
      queue.setOrder(QueueOrder.forward);
      await gap();
      expect(folder.asked, [2]);
      expect(queue.loading, isFalse);
      expect(queue.hasMore, isTrue);
    });

    test('a queue let go mid-run asks nothing more and tells no one', () async {
      final folder = _folder(pages: 5, timers: timers);
      final queue = folder.queue..setOrder(QueueOrder.reverse);
      await settle();
      var notified = 0;
      queue
        ..addListener(() => notified += 1)
        ..dispose();
      await settle();
      expect(folder.asked, [2]);
      expect(timers.active, isEmpty);
      expect(notified, 0);
    });

    test('随机 keeps the order played so far; videos that come in go after the one playing', () async {
      final folder = _folder(pages: 3, size: 4, playing: 'BV2', timers: timers);
      final queue = folder.queue..setOrder(QueueOrder.shuffle);
      final before = _bvids(queue);
      expect(before.first, 'BV2');
      queue.setPlaying(before[2]);
      await settle();
      await gap();
      final after = _bvids(queue);
      expect(after, hasLength(12));
      expect(after.take(3), before.take(3), reason: 'nothing already played moves');
      expect(after.skip(3).toSet(), {...before.skip(3), for (var n = 5; n <= 12; n++) 'BV$n'});

      final played = [...after.take(3)];
      for (var item = queue.next(); item != null; item = queue.next()) {
        played.add(item.bvid);
        queue.setPlaying(item.bvid);
      }
      expect(played.toSet(), hasLength(12), reason: 'no video twice before the list is through');
      expect(played, hasLength(12));
    });
  });

  group('the next video on a page not loaded yet', () {
    test('is loaded before the next is answered', () async {
      final gate = Completer<void>();
      final asked = <int>[];
      final queue = _queue(
        count: 2,
        playing: 'BV2',
        hasMore: true,
        loader: (page) async {
          asked.add(page);
          await gate.future;
          return (items: [_item(3)], hasMore: false);
        },
      );
      expect(queue.nextOnLaterPage, isTrue);
      expect(queue.next(), isNull);
      QueueItem? answer;
      unawaited(queue.fetchNext().then((item) => answer = item));
      await settle();
      expect(asked, [2]);
      expect(answer, isNull, reason: 'waits for the page');
      gate.complete();
      await settle();
      expect(answer?.bvid, 'BV3');
      expect(queue.nextOnLaterPage, isFalse);
    });

    test('a page already on its way is waited for, not asked again', () async {
      final gate = Completer<void>();
      final asked = <int>[];
      final queue = _queue(
        count: 2,
        playing: 'BV2',
        hasMore: true,
        loader: (page) async {
          asked.add(page);
          await gate.future;
          return (items: [_item(3)], hasMore: false);
        },
      );
      unawaited(queue.loadMore());
      final next = queue.fetchNext();
      gate.complete();
      expect((await next)?.bvid, 'BV3');
      expect(asked, [2]);
    });

    test('nothing is asked while the next is loaded, nor in 倒序, whose next is always loaded', () async {
      final asked = <int>[];
      Future<QueuePage> loader(int page) async {
        asked.add(page);
        return (items: <QueueItem>[], hasMore: true);
      }

      expect((await _queue(playing: 'BV1', hasMore: true, loader: loader).fetchNext())?.bvid, 'BV2');
      expect(asked, isEmpty);
      final reversed = _queue(playing: 'BV1', hasMore: true, loader: loader, timers: FakeTimers());
      reversed.setOrder(QueueOrder.reverse);
      await settle();
      asked.clear();
      expect(reversed.hasMore, isTrue);
      expect(reversed.nextOnLaterPage, isFalse);
      expect(await reversed.fetchNext(), isNull, reason: 'BV1 ends 倒序');
      expect(asked, isEmpty);
      reversed.dispose();
    });

    test('a page that adds no row (all 已失效) is passed over: the next is asked a second later', () async {
      final timers = FakeTimers();
      final asked = <int>[];
      final queue = _queue(
        count: 1,
        playing: 'BV1',
        hasMore: true,
        timers: timers,
        loader: (page) async {
          asked.add(page);
          return switch (page) {
            2 => (items: <QueueItem>[], hasMore: true),
            _ => (items: [_item(2)], hasMore: false),
          };
        },
      );
      QueueItem? answer;
      unawaited(queue.fetchNext().then((item) => answer = item));
      await settle();
      expect(asked, [2]);
      expect(answer, isNull);
      expect(queue.stalled, isTrue);
      timers.activeWith(PlayQueue.pageGap)!.fire();
      await settle();
      expect(asked, [2, 3]);
      expect(answer?.bvid, 'BV2');
      expect(queue.stalled, isFalse);
      expect(queue.loading, isFalse);
    });

    test('passing over empty pages stops at ${PlayQueue.restPagesPerRun} a run', () async {
      final timers = FakeTimers();
      final asked = <int>[];
      final queue = _queue(
        count: 1,
        playing: 'BV1',
        hasMore: true,
        timers: timers,
        loader: (page) async {
          asked.add(page);
          return (items: <QueueItem>[], hasMore: true);
        },
      );
      QueueItem? answer;
      var answered = false;
      unawaited(
        queue.fetchNext().then((item) {
          answer = item;
          answered = true;
        }),
      );
      await settle();
      for (var n = 1; n < PlayQueue.restPagesPerRun; n++) {
        timers.activeWith(PlayQueue.pageGap)!.fire();
        await settle();
      }
      expect(asked, hasLength(PlayQueue.restPagesPerRun));
      expect(answered, isTrue);
      expect(answer, isNull);
      timers.activeWith(PlayQueue.pageGap)?.fire();
      await settle();
      expect(asked, hasLength(PlayQueue.restPagesPerRun), reason: 'the run is over');
      expect(queue.stalled, isTrue);
      expect(queue.hasMore, isTrue);
    });

    test('a page answer with every row already listed counts as no row', () async {
      final timers = FakeTimers();
      final asked = <int>[];
      final queue = _queue(
        count: 2,
        playing: 'BV2',
        hasMore: true,
        timers: timers,
        loader: (page) async {
          asked.add(page);
          return page == 2 ? (items: [_item(1), _item(2)], hasMore: true) : (items: [_item(3)], hasMore: false);
        },
      );
      final next = queue.fetchNext();
      await settle();
      timers.activeWith(PlayQueue.pageGap)!.fire();
      expect((await next)?.bvid, 'BV3');
      expect(asked, [2, 3]);
    });

    test('joining a page on its way that adds no row, the next is asked a second after it', () async {
      final timers = FakeTimers();
      final asked = <int>[];
      final gate = Completer<void>();
      final queue = _queue(
        count: 1,
        playing: 'BV1',
        hasMore: true,
        timers: timers,
        loader: (page) async {
          asked.add(page);
          if (page == 2) {
            await gate.future;
            return (items: <QueueItem>[], hasMore: true);
          }
          return (items: [_item(2)], hasMore: false);
        },
      );
      unawaited(queue.loadMore());
      final next = queue.fetchNext();
      gate.complete();
      await settle();
      expect(asked, [2], reason: 'never back to back');
      timers.activeWith(PlayQueue.pageGap)!.fire();
      expect((await next)?.bvid, 'BV2');
      expect(asked, [2, 3]);
    });
  });

  group('a page that adds no row while the list has more', () {
    late FakeTimers timers;

    setUp(() => timers = FakeTimers());

    ({PlayQueue queue, List<int> asked}) sparse() {
      final asked = <int>[];
      final queue = _queue(
        count: 1,
        playing: 'BV1',
        hasMore: true,
        timers: timers,
        loader: (page) async {
          asked.add(page);
          return switch (page) {
            2 => (items: <QueueItem>[], hasMore: true),
            _ => (items: [_item(page)], hasMore: page < 4),
          };
        },
      );
      return (queue: queue, asked: asked);
    }

    test('stalls a single page asked; the next ask still asks one, and rows coming clear it', () async {
      final (:queue, :asked) = sparse();
      await queue.loadMore();
      expect(asked, [2]);
      expect(queue.stalled, isTrue);
      expect(queue.hasMore, isTrue);
      final next = queue.loadMore();
      timers.activeWith(PlayQueue.pageGap)!.fire();
      await next;
      expect(asked, [2, 3], reason: 'a user’s scroll asks on');
      expect(queue.stalled, isFalse);
      expect(_bvids(queue), ['BV1', 'BV3']);
    });

    test('a copy keeps the stall', () async {
      final queue = sparse().queue;
      await queue.loadMore();
      final copy = queue.copy();
      expect(copy.stalled, isTrue);
      copy.dispose();
    });
  });

  test('a 收藏夹 page with no videos at all ends the list, whatever has_more says', () async {
    final api = _EmptyFolderApi();
    final queue = folderQueue(
      api: api,
      folderId: 2,
      title: 'Test',
      total: 40,
      loaded: [_item(1)],
      hasMore: true,
      playing: 'BV1',
    );
    expect(await queue.fetchNext(), isNull);
    expect(api.asked, [2]);
    expect(queue.hasMore, isFalse);
    expect(queue.stalled, isFalse);
    expect(queue.failed, isFalse);
    queue.dispose();
  });

  group('列表循环 goes round only over the whole list', () {
    test('with pages left the last loaded has nothing after it, the first nothing before it', () {
      final queue = _queue(playing: 'BV3', hasMore: true, loader: (page) async => (items: [_item(4)], hasMore: false));
      expect(queue.next(loop: true), isNull);
      queue.setPlaying('BV1');
      expect(queue.previous(loop: true), isNull);
    });

    test('over the whole list the first follows the last, and the last comes before the first', () {
      final queue = _queue(playing: 'BV1');
      expect(queue.previous(loop: true)?.bvid, 'BV3');
      expect(queue.previous(), isNull);
      queue.setPlaying('BV3');
      expect(queue.next(loop: true)?.bvid, 'BV1');
    });
  });

  test('倒序 picked while a page is on its way loads the rest once that page lands', () async {
    final timers = FakeTimers();
    final gate = Completer<void>();
    final asked = <int>[];
    final queue = PlayQueue(
      kind: QueueKind.folder,
      title: 'Test',
      items: [_item(1)],
      hasMore: true,
      playing: 'BV1',
      startTimer: timers.start,
      loader: (page) async {
        asked.add(page);
        if (page == 2) await gate.future;
        return (items: [_item(page)], hasMore: page < 4);
      },
    );
    unawaited(queue.loadMore());
    await settle();
    queue.setOrder(QueueOrder.reverse);
    gate.complete();
    await settle();
    expect(asked, [2]);
    expect(queue.loading, isTrue, reason: 'the rest is on its way, a second after the page');
    timers.activeWith(PlayQueue.pageGap)!.fire();
    await settle();
    expect(asked, [2, 3]);
    timers.activeWith(PlayQueue.pageGap)!.fire();
    await settle();
    expect(asked, [2, 3, 4]);
    expect(queue.hasMore, isFalse);
    expect(queue.loading, isFalse);
    expect(_bvids(queue), ['BV4', 'BV3', 'BV2', 'BV1']);
    expect(timers.active, isEmpty);
  });

  test('a copy keeps the videos, the order, the paging and the one playing, and goes on its own', () async {
    final timers = FakeTimers();
    final folder = _folder(pages: 3, playing: 'BV2', timers: timers);
    final queue = folder.queue..setOrder(QueueOrder.shuffle);
    await settle();
    final copy = queue.copy();
    expect(copy.items, queue.items);
    expect(copy.order, QueueOrder.shuffle);
    expect(copy.playing, 'BV2');
    expect(copy.hasMore, isTrue);
    expect(copy.total, queue.total);
    queue.dispose();
    expect(() => ChangeNotifier.debugAssertNotDisposed(queue), throwsFlutterError);
    copy.setOrder(QueueOrder.forward);
    final loading = copy.loadMore();
    await settle();
    expect(folder.asked, [2], reason: 'the copy keeps the gap after the last answer');
    timers.activeWith(PlayQueue.pageGap)!.fire();
    await loading;
    expect(folder.asked, [2, 3], reason: 'the copy asks the page after the ones it was handed');
    expect(_bvids(copy), ['BV1', 'BV2', 'BV3', 'BV4', 'BV5', 'BV6']);
    copy.dispose();
  });

  group('a page is asked no sooner than a second after the last answer, whoever asks', () {
    late FakeTimers timers;

    setUp(() => timers = FakeTimers());

    /// One row a page, BV1 and BV2 loaded, [pages] pages in all.
    ({PlayQueue queue, List<int> asked}) single({int pages = 6, String playing = 'BV1'}) {
      final asked = <int>[];
      final queue = _queue(
        count: 2,
        playing: playing,
        hasMore: true,
        timers: timers,
        loader: (page) async {
          asked.add(page);
          return (items: [_item(page + 1)], hasMore: page < pages);
        },
      );
      return (queue: queue, asked: asked);
    }

    test('正序: the first page goes at once, the next waits out the gap however soon it is asked', () async {
      final (:queue, :asked) = single();
      unawaited(queue.loadMore());
      await settle();
      expect(asked, [2], reason: 'the first page a queue asks has no wait');
      expect(queue.stalled, isFalse, reason: 'it added a row');

      final second = queue.loadMore();
      await settle();
      expect(asked, [2]);
      expect(queue.loading, isTrue);
      timers.activeWith(PlayQueue.pageGap)!.fire();
      await second;
      expect(asked, [2, 3]);
      queue.dispose();
    });

    test("fetchNext then loadMore at once: the second page waits a second after the first's answer", () async {
      final (:queue, :asked) = single(playing: 'BV2');
      expect(queue.nextOnLaterPage, isTrue);
      expect((await queue.fetchNext())?.bvid, 'BV3');
      expect(asked, [2]);
      queue.setPlaying('BV3');
      expect(queue.nextOnLaterPage, isTrue);

      unawaited(queue.loadMore());
      unawaited(queue.fetchNext());
      await settle();
      expect(asked, [2]);
      timers.activeWith(PlayQueue.pageGap)!.fire();
      await settle();
      expect(asked, [2, 3], reason: 'one page for both asks');
      queue.dispose();
    });

    test("the list's end leaves no wait behind", () async {
      final (:queue, :asked) = single(pages: 2);
      await queue.loadMore();
      expect(asked, [2]);
      expect(queue.hasMore, isFalse);
      expect(timers.active, isEmpty);
    });

    test('a queue let go while a page waits out the gap asks nothing, and the wait ends', () async {
      final (:queue, :asked) = single();
      await queue.loadMore();
      var done = false;
      unawaited(queue.loadMore().whenComplete(() => done = true));
      await settle();
      queue.dispose();
      await settle();
      expect(done, isTrue);
      expect(asked, [2]);
      expect(timers.active, isEmpty);
    });
  });
}
