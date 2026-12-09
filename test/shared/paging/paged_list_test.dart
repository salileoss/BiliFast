import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bilifast/shared/paging/paged_list.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bilifast/shared/request_failure.dart';

typedef Row = ({int id, String title});

Row row(int id, [String title = '']) => (id: id, title: title);

/// Pages answered by hand, in the order they were asked.
class FakePages {
  final asked = <Object?>[];
  final _pending = <Completer<PageChunk<Row>>>[];
  var out = 0;
  var mostOut = 0;

  Future<PageChunk<Row>> fetch(Object? after) {
    asked.add(after);
    out += 1;
    if (out > mostOut) mostOut = out;
    final answer = Completer<PageChunk<Row>>();
    _pending.add(answer);
    return answer.future.whenComplete(() => out -= 1);
  }

  Future<void> answer(List<int> ids, {Object? next}) async {
    await pumpEventQueue();
    _pending.removeAt(0).complete(PageChunk([for (final id in ids) row(id)], next: next));
    await pumpEventQueue();
  }

  Future<void> fail(Object error) async {
    await pumpEventQueue();
    _pending.removeAt(0).completeError(error);
    await pumpEventQueue();
  }
}

/// A transport error whose text carries the request's address, as package:http's do.
class LeakyError implements Exception {
  @override
  String toString() => 'ClientException: closed, uri=https://example.invalid/x?pn=2';
}

class Events implements LogSink {
  final events = <LogEvent>[];

  @override
  void receive(LogEvent event) => events.add(event);

  List<Map<String, Object>> get warnings => [
    for (final event in events)
      if (event.level == LogLevel.warn) {for (final MapEntry(:key, :value) in event.f.entries) key: value.toJson()},
  ];
}

const loginError = BiliAPIError(code: -101, message: 'account not logged in');
const serverError = BiliHTTPError(500);

