import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bilifast/history/history_model.dart';
import 'package:bilifast/shared/paging/paged_list.dart';
import 'package:bilifast/video/fake_page_api.dart';
import 'package:flutter_test/flutter_test.dart';

import 'history_fakes.dart';

void main() {
  late FakePageApi api;
  late DateTime now;
  var loggedIn = true;

  setUp(() {
    api = FakePageApi();
    now = wallTime(19, 0, 5);
    loggedIn = true;
  });

  HistoryModel model() => HistoryModel(
    api: api,
    isLoggedIn: () => loggedIn,
    now: () => now,
    utcOffset: testOffset,
    logger: Logger(session: 'test'),
  );

  List<String> titles(HistoryModel model) => [
    for (final section in model.sections) '${section.title} ${section.items.map((item) => item.aid).join(',')}',
  ];

  group('grouping', () {
    test('今天, 昨天, then everything older under one 更早', () async {
      api.historyItems = [
        historyItem(1, viewAt: wall(19, 0, 1)),
        historyItem(2, viewAt: wall(18, 23, 59)),
        historyItem(3, viewAt: wall(18, 0, 0)),
        historyItem(4, viewAt: wall(17, 23, 59)),
        historyItem(5, viewAt: wall(12, 8, 0)),
        historyItem(6, viewAt: wall(3, 8, 0, month: 9)),
      ];
      final history = model();
      await history.list.start();
      expect(titles(history), ['今天 1', '昨天 2,3', '更早 4,5,6']);
    });

    test('the groups move on when the clock passes midnight', () async {
      now = wallTime(18, 23, 58);
      api.historyItems = [
        historyItem(1, viewAt: wall(18, 23, 50)),
        historyItem(2, viewAt: wall(17, 23, 59)),
        historyItem(3, viewAt: wall(16, 12, 0)),
      ];
      final history = model();
      await history.list.start();
      expect(titles(history), ['今天 1', '昨天 2', '更早 3']);

      now = wallTime(19, 0, 1);
      expect(titles(history), ['昨天 1', '更早 2,3']);
    });

    test('empty groups are left out', () async {
      api.historyItems = [historyItem(1, viewAt: wall(10, 8, 0))];
      final history = model();
      await history.list.start();
      expect(titles(history), ['更早 1']);
    });

    test('the time is the full date at the offset', () {
      final history = model();
      expect(history.timeLabel(historyItem(1, viewAt: wall(19, 3, 2))), '2026年10月19日 03:02');
    });
  });

  group('paging', () {
    test('pages through the cursor until an empty page', () async {
      api.historyItems = historyRows(45, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      expect(history.list.items.length, 20);
      expect(history.list.phase, isNot(PagedPhase.ended));
      expect(history.list.canLoadMore, isTrue);

      await history.list.loadMore();
      expect(history.list.items.length, 40);
      await history.list.loadMore();
      expect(history.list.items.length, 45);
      expect(history.list.phase, isNot(PagedPhase.ended), reason: 'the last full cursor still asks once more');

      await history.list.loadMore();
      expect(history.list.items.length, 45);
      expect(history.list.phase, PagedPhase.ended);
      expect(history.list.canLoadMore, isFalse);
      expect(api.calls, ['history after=0', 'history after=20', 'history after=40', 'history after=45']);

      await history.list.loadMore();
      expect(api.calls.length, 4, reason: 'nothing is asked once the end is reached');
      expect(history.list.items.map((item) => item.aid), [for (var i = 1; i <= 45; i++) i]);
    });

    test('a page of rows already listed asks on instead of stalling', () async {
      final rows = historyRows(3, from: wall(18, 22, 0));
      final pages = [
        HistoryPage(items: rows.sublist(0, 2), next: const HistoryCursor(max: 2, viewAt: 1)),
        HistoryPage(items: rows.sublist(0, 2), next: const HistoryCursor(max: 2, viewAt: 2)),
        HistoryPage(items: rows.sublist(2), next: const HistoryCursor(max: 3, viewAt: 3)),
      ];
      final history = HistoryModel(
        api: _PagedApi(pages),
        isLoggedIn: () => true,
        logger: Logger(session: 'test'),
      );
      await history.list.start();
      await history.list.loadMore();
      expect(history.list.items.map((item) => item.aid), [1, 2, 3]);
    });

    test('pages that only repeat listed rows stop until retry, which asks on from the last one', () async {
      final rows = historyRows(2, from: wall(18, 22, 0));
      final api = _PagedApi([
        HistoryPage(items: rows, next: const HistoryCursor(max: 2, viewAt: 1)),
        for (var i = 2; i <= 4; i++)
          HistoryPage(
            items: rows,
            next: HistoryCursor(max: 2, viewAt: i),
          ),
        HistoryPage(items: [historyItem(3, viewAt: wall(17, 8, 0))], next: null),
      ]);
      final history = HistoryModel(
        api: api,
        isLoggedIn: () => true,
        logger: Logger(session: 'test'),
      );
      await history.list.start();
      await history.list.loadMore();
      expect(api.afters, hasLength(4), reason: 'the first page, then three that add nothing');
      expect(history.list.error, isNotNull);
      expect(history.list.phase, isNot(PagedPhase.ended));
      expect(history.list.canLoadMore, isFalse, reason: 'nothing asks again by itself');
      expect(history.list.items.map((item) => item.aid), [1, 2]);

      await history.list.retry();
      expect(api.afters.last, const HistoryCursor(max: 2, viewAt: 4), reason: 'the repeats are not asked again');
      expect(history.list.error, isNull);
      expect(history.list.items.map((item) => item.aid), [1, 2, 3]);
      expect(history.list.phase, PagedPhase.ended);
    });

    test('a failed call logs the kind of error, never its words', () async {
      final memory = MemorySink();
      api.failures['history'] = _AddressError();
      final history = HistoryModel(
        api: api,
        isLoggedIn: () => true,
        logger: Logger(session: 'test')..add(memory),
      );
      await history.list.start();
      api.failures['history'] = const BiliError.http(503);
      await history.list.refresh();
      expect([for (final event in memory.events) event.f['error']?.toJson()], ['_AddressError', 'BiliHTTPError']);
      expect(memory.events.last.f['status']?.toJson(), 503);

      api.failures.remove('history');
      api.historyItems = historyRows(2, from: wall(18, 22, 0));
      await history.list.refresh();
      api.failures['deleteHistory'] = _AddressError();
      expect(await history.delete(history.list.items.first), HistoryModel.deleteFailed);
      expect(memory.events.last.f['error']?.toJson(), '_AddressError');
      expect(memory.events.any((event) => event.encode().contains('example.invalid')), isFalse);
    });

    test('a failed page shows its error and asks again only on retry', () async {
      api.historyItems = historyRows(25, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      api.failures['history'] = const BiliError.http(500);
      await history.list.loadMore();
      expect(history.list.error, isNotNull);
      expect(history.list.items.length, 20, reason: 'the rows shown stay');
      expect(history.list.canLoadMore, isFalse);

      api.failures.remove('history');
      await history.list.retry();
      expect(history.list.error, isNull);
      expect(history.list.items.length, 25);
    });

    test('a failed first page leaves an error with no rows', () async {
      api.failures['history'] = const BiliError.http(502);
      final history = model();
      await history.list.start();
      expect(history.list.items, isEmpty);
      expect(history.list.error, isNotNull);
    });

    test('an empty history ends at once', () async {
      final history = model();
      await history.list.start();
      expect(history.list.items, isEmpty);
      expect(history.list.phase, PagedPhase.ended);
      expect(history.list.error, isNull);
    });
  });

  group('refresh', () {
    test('keeps the rows on screen until the first page answers', () async {
      api.historyItems = historyRows(30, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      await history.list.loadMore();
      expect(history.list.items.length, 30);

      api.historyItems = [historyItem(99, viewAt: wall(19, 0, 4)), ...api.historyItems];
      final hold = Completer<void>();
      api.holds['history'] = hold;
      final reloading = history.list.refresh();
      await Future<void>.delayed(Duration.zero);
      expect(history.list.refreshing, isTrue);
      expect(history.list.items.length, 30, reason: 'the list stays while it reloads');

      hold.complete();
      expect(await reloading, isNull);
      expect(history.list.refreshing, isFalse);
      expect(history.list.items.first.aid, 99);
      expect(history.list.items.length, 20, reason: 'starts over from the first page');
      expect(history.list.phase, isNot(PagedPhase.ended));
    });

    test('a failed refresh keeps the rows and hands back words for a toast', () async {
      api.historyItems = historyRows(5, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      api.failures['history'] = const BiliError.http(500);
      final message = await history.list.refresh();
      expect(message, isNotNull);
      expect(history.list.items.length, 5);
      expect(history.list.error, isNull);
    });

    test('a load more still running cannot append to the reloaded list', () async {
      api.historyItems = historyRows(25, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      final hold = Completer<void>();
      api.holds['history'] = hold;
      final more = history.list.loadMore();
      await Future<void>.delayed(Duration.zero);
      api.holds.remove('history');
      // The reload's call waits behind the one out.
      final reloading = history.list.refresh();
      hold.complete();
      await more;
      await reloading;
      expect(history.list.items.length, 20);
    });

    test('a reload of pages that only repeat keeps the rows shown and where they page on from', () async {
      final rows = historyRows(3, from: wall(18, 22, 0));
      const shownEnd = HistoryCursor(max: 3, viewAt: 1);
      final api = _PagedApi([
        HistoryPage(items: rows, next: shownEnd),
        for (var i = 2; i <= 4; i++)
          HistoryPage(
            items: [rows.first],
            next: HistoryCursor(max: 1, viewAt: i),
          ),
      ]);
      final history = HistoryModel(
        api: api,
        isLoggedIn: () => true,
        logger: Logger(session: 'test'),
      );
      await history.list.start();
      await history.delete(rows.first);
      expect(await history.list.refresh(), isNotNull, reason: 'words for a toast');
      expect(history.list.error, isNull);
      expect(history.list.items.map((item) => item.aid), [2, 3]);

      await history.list.loadMore();
      expect(api.afters.last, shownEnd);
    });

    test(
      'a reload of pages that only repeat rows deleted from a list now empty pages on from the last repeat',
      () async {
        final rows = historyRows(2, from: wall(18, 22, 0));
        const lastRepeat = HistoryCursor(max: 2, viewAt: 4);
        final api = _PagedApi([
          HistoryPage(items: rows, next: const HistoryCursor(max: 2, viewAt: 1)),
          for (var i = 2; i <= 4; i++)
            HistoryPage(
              items: rows,
              next: HistoryCursor(max: 2, viewAt: i),
            ),
          HistoryPage(items: [historyItem(3, viewAt: wall(17, 8, 0))], next: null),
        ]);
        final memory = MemorySink();
        final history = HistoryModel(
          api: api,
          isLoggedIn: () => true,
          logger: Logger(session: 'test')..add(memory),
        );
        await history.list.start();
        for (final row in rows) {
          await history.delete(row);
        }
        expect(history.list.items, isEmpty);

        expect(await history.list.refresh(), isNull, reason: 'no rows, so the error shows on the page, not as a toast');
        expect(history.list.error, isNotNull);
        expect(history.list.phase, isNot(PagedPhase.ended));
        expect(history.list.canLoadMore, isFalse);
        expect(memory.events.last.f['error']?.toJson(), 'pages repeat listed rows');

        await history.list.retry();
        expect(api.afters.last, lastRepeat);
        expect(history.list.error, isNull);
        expect(history.list.items.map((item) => item.aid), [3]);
        expect(history.list.phase, PagedPhase.ended);
      },
    );
  });

  group('login', () {
    test('logged out shows the login state without asking Bilibili', () async {
      loggedIn = false;
      final history = model();
      await history.list.start();
      expect(history.list.phase, PagedPhase.needsLogin);
      expect(api.calls, isEmpty);
    });

    test('-101 turns into the login state, and a reload after logging in loads the list', () async {
      api.historyItems = historyRows(3, from: wall(18, 22, 0));
      api.failures['history'] = const BiliError.api(code: -101, message: '账号未登录');
      final history = model();
      await history.list.start();
      expect(history.list.phase, PagedPhase.needsLogin);
      expect(history.list.error, isNull);
      expect(history.list.canLoadMore, isFalse);

      api.failures.remove('history');
      await history.list.refresh();
      expect(history.list.phase, isNot(PagedPhase.needsLogin));
      expect(history.list.items.length, 3);
    });

    test('signing out drops the rows, a page still loading, and a late answer to a delete', () async {
      api.historyItems = historyRows(25, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      final pageHold = Completer<void>();
      api.holds['history'] = pageHold;
      final more = history.list.loadMore();
      final deleteHold = Completer<void>();
      api.holds['deleteHistory'] = deleteHold;
      final deleting = history.delete(history.list.items.first);
      await Future<void>.delayed(Duration.zero);

      history.signOut();
      expect(history.list.items, isEmpty);
      expect(history.list.phase, PagedPhase.needsLogin);

      api.failures['deleteHistory'] = const BiliError.http(500);
      deleteHold.complete();
      pageHold.complete();
      expect(await deleting, isNull, reason: 'no toast for the account that left');
      await more;
      expect(history.list.items, isEmpty);
      expect(history.list.phase, PagedPhase.needsLogin);
    });
  });

  group('rows', () {
    test('a row resumes where it was left, a finished one from the start', () {
      final watching = HistoryModel.route(historyItem(1, viewAt: 0, progress: 158));
      expect(watching.bvid, 'BV1test1');
      expect(watching.cid, 1001);
      expect(watching.start, 158);
      expect(HistoryModel.route(historyItem(2, viewAt: 0, progress: -1)).start, 0);
    });

    test('the cover shows the time watched, hours as hh:mm:ss, or 已看完', () {
      expect(HistoryModel.progressLabel(historyItem(1, viewAt: 0, progress: 2, duration: 447)), '00:02/07:27');
      expect(HistoryModel.progressLabel(historyItem(1, viewAt: 0, progress: 6, duration: 13230)), '00:06/03:40:30');
      expect(HistoryModel.progressLabel(historyItem(1, viewAt: 0, progress: -1, duration: 600)), '已看完');
      expect(
        HistoryModel.progressFraction(historyItem(1, viewAt: 0, progress: 26, duration: 193)),
        closeTo(0.1347, 0.001),
      );
      expect(HistoryModel.progressFraction(historyItem(1, viewAt: 0, progress: -1)), 1);
      expect(HistoryModel.progressFraction(historyItem(1, viewAt: 0, progress: 5, duration: 0)), 0);
    });

    test('分享 hands out the video page on the web', () {
      expect(HistoryModel.shareLink(historyItem(7, viewAt: 0)).toString(), 'https://www.bilibili.com/video/BV1test7');
    });
  });

  group('delete', () {
    test('takes the row off at once and deletes it on the server', () async {
      api.historyItems = historyRows(3, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      final hold = Completer<void>();
      api.holds['deleteHistory'] = hold;
      final deleting = history.delete(history.list.items[1]);
      expect(history.list.items.map((item) => item.aid), [1, 3]);
      hold.complete();
      expect(await deleting, isNull);
      expect(api.calls.last, 'deleteHistory aid=2');
      expect(history.list.items.map((item) => item.aid), [1, 3]);
    });

    test('a failed delete puts the row back where it was and says so', () async {
      api.historyItems = historyRows(3, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      api.failures['deleteHistory'] = const BiliError.api(code: -111, message: 'csrf 校验失败');
      final hold = Completer<void>();
      api.holds['deleteHistory'] = hold;
      final deleting = history.delete(history.list.items[1]);
      expect(history.list.items.map((item) => item.aid), [1, 3]);
      hold.complete();
      expect(await deleting, HistoryModel.deleteFailed);
      expect(history.list.items.map((item) => item.aid), [1, 2, 3]);
    });

    test('a refresh and delete that both fail leave the last history row visible', () async {
      final rows = historyRows(1, from: wall(18, 22, 0));
      api.historyItems = rows;
      final history = model();
      await history.list.start();
      await history.list.loadMore();

      final refreshHold = Completer<void>();
      final deleteHold = Completer<void>();
      api.holds['history'] = refreshHold;
      api.holds['deleteHistory'] = deleteHold;
      final refreshing = history.list.refresh();
      final deleting = history.delete(history.list.items.single);
      expect(history.list.items, isEmpty);

      api.failures['history'] = const BiliError.http(500);
      refreshHold.complete();
      expect(await refreshing, isNull);
      expect(history.list.phase, PagedPhase.firstFailed);
      api.failures['deleteHistory'] = const BiliError.http(500);
      deleteHold.complete();
      expect(await deleting, HistoryModel.deleteFailed);
      expect(history.list.items, rows);
      expect(history.list.moreError, isNotNull);

      api.failures.remove('history');
      api.historyItems = [historyItem(2, viewAt: wall(18, 22, 1)), ...rows];
      await history.list.retry();
      expect(history.list.items.map((item) => item.aid), [2, 1]);
    });

    test('two refused deletes go back in time order, whichever answers first', () async {
      api.historyItems = historyRows(4, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      final hold = Completer<void>();
      api.holds['deleteHistory'] = hold;
      final third = history.delete(history.list.items[2]);
      final first = history.delete(history.list.items[0]);
      expect(history.list.items.map((item) => item.aid), [2, 4]);
      api.failures['deleteHistory'] = const BiliError.http(500);
      hold.complete();
      expect(await third, HistoryModel.deleteFailed);
      expect(await first, HistoryModel.deleteFailed);
      expect(history.list.items.map((item) => item.aid), [1, 2, 3, 4]);
    });

    test('a delete refused after a pull brought newer rows goes back by the time it was watched', () async {
      api.historyItems = historyRows(3, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      final hold = Completer<void>();
      api.holds['deleteHistory'] = hold;
      final deleting = history.delete(history.list.items[1]);

      api.historyItems = [
        historyItem(11, viewAt: wall(19, 0, 2)),
        historyItem(10, viewAt: wall(19, 0, 1)),
        ...api.historyItems,
      ];
      expect(await history.list.refresh(), isNull);
      expect(history.list.items.map((item) => item.aid), [11, 10, 1, 3]);

      api.failures['deleteHistory'] = const BiliError.http(500);
      hold.complete();
      expect(await deleting, HistoryModel.deleteFailed);
      expect(history.list.items.map((item) => item.aid), [11, 10, 1, 2, 3]);
    });

    test('a -101 answer turns the page to its login state without a toast', () async {
      api.historyItems = historyRows(3, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      api.failures['deleteHistory'] = const BiliError.api(code: -101, message: '账号未登录');
      expect(await history.delete(history.list.items[1]), isNull);
      expect(history.list.phase, PagedPhase.needsLogin);
      expect(history.list.items, isEmpty);
    });

    test('after a -101, another delete failing late neither toasts nor puts its row back', () async {
      api.historyItems = historyRows(3, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      final hold = Completer<void>();
      api.holds['deleteHistory'] = hold;
      final first = history.delete(history.list.items[0]);
      await Future<void>.delayed(Duration.zero);
      api.holds.remove('deleteHistory');
      api.failures['deleteHistory'] = const BiliError.api(code: -101, message: '账号未登录');
      expect(await history.delete(history.list.items[1]), isNull);
      expect(history.list.phase, PagedPhase.needsLogin);

      api.failures['deleteHistory'] = const BiliError.http(500);
      hold.complete();
      expect(await first, isNull);
      expect(history.list.items, isEmpty);
      expect(history.list.phase, PagedPhase.needsLogin);
    });

    test('a deleted row does not come back with a later page', () async {
      final rows = historyRows(2, from: wall(18, 22, 0));
      final pages = [
        HistoryPage(items: rows, next: const HistoryCursor(max: 2, viewAt: 1)),
        HistoryPage(
          items: [
            rows[1],
            historyItem(3, viewAt: wall(17, 8, 0)),
          ],
          next: null,
        ),
      ];
      final api = _PagedApi(pages);
      final history = HistoryModel(
        api: api,
        isLoggedIn: () => true,
        logger: Logger(session: 'test'),
      );
      await history.list.start();
      await history.delete(rows[1]);
      await history.list.loadMore();
      expect(history.list.items.map((item) => item.aid), [1, 3]);
    });

    test('a row deleted while a load more is out stays gone', () async {
      api.historyItems = historyRows(25, from: wall(18, 22, 0));
      final history = model();
      await history.list.start();
      final hold = Completer<void>();
      api.holds['history'] = hold;
      final more = history.list.loadMore();
      await Future<void>.delayed(Duration.zero);
      expect(await history.delete(history.list.items[1]), isNull);
      hold.complete();
      await more;
      expect(history.list.items.map((item) => item.aid), [1, for (var i = 3; i <= 25; i++) i]);
    });
  });

  test('the --fake-account demo has two pages over 今天, 昨天 and 更早', () async {
    final demo = FakePageApi.demo(now: DateTime(2026, 10, 19, 9, 8))..delay = Duration.zero;
    final history = HistoryModel(
      api: demo,
      isLoggedIn: () => true,
      now: () => DateTime(2026, 10, 19, 9, 8),
      logger: Logger(session: 'test'),
    );
    await history.list.start();
    expect(history.list.items.length, 20);
    await history.list.loadMore();
    await history.list.loadMore();
    expect(history.list.phase, PagedPhase.ended);
    expect(history.list.items.length, 30);
    expect([for (final section in history.sections) section.title], ['今天', '昨天', '更早']);
    expect(history.list.items.where((item) => item.progress < 0).length, 1);
    expect(history.list.items.map((item) => item.deviceKind).toSet(), {HistoryDeviceKind.phone, HistoryDeviceKind.pc});
    expect(history.list.items.every((item) => item.cover.isEmpty), isTrue, reason: 'no real covers are fetched');
  });
}

/// Answers [pages] in turn, whatever the cursor, and keeps the cursors it was asked after.
class _PagedApi extends FakePageApi {
  _PagedApi(this.pages);

  final List<HistoryPage> pages;
  final List<HistoryCursor?> afters = [];
  var _next = 0;

  @override
  Future<HistoryPage> history({HistoryCursor? after}) async {
    afters.add(after);
    return _next < pages.length ? pages[_next++] : const HistoryPage(items: [], next: null);
  }

  @override
  Future<void> deleteHistory(HistoryItem item) async {}
}

/// A transport error whose words end with the request's address, as package:http's do.
final class _AddressError implements Exception {
  @override
  String toString() => 'ClientException: Connection reset, uri=https://api.example.invalid/history?max=1';
}