void main() {
  late FakePages pages;
  late Logger logger;
  late Events events;

  setUp(() {
    pages = FakePages();
    logger = Logger(session: 'test');
    events = Events();
    logger.add(events);
  });

  PagedList<Row> paged({
    int emptyPagesAllowed = 1,
    bool Function()? isLoggedIn,
    PagedCalls? calls,
    String name = 'test list',
  }) => PagedList<Row>(
    name: name,
    fetch: pages.fetch,
    idOf: (row) => row.id,
    calls: calls,
    emptyPagesAllowed: emptyPagesAllowed,
    isLoggedIn: isLoggedIn,
    logger: logger,
  );

  List<int> ids(PagedList<Row> list) => [for (final row in list.items) row.id];

  /// A list showing [first], with the next page at 'b'.
  Future<PagedList<Row>> showing(List<int> first, {int emptyPagesAllowed = 1, Object? next = 'b'}) async {
    final list = paged(emptyPagesAllowed: emptyPagesAllowed);
    unawaited(list.start());
    await pages.answer(first, next: next);
    return list;
  }

  group('the first page', () {
    test('start asks once, in loadingFirst, then shows the rows', () async {
      final list = paged();
      expect(list.phase, PagedPhase.idle);
      unawaited(list.start());
      await pumpEventQueue();
      expect(list.phase, PagedPhase.loadingFirst);
      expect(list.loaded, isFalse);
      unawaited(list.start());
      await pumpEventQueue();
      expect(pages.asked, [null]);

      await pages.answer([1, 2], next: 'b');
      expect(ids(list), [1, 2]);
      expect(list.phase, PagedPhase.ready);
      expect(list.loaded, isTrue);
      expect(list.canLoadMore, isTrue);

      await list.start();
      expect(pages.asked, [null]);
    });

    test('logged out, start shows needsLogin without asking', () async {
      final list = paged(isLoggedIn: () => false);
      var notified = 0;
      list.addListener(() => notified += 1);
      await list.start();
      expect(list.phase, PagedPhase.needsLogin);
      expect(pages.asked, isEmpty);
      expect(notified, 1);
    });

    test('a first page with no rows and no next is the empty list', () async {
      final list = await showing([], next: null);
      expect(list.phase, PagedPhase.ended);
      expect(list.items, isEmpty);
      expect(list.loaded, isTrue);
    });

    test('a page with no next ends the list at once', () async {
      final list = await showing([1], next: null);
      expect(list.phase, PagedPhase.ended);
      await list.loadMore();
      await pumpEventQueue();
      expect(pages.asked, [null]);
    });
  });

  group('load more', () {
    test('asks the next page only when canLoadMore, in loadingMore', () async {
      final list = paged();
      unawaited(list.start());
      await list.loadMore();
      await pumpEventQueue();
      expect(pages.asked, [null]);

      await pages.answer([1, 2], next: 'b');
      unawaited(list.loadMore());
      await pumpEventQueue();
      expect(list.phase, PagedPhase.loadingMore);
      expect(list.canLoadMore, isFalse);
      unawaited(list.loadMore());
      await pumpEventQueue();
      expect(pages.asked, [null, 'b']);

      await pages.answer([3], next: 'c');
      expect(ids(list), [1, 2, 3]);
      expect(list.phase, PagedPhase.ready);
    });

    test('drops rows already listed, and repeats within a page', () async {
      final list = await showing([1, 2]);
      unawaited(list.loadMore());
      await pages.answer([2, 3, 3, 4], next: 'c');
      expect(ids(list), [1, 2, 3, 4]);
    });

    test('a page that adds nothing yet points on stops for 重试 by default, and nothing asks by itself', () async {
      final list = await showing([1, 2]);
      unawaited(list.loadMore());
      await pages.answer([1, 2], next: 'c');
      expect(list.phase, PagedPhase.moreFailed);
      expect(list.error, requestFailureMessage(StateError('')));
      expect(list.moreError, list.error);
      expect(ids(list), [1, 2]);
      await list.loadMore();
      await pumpEventQueue();
      expect(pages.asked, [null, 'b']);

      unawaited(list.retry());
      await pumpEventQueue();
      expect(pages.asked, [null, 'b', 'c']);
      await pages.answer([3], next: 'd');
      expect(ids(list), [1, 2, 3]);
      expect(list.phase, PagedPhase.ready);
    });

    test('a page that adds nothing and has no next still ends the list', () async {
      final list = await showing([1, 2]);
      unawaited(list.loadMore());
      await pages.answer([1, 2], next: null);
      expect(list.phase, PagedPhase.ended);
      expect(list.error, isNull);
    });

    test(
      'three pages in a row that repeat rows stop with emptyPagesAllowed 3; 重试 asks on with the count started again',
      () async {
        final list = await showing([1, 2], emptyPagesAllowed: 3);
        unawaited(list.loadMore());
        await pages.answer([1], next: 'c');
        expect(list.phase, PagedPhase.loadingMore);
        await pages.answer([2], next: 'd');
        expect(list.phase, PagedPhase.loadingMore);
        await pages.answer([1, 2], next: 'e');
        expect(list.phase, PagedPhase.moreFailed);
        expect(ids(list), [1, 2]);
        expect(pages.asked, [null, 'b', 'c', 'd']);

        await list.loadMore();
        await pumpEventQueue();
        expect(pages.asked, [null, 'b', 'c', 'd'], reason: 'only 重试 asks again');

        unawaited(list.retry());
        await pages.answer([1], next: 'f');
        await pages.answer([2], next: 'g');
        expect(list.phase, PagedPhase.loadingMore, reason: 'two pages that add nothing, of three allowed');
        await pages.answer([3], next: 'h');
        expect(pages.asked, [null, 'b', 'c', 'd', 'e', 'f', 'g']);
        expect(ids(list), [1, 2, 3]);
        expect(list.phase, PagedPhase.ready);
      },
    );

    test('pages that only repeat rows log a reason with no error text', () async {
      final list = paged(name: 'replies');
      unawaited(list.start());
      await pages.answer([1], next: 'b');
      unawaited(list.loadMore());
      await pages.answer([1], next: 'c');
      expect(events.warnings, [
        {'list': 'replies', 'page': 'later', 'error': 'pages repeat listed rows'},
      ]);
    });

    test('a first page that adds nothing yet points on is firstFailed, and 重试 asks on from there', () async {
      final list = await showing([], next: 'b');
      expect(list.phase, PagedPhase.firstFailed);
      expect(list.error, requestFailureMessage(StateError('')));
      expect(list.loaded, isFalse);

      unawaited(list.retry());
      await pumpEventQueue();
      expect(list.phase, PagedPhase.loadingFirst);
      expect(pages.asked, [null, 'b']);
      await pages.answer([1], next: 'c');
      expect(ids(list), [1]);
      expect(list.phase, PagedPhase.ready);
    });

    test('a pull whose pages only repeat rows keeps the rows and returns the words', () async {
      final list = await showing([1, 2]);
      list.remove(2);
      final refreshed = list.refresh();
      await pages.answer([2], next: 'c');
      expect(await refreshed, requestFailureMessage(StateError('')));
      expect(ids(list), [1]);
      expect(list.phase, PagedPhase.ready);
      expect(list.refreshing, isFalse);
    });

    test('a page that adds a row starts the count again', () async {
      final list = await showing([1], emptyPagesAllowed: 2);
      unawaited(list.loadMore());
      await pages.answer([1], next: 'c');
      await pages.answer([2], next: 'd');
      expect(list.phase, PagedPhase.ready);
      unawaited(list.loadMore());
      await pages.answer([2], next: 'e');
      expect(list.phase, PagedPhase.loadingMore);
      await pages.answer([3], next: 'f');
      expect(list.phase, PagedPhase.ready);
      expect(ids(list), [1, 2, 3]);
    });

    test('the count of pages that added nothing carries over a failed page and its 重试', () async {
      final list = await showing([1], emptyPagesAllowed: 2);
      unawaited(list.loadMore());
      await pages.answer([1], next: 'c');
      await pages.fail(serverError);
      expect(list.phase, PagedPhase.moreFailed);
      unawaited(list.retry());
      await pages.answer([1], next: 'd');
      expect(pages.asked, [null, 'b', 'c', 'c']);
      expect(list.phase, PagedPhase.moreFailed, reason: 'the second page in a row that added nothing');
    });
  });

  group('one call at a time', () {
    test('two lists sharing one PagedCalls never have calls out at once', () async {
      final calls = PagedCalls();
      final a = paged(calls: calls, name: 'a');
      final b = paged(calls: calls, name: 'b');
      unawaited(a.start());
      unawaited(b.start());
      await pumpEventQueue();
      expect(pages.out, 1);
      await pages.answer([1], next: 'a2');
      expect(pages.out, 1);
      await pages.answer([11], next: 'b2');
      expect(ids(a), [1]);
      expect(ids(b), [11]);

      unawaited(a.loadMore());
      unawaited(b.loadMore());
      await pumpEventQueue();
      expect(pages.out, 1);
      await pages.answer([2], next: 'a3');
      await pages.answer([12], next: 'b3');
      expect(ids(a), [1, 2]);
      expect(ids(b), [11, 12]);

      unawaited(b.refresh());
      unawaited(a.refresh());
      await pages.answer([15], next: 'b9');
      await pages.answer([5], next: 'a9');
      expect(pages.asked, [null, null, 'a2', 'b2', null, null]);
      expect(ids(a), [5]);
      expect(ids(b), [15]);
      expect(pages.mostOut, 1);
    });

    test('a refresh waits for the load more already out, which then lands nowhere', () async {
      final list = await showing([1, 2]);
      unawaited(list.loadMore());
      await pumpEventQueue();
      unawaited(list.refresh());
      await pumpEventQueue();
      expect(pages.out, 1);
      expect(list.phase, PagedPhase.ready);
      expect(list.refreshing, isTrue);

      await pages.answer([3], next: 'c');
      expect(ids(list), [1, 2]);
      expect(pages.asked, [null, 'b', null]);
      await pages.answer([7, 8], next: 'x');
      expect(ids(list), [7, 8]);
      expect(pages.mostOut, 1);
    });

    test('a call queued behind one a reset made pointless is never sent', () async {
      final calls = PagedCalls();
      final a = paged(calls: calls, name: 'a');
      final b = paged(calls: calls, name: 'b');
      unawaited(a.start());
      unawaited(b.start());
      await pumpEventQueue();
      b.reset();
      await pages.answer([1], next: null);
      await pumpEventQueue();
      expect(pages.asked, [null]);
      expect(b.phase, PagedPhase.idle);
    });
  });

  group('refresh', () {
    test("a refresh's answer replaces the rows only after it lands", () async {
      final list = await showing([1, 2]);
      final refreshed = list.refresh();
      await pumpEventQueue();
      expect(list.refreshing, isTrue);
      expect(list.phase, PagedPhase.ready);
      expect(ids(list), [1, 2]);
      expect(list.canLoadMore, isFalse);

      await pages.answer([5, 6], next: 'z');
      expect(await refreshed, isNull);
      expect(ids(list), [5, 6]);
      expect(list.refreshing, isFalse);
      expect(list.phase, PagedPhase.ready);
      expect(pages.asked, [null, null]);
    });

    test('the phase holds while a pull is out', () async {
      final list = await showing([1]);
      unawaited(list.loadMore());
      await pages.fail(serverError);
      final error = list.error;
      unawaited(list.refresh());
      await pumpEventQueue();
      expect(list.phase, PagedPhase.moreFailed);
      expect(list.error, error);
      await list.retry();
      await pumpEventQueue();
      expect(pages.asked, [null, 'b', null]);

      await pages.answer([4], next: null);
      expect(list.phase, PagedPhase.ended);
      expect(list.error, isNull);
      expect(ids(list), [4]);
    });

    test('failing over rows keeps them and the phase, and returns the words', () async {
      final list = await showing([1, 2], next: null);
      final refreshed = list.refresh();
      await pages.fail(serverError);
      expect(await refreshed, requestFailureMessage(serverError));
      expect(ids(list), [1, 2]);
      expect(list.phase, PagedPhase.ended);
      expect(list.error, isNull);
      expect(list.refreshing, isFalse);
    });

    test('failing with no rows shows firstFailed and returns null', () async {
      final list = await showing([], next: null);
      final refreshed = list.refresh();
      await pumpEventQueue();
      expect(list.phase, PagedPhase.ended);
      await pages.fail(serverError);
      expect(await refreshed, isNull);
      expect(list.phase, PagedPhase.firstFailed);
      expect(list.error, requestFailureMessage(serverError));
      expect(list.refreshing, isFalse);
    });

    test('from needsLogin it asks again only once isLoggedIn says yes', () async {
      var loggedIn = false;
      final list = paged(isLoggedIn: () => loggedIn);
      await list.start();
      expect(await list.refresh(), isNull);
      expect(list.phase, PagedPhase.needsLogin);
      expect(pages.asked, isEmpty);

      loggedIn = true;
      unawaited(list.refresh());
      await pumpEventQueue();
      expect(list.phase, PagedPhase.loadingFirst);
      expect(list.refreshing, isFalse);
      await pages.answer([1], next: 'b');
      expect(list.phase, PagedPhase.ready);
      expect(ids(list), [1]);
    });

    test("a pull during the first page's loading waits for it instead of asking again", () async {
      final list = paged();
      unawaited(list.start());
      await pumpEventQueue();
      var pulled = false;
      unawaited(list.refresh().then((words) => pulled = words == null));
      await pumpEventQueue();
      expect(pages.asked, [null]);
      expect(list.refreshing, isFalse);
      expect(pulled, isFalse);

      await pages.answer([1], next: 'b');
      expect(pulled, isTrue);
      expect(ids(list), [1]);
      expect(pages.asked, [null]);
    });

    test('a refresh overtaken by another lands nowhere', () async {
      final list = await showing([1]);
      unawaited(list.refresh());
      await pumpEventQueue();
      final second = list.refresh();
      await pages.answer([2], next: 'x');
      expect(ids(list), [1]);
      expect(list.refreshing, isTrue);
      await pages.answer([3], next: 'y');
      expect(await second, isNull);
      expect(ids(list), [3]);
      expect(list.refreshing, isFalse);
    });
  });

  group('retry', () {
    test('after firstFailed asks the first page again, in loadingFirst', () async {
      final list = paged();
      unawaited(list.start());
      await pages.fail(serverError);
      expect(list.phase, PagedPhase.firstFailed);
      expect(list.error, requestFailureMessage(serverError));

      unawaited(list.retry());
      await pumpEventQueue();
      expect(list.phase, PagedPhase.loadingFirst);
      expect(list.error, isNull);
      expect(pages.asked, [null, null]);
      await pages.answer([1], next: 'b');
      expect(list.phase, PagedPhase.ready);
    });

    test('after moreFailed asks the next page again, and load more waits for it', () async {
      final list = await showing([1]);
      unawaited(list.loadMore());
      await pages.fail(serverError);
      expect(list.phase, PagedPhase.moreFailed);
      expect(list.canLoadMore, isFalse);
      await list.loadMore();
      await pumpEventQueue();
      expect(pages.asked, [null, 'b']);

      unawaited(list.retry());
      await pumpEventQueue();
      expect(list.phase, PagedPhase.loadingMore);
      expect(pages.asked, [null, 'b', 'b']);
      await pages.answer([2], next: 'c');
      expect(ids(list), [1, 2]);
      expect(list.phase, PagedPhase.ready);
    });

    test('asks nothing in any other phase', () async {
      final list = await showing([1]);
      await list.retry();
      await pumpEventQueue();
      expect(pages.asked, [null]);
    });
  });

  group('failures', () {
    test('words from requestFailureMessage; the log has the kind, the list and the page, never the text', () async {
      final list = paged(name: 'dynamics');
      unawaited(list.start());
      await pages.fail(LeakyError());
      expect(list.error, requestFailureMessage(LeakyError()));

      unawaited(list.retry());
      await pages.answer([1], next: 'b');
      unawaited(list.loadMore());
      await pages.fail(const BiliAPIError(code: -352, message: 'risk control'));
      expect(list.phase, PagedPhase.moreFailed);

      expect(events.warnings, [
        {'list': 'dynamics', 'page': 'first', 'error': 'LeakyError'},
        {'list': 'dynamics', 'page': 'later', 'error': 'BiliAPIError', 'code': -352},
      ]);
      final logged = events.events.map((event) => event.encode()).join('\n');
      expect(logged, isNot(contains('example.invalid')));
      expect(logged, isNot(contains('risk control')));
    });

    test('-101 on the first page gives needsLogin, and a refresh after logging in asks again', () async {
      var loggedIn = true;
      final list = paged(isLoggedIn: () => loggedIn);
      unawaited(list.start());
      await pages.fail(loginError);
      expect(list.phase, PagedPhase.needsLogin);
      expect(list.error, isNull);
      await list.retry();
      loggedIn = false;
      await list.refresh();
      await pumpEventQueue();
      expect(pages.asked, [null]);
      expect(list.phase, PagedPhase.needsLogin);

      loggedIn = true;
      unawaited(list.refresh());
      await pages.answer([1], next: 'b');
      expect(pages.asked, [null, null]);
      expect(list.phase, PagedPhase.ready);
    });

    test('-101 on a later page gives needsLogin with the rows cleared, and a refresh asks again', () async {
      final list = await showing([1, 2]);
      unawaited(list.loadMore());
      await pages.fail(loginError);
      expect(list.phase, PagedPhase.needsLogin);
      expect(list.items, isEmpty);
      expect(list.error, isNull);
      await list.retry();
      await list.loadMore();
      await pumpEventQueue();
      expect(pages.asked, [null, 'b']);

      unawaited(list.refresh());
      await pages.answer([3], next: 'c');
      expect(pages.asked, [null, 'b', null]);
      expect(ids(list), [3]);
    });

    test('-101 on a refresh over rows clears them and returns nothing for a toast', () async {
      final list = await showing([1, 2]);
      final refreshed = list.refresh();
      await pages.fail(loginError);
      expect(await refreshed, isNull);
      expect(list.phase, PagedPhase.needsLogin);
      expect(list.items, isEmpty);
      expect(list.refreshing, isFalse);
    });
  });

  group('answers that land late', () {
    test('after reset, nothing changes and nothing is kept', () async {
      final list = paged();
      unawaited(list.start());
      await pumpEventQueue();
      list.reset();
      expect(list.phase, PagedPhase.idle);
      var notified = 0;
      list.addListener(() => notified += 1);
      await pages.answer([1], next: 'b');
      expect(list.phase, PagedPhase.idle);
      expect(list.items, isEmpty);
      expect(notified, 0);

      unawaited(list.start());
      await pages.answer([2], next: null);
      expect(ids(list), [2]);
    });

    test('after signOut, nothing changes and needsLogin holds until refresh', () async {
      final list = await showing([1, 2]);
      unawaited(list.loadMore());
      await pumpEventQueue();
      list.signOut();
      expect(list.phase, PagedPhase.needsLogin);
      expect(list.items, isEmpty);
      await pages.answer([3], next: 'c');
      expect(list.phase, PagedPhase.needsLogin);
      expect(list.items, isEmpty);

      await list.start();
      await list.loadMore();
      await list.retry();
      await pumpEventQueue();
      expect(pages.asked, [null, 'b']);

      unawaited(list.refresh());
      await pages.answer([4], next: null);
      expect(ids(list), [4]);
      expect(list.phase, PagedPhase.ended);
    });

    test('after dispose, nothing changes and no one is told', () async {
      final list = await showing([1]);
      var notified = 0;
      list.addListener(() => notified += 1);
      unawaited(list.loadMore());
      await pumpEventQueue();
      notified = 0;
      final undo = list.remove(1);
      notified = 0;
      list.dispose();
      await pages.answer([2], next: 'c');
      undo();
      list.update(1, (row) => row);
      expect(ids(list), isEmpty);
      expect(notified, 0);
    });

    test('a failure after dispose changes nothing', () async {
      final list = paged();
      unawaited(list.start());
      await pumpEventQueue();
      list.dispose();
      await pages.fail(serverError);
      expect(list.phase, PagedPhase.loadingFirst);
      expect(list.error, isNull);
    });
  });

  group('remove and update', () {
    test('a row removed while a load more is out does not come back with that page', () async {
      final list = await showing([1, 2]);
      unawaited(list.loadMore());
      await pumpEventQueue();
      list.remove(2);
      expect(ids(list), [1]);
      await pages.answer([2, 3], next: 'c');
      expect(ids(list), [1, 3]);
    });

    test("a removed row stays out of a refresh's answer until its callback runs", () async {
      final list = await showing([1, 2, 3]);
      final undo = list.remove(2);
      unawaited(list.refresh());
      await pages.answer([1, 2, 3], next: 'b');
      expect(ids(list), [1, 3]);

      undo();
      expect(ids(list), [1, 2, 3]);
      unawaited(list.refresh());
      await pages.answer([1, 2, 3], next: 'b');
      expect(ids(list), [1, 2, 3]);
    });

    test('a refused removal goes back where it was', () async {
      final list = await showing([1, 2, 3]);
      var notified = 0;
      list.addListener(() => notified += 1);
      final undo = list.remove(2);
      expect(ids(list), [1, 3]);
      expect(notified, 1);
      undo();
      expect(ids(list), [1, 2, 3]);
      expect(notified, 2);
      undo();
      expect(ids(list), [1, 2, 3]);
      expect(notified, 2);
    });

    test('a row goes back at its old index clamped to the rows there are now', () async {
      final list = await showing([1, 2, 3]);
      final undo = list.remove(3);
      unawaited(list.refresh());
      await pages.answer([1], next: 'b');
      undo();
      expect(ids(list), [1, 3]);
    });

    test('backAt places the row among the rows there are when it goes back', () async {
      final list = await showing([1, 2, 3]);
      List<int>? given;
      final undo = list.remove(
        2,
        backAt: (item, rows) {
          given = [for (final row in rows) row.id];
          return rows.indexWhere((row) => row.id == 1) + 1;
        },
      );
      unawaited(list.refresh());
      await pages.answer([5, 1, 2, 3], next: 'b');
      expect(ids(list), [5, 1, 3]);

      undo();
      expect(given, [5, 1, 3]);
      expect(ids(list), [5, 1, 2, 3], reason: 'after 1, not at the index it had');
    });

    test('two removals of one row put it back once', () async {
      final list = await showing([1, 2]);
      final first = list.remove(2);
      final second = list.remove(2);
      first();
      second();
      expect(ids(list), [1, 2]);
    });

    test('reset and signOut forget removals, and their callbacks then do nothing', () async {
      final list = await showing([1, 2]);
      final undo = list.remove(2);
      list.reset();
      unawaited(list.start());
      await pages.answer([1, 2], next: 'b');
      expect(ids(list), [1, 2]);
      undo();
      expect(ids(list), [1, 2]);

      final undoAfter = list.remove(1);
      list.signOut();
      unawaited(list.refresh());
      await pages.answer([1, 2], next: 'b');
      expect(ids(list), [1, 2]);
      undoAfter();
      expect(ids(list), [1, 2]);
    });

    test('a row not listed yet is kept out of the pages that answer later', () async {
      final list = paged();
      unawaited(list.start());
      await pumpEventQueue();
      final undo = list.remove(5);
      await pages.answer([4, 5], next: 'b');
      expect(ids(list), [4]);
      undo();
      expect(ids(list), [4]);
    });

    test('update replaces one row in place', () async {
      final list = await showing([1, 2, 3]);
      var notified = 0;
      list.addListener(() => notified += 1);
      list.update(2, (row) => (id: row.id, title: 'changed'));
      expect(ids(list), [1, 2, 3]);
      expect(list.items[1].title, 'changed');
      expect(notified, 1);
      list.update(9, (row) => row);
      expect(notified, 1);
    });
  });

  group('notifications', () {
    test('only when something visible changed', () async {
      final list = paged(emptyPagesAllowed: 2);
      var notified = 0;
      list.addListener(() => notified += 1);
      list.reset();
      expect(notified, 0);

      unawaited(list.start());
      await pumpEventQueue();
      expect(notified, 1);
      await pages.answer([1], next: 'b');
      expect(notified, 2);

      unawaited(list.loadMore());
      await pumpEventQueue();
      expect(notified, 3);
      await pages.answer([1], next: 'c');
      expect(notified, 3);
      await pages.answer([2], next: 'd');
      expect(notified, 4);

      unawaited(list.refresh());
      await pumpEventQueue();
      expect(notified, 5);
      unawaited(list.refresh());
      await pumpEventQueue();
      expect(notified, 5);
      await pages.answer([9], next: 'x');
      expect(notified, 5);
      await pages.answer([9], next: 'x');
      expect(notified, 6);
    });
  });
}
