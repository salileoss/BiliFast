import 'dart:async';
import 'dart:typed_data';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bilifast/home/feed_model.dart';
import 'package:bilifast/shared/image_disk_cache.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import '../playback/fakes.dart';
import 'feed_fakes.dart';

import 'package:bilifast/shared/request_failure.dart';

/// Stands in for the iPhone's picture connection: records each request and answers it at once, or once [hold] does;
/// [error] is thrown in place of an answer.
final class _PictureHttp implements HTTPTransport {
  final sent = <HTTPRequest>[];
  Future<void>? hold;
  Object? error;

  @override
  Future<HTTPResponse> send(HTTPRequest request) async {
    sent.add(request);
    await hold;
    final failure = error;
    if (failure != null) throw failure;
    return HTTPResponse(status: 200, headers: const {}, body: Uint8List(0), finalURL: request.url);
  }
}

void main() {
  late FeedHttp http;
  late MemorySink logs;

  setUp(() {
    http = FeedHttp();
    logs = MemorySink();
  });

  FeedModel make() => FeedModel(
    client: BiliClient(
      transport: http,
      cookies: CookieJar(Canned.cookies),
      logger: Logger(session: 'test'),
    ),
    logger: Logger(session: 'test')..add(logs),
    minimumRefresh: Duration.zero,
  );

  List<String> bvids(FeedModel feed) => [for (final card in feed.cards) card.bvid];

  Matcher failedWith(String message) => isA<DislikeError>().having((error) => error.message, 'message', message);

  test('refresh asks for page 1, load more for the next, and a repeated video shows once', () async {
    http.pages[1] = [feedItem('BV1'), feedItem('BV2')];
    http.pages[2] = [
      feedItem('BV2'),
      feedItem('BV3'),
      {'goto': 'ad'},
    ];
    final feed = make();
    await feed.refresh();
    expect(bvids(feed), ['BV1', 'BV2']);
    await feed.loadMore();
    expect(bvids(feed), ['BV1', 'BV2', 'BV3']);
    expect(http.asked, [1, 2]);
  });

  test('a page that adds nothing is followed by up to two more', () async {
    http.pages[1] = [feedItem('BV1')];
    http.pages[2] = [feedItem('BV1')];
    http.pages[3] = [];
    http.pages[4] = [feedItem('BV4')];
    final feed = make();
    await feed.refresh();
    await feed.loadMore();
    expect(bvids(feed), ['BV1', 'BV4']);
    expect(http.asked, [1, 2, 3, 4]);

    http.asked.clear();
    await feed.loadMore();
    expect(http.asked, [5, 6, 7], reason: 'three empty pages, then it stops asking');
  });

  test('three pages that add nothing end the feed until 重试, which asks again', () async {
    http.pages[1] = [feedItem('BV1')];
    final feed = make();
    await feed.refresh();
    expect(feed.canLoadMore, isTrue);
    await feed.loadMore();
    expect(http.asked, [1, 2, 3, 4]);
    expect(feed.exhausted, isTrue);
    expect(feed.error, isNull);
    expect(feed.canLoadMore, isFalse, reason: 'endless scroll stops asking');

    http.pages[5] = [feedItem('BV5')];
    await feed.retry();
    expect(http.asked, [1, 2, 3, 4, 5]);
    expect(feed.exhausted, isFalse);
    expect(bvids(feed), ['BV1', 'BV5']);
    expect(feed.canLoadMore, isTrue);
  });

  test('a first page with no cards says so instead of loading forever', () async {
    final feed = make();
    expect(await feed.refresh(), isNull);
    expect(feed.loading, isFalse);
    expect(feed.cards, isEmpty);
    expect(feed.error, FeedModel.emptyMessage);
    expect(feed.canLoadMore, isFalse);

    http.pages[1] = [feedItem('BV1')];
    await feed.retry();
    expect(bvids(feed), ['BV1']);
    expect(feed.error, isNull);
    expect(http.asked, [1, 1], reason: 'with nothing shown, 重试 is page 1 again');
  });

  test('a refresh that fails with cards on screen keeps them and hands back why', () async {
    http.pages[1] = [feedItem('BV1')];
    final feed = make();
    await feed.refresh();
    http.failing.add(1);
    expect(await feed.refresh(), '网络请求失败（HTTP 500）');
    expect(bvids(feed), ['BV1']);
    expect(feed.error, isNull, reason: 'the footer has nothing to retry');
    expect(feed.canLoadMore, isTrue);

    http.failing.clear();
    http.pages[1] = [];
    expect(await feed.refresh(), FeedModel.emptyMessage);
    expect(bvids(feed), ['BV1']);
  });

  test('重试 after a failed load more asks for the same page again, not page 1', () async {
    http.pages[1] = [feedItem('BV1')];
    http.failing.add(2);
    final feed = make();
    await feed.refresh();
    await feed.loadMore();
    expect(feed.error, '网络请求失败（HTTP 500）');
    expect(feed.canLoadMore, isFalse);
    http.failing.clear();
    http.pages[2] = [feedItem('BV2')];
    await feed.retry();
    expect(http.asked, [1, 2, 2]);
    expect(bvids(feed), ['BV1', 'BV2']);
    expect(feed.error, isNull);
  });

  test('every page is logged with its index, how many came and how many were new', () async {
    http.pages[1] = [feedItem('BV1'), feedItem('BV2')];
    http.pages[2] = [
      feedItem('BV2'),
      feedItem('BV3'),
      {'goto': 'ad'},
    ];
    final feed = make();
    await feed.refresh();
    await feed.loadMore();
    final pages = [
      for (final event in logs.events.where((event) => event.msg == 'feed page'))
        (event.f['index'], event.f['got'], event.f['new']),
    ];
    expect(pages, [
      (const LogInt(1), const LogInt(2), const LogInt(2)),
      (const LogInt(2), const LogInt(2), const LogInt(1)),
    ]);
  });

  test('a timeout reads as a network failure', () {
    expect(requestFailureMessage(TimeoutException('slow')), '网络连接失败，请检查网络后重试');
    expect(requestFailureMessage(StateError('?')), '加载失败，请稍后重试');
  });

  test('a failure says why and the next refresh starts over at page 1', () async {
    http.failing.add(1);
    final feed = make();
    await feed.refresh();
    expect(feed.error, '网络请求失败（HTTP 500）');
    expect(feed.cards, isEmpty);
    http.failing.clear();
    http.pages[1] = [feedItem('BV1')];
    await feed.refresh();
    expect(feed.error, isNull);
    expect(bvids(feed), ['BV1']);
  });

  test('a load more still running when a refresh lands does not add to the new list', () async {
    http.pages[1] = [feedItem('BV1')];
    final feed = make();
    await feed.refresh();
    http.pages[2] = [feedItem('BV2')];
    http.gates[2] = Completer<void>();
    final more = feed.loadMore();
    await pumpEventQueue();
    http.pages[1] = [feedItem('BV9')];
    await feed.refresh();
    http.gates[2]!.complete();
    await more;
    expect(bvids(feed), ['BV9', 'BV1'], reason: 'the late page 2 is not added');
    expect(feed.loading, isFalse);
  });

  group("a refresh's covers", () {
    List<LogEvent> coverLines() => [
      for (final event in logs.events)
        if (event.msg == 'feed covers') event,
    ];

    test("its cards show the moment the answer is in, beforeShow called just before with the old ones still there; "
        "the log counts the covers ready by then, the failed apart", () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = make();
      await feed.refresh();
      http.pages[1] = [feedItem('BV2'), feedItem('BV3'), feedItem('BV4')];
      final cover = Completer<bool>();
      List<String>? asked;
      List<String>? shownThen;
      feed.beforeShow = (fresh) {
        asked = [for (final card in fresh) card.bvid];
        shownThen = bvids(feed);
        return CoverPrefetch([cover.future, Future.value(false), Future.error(StateError('decode'))]);
      };
      await feed.refresh();
      expect(asked, ['BV2', 'BV3', 'BV4']);
      expect(shownThen, ['BV1'], reason: 'called before the cards are replaced');
      expect(bvids(feed), ['BV2', 'BV3', 'BV4', 'BV1'], reason: 'no cover is waited on');
      expect(feed.loading, isFalse);
      expect(cover.isCompleted, isFalse);
      final line = coverLines().last;
      expect(line.f['ready']?.toJson(), 0);
      expect(line.f['failed']?.toJson(), 0, reason: 'none had finished as the cards showed');
      expect(line.f['of']?.toJson(), 3);
      expect(line.f['early']?.toJson(), false);
      expect(line.f.keys, unorderedEquals(['ready', 'failed', 'of', 'early']), reason: 'no address');
    });

    test('a refresh restarted while the first is out drops the first answer', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = make();
      http.gates[1] = Completer<void>();
      final stale = feed.refresh();
      await pumpEventQueue();
      http.pages[1] = [feedItem('BV2')];
      final gate = http.gates.remove(1)!;
      await feed.refresh();
      expect(bvids(feed), ['BV2']);
      http.pages[1] = [feedItem('BV1')];
      gate.complete();
      expect(await stale, isNull);
      expect(bvids(feed), ['BV2']);
      expect(feed.loading, isFalse);
    });

    test('a hook that throws holds nothing up and goes to the crash log', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = make()..beforeShow = (_) => throw StateError('no layout');
      await feed.refresh();
      expect(bvids(feed), ['BV1']);
      final crash = logs.events.singleWhere((event) => event.msg == 'crash');
      expect(crash.cat, LogCategory.app);
      expect(crash.f['source']?.toJson(), 'feed covers');
      expect(crash.f['error']?.toJson(), contains('no layout'));
      expect(coverLines(), isEmpty);
    });

    test('with none asked for, the log still says so, and why', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = make();
      await feed.refresh();
      feed.beforeShow = (_) => const CoverPrefetch.skipped(CoverSkip.noLayout);
      http.pages[1] = [feedItem('BV2')];
      await feed.refresh();
      expect(bvids(feed), ['BV2', 'BV1']);
      expect(
        [for (final line in coverLines()) line.f.map((key, value) => MapEntry(key, value.toJson()))],
        [
          {'ready': 0, 'failed': 0, 'of': 0, 'why': 'noGrid', 'early': false},
          {'ready': 0, 'failed': 0, 'of': 0, 'why': 'noLayout', 'early': false},
        ],
      );
    });

    test('an empty answer asks for no covers', () async {
      var asked = false;
      final feed = make()
        ..beforeShow = (_) {
          asked = true;
          return const CoverPrefetch([]);
        };
      await feed.refresh();
      expect(feed.error, FeedModel.emptyMessage);
      expect(asked, isFalse);
      expect(coverLines(), isEmpty);
    });
  });

  group("a held pull's early page", () {
    late DateTime now;
    late List<String> asked;
    late BiliClient client;

    FeedModel held() {
      now = DateTime(2026, 10, 23, 12);
      asked = [];
      client = BiliClient(
        transport: http,
        cookies: CookieJar(Canned.cookies),
        logger: Logger(session: 'test'),
      );
      return FeedModel(
          client: client,
          officialWanted: () => true,
          logger: Logger(session: 'test')..add(logs),
          now: () => now,
          minimumRefresh: Duration.zero,
        )
        ..beforeShow = (fresh) {
          asked.addAll([for (final card in fresh) card.bvid]);
          return CoverPrefetch([for (final _ in fresh) Future.value(true)]);
        };
    }

    List<LogEvent> lines(String msg) => [
      for (final event in logs.events)
        if (event.msg == msg) event,
    ];

    test(
      'armed, page 1 is asked for at once and its covers once it is in, but nothing shows until the release',
      () async {
        http.pages[1] = [feedItem('BV1')];
        final feed = held();
        await feed.refresh();
        asked.clear();
        http.pages[1] = [feedItem('BV2'), feedItem('BV3')];
        var notified = 0;
        feed.addListener(() => notified++);
        feed.pullArmed();
        await pumpEventQueue();
        expect(http.asked, [1, 1]);
        expect(asked, ['BV2', 'BV3'], reason: 'covers on their way');
        expect(bvids(feed), ['BV1']);
        expect(feed.loading, isFalse);
        expect(notified, 0, reason: 'nothing on screen changed');
        expect(lines('feed page'), hasLength(1), reason: 'the first load only');

        now = now.add(const Duration(milliseconds: 1500));
        await feed.refresh(pulled: true);
        expect(http.asked, [1, 1], reason: 'the release joined the early page');
        expect(bvids(feed), ['BV2', 'BV3', 'BV1']);
        final line = lines('feed covers').last;
        expect(line.f['early']?.toJson(), true);
        expect(line.f['heldMs']?.toJson(), 1500);
        expect(line.f['ready']?.toJson(), 2, reason: 'asked for while held, ready by the release');
        expect(line.f['of']?.toJson(), 2);
      },
    );

    test('released before the answer, it shows when the answer comes', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = held();
      await feed.refresh();
      http.pages[1] = [feedItem('BV2')];
      http.gates[1] = Completer<void>();
      feed.pullArmed();
      await pumpEventQueue();
      final refresh = feed.refresh(pulled: true);
      await pumpEventQueue();
      expect(bvids(feed), ['BV1']);
      http.gates[1]!.complete();
      await refresh;
      expect(http.asked, [1, 1]);
      expect(bvids(feed), ['BV2', 'BV1']);
      expect(lines('feed covers').last.f['early']?.toJson(), true);
    });

    test('pulled back under and let go: nothing shows, the answer is kept unseen, and a pull armed again within '
        '10 s takes it without asking', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = held();
      await feed.refresh();
      http.pages[1] = [feedItem('BV2')];
      var notified = 0;
      feed.addListener(() => notified++);
      feed.pullArmed();
      await pumpEventQueue();
      feed.pullDisarmed();
      await pumpEventQueue();
      expect(notified, 0);
      expect(bvids(feed), ['BV1']);
      expect(lines('feed covers'), hasLength(1), reason: 'the first load only');
      final cancelled = lines('feed pull cancelled').single;
      expect(cancelled.f['answered']?.toJson(), true);

      now = now.add(const Duration(seconds: 9));
      feed.pullArmed();
      await pumpEventQueue();
      expect(http.asked, [1, 1], reason: 'within the window: no new call');
      await feed.refresh(pulled: true);
      expect(http.asked, [1, 1]);
      expect(bvids(feed), ['BV2', 'BV1']);
    });

    test('armed again after the window, it asks once more', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = held();
      feed.pullArmed();
      await pumpEventQueue();
      feed.pullDisarmed();
      now = now.add(FeedModel.earlyReuse + const Duration(seconds: 1));
      feed.pullArmed();
      await pumpEventQueue();
      expect(http.asked, [1, 1]);
    });

    test('wiggling across the trigger many times makes one request', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = held();
      http.gates[1] = Completer<void>();
      for (var i = 0; i < 20; i++) {
        feed.pullArmed();
        await pumpEventQueue();
        feed.pullDisarmed();
        now = now.add(const Duration(milliseconds: 100));
      }
      http.gates[1]!.complete();
      await pumpEventQueue();
      for (var i = 0; i < 20; i++) {
        feed.pullArmed();
        feed.pullDisarmed();
      }
      feed.pullArmed();
      await feed.refresh(pulled: true);
      expect(http.asked, [1]);
      expect(bvids(feed), ['BV1']);
    });

    test('any other refresh drops it: the next pull asks again', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = held();
      await feed.refresh();
      http.pages[1] = [feedItem('BV2')];
      feed.pullArmed();
      await pumpEventQueue();
      http.pages[1] = [feedItem('BV3')];
      await feed.refresh();
      expect(bvids(feed), ['BV3', 'BV1']);
      expect(http.asked, [1, 1, 1]);
      await feed.refresh(pulled: true);
      expect(http.asked, [1, 1, 1, 1], reason: 'nothing held to take');
    });

    test('dropped by a refresh while still out, its late answer never shows', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = held();
      await feed.refresh();
      http.pages[1] = [feedItem('BV2')];
      final gate = http.gates[1] = Completer<void>();
      feed.pullArmed();
      await pumpEventQueue();
      http.gates.remove(1);
      http.pages[1] = [feedItem('BV3')];
      await feed.refresh();
      asked.clear();
      gate.complete();
      await pumpEventQueue();
      expect(bvids(feed), ['BV3', 'BV1']);
      expect(asked, isEmpty, reason: 'no covers for a stale page');
    });

    test('a new app token makes it stale: the release asks the official feed instead', () async {
      http.pages[1] = [feedItem('BV1')];
      http.officialPages[0] = [officialItem('BV9')];
      final feed = held();
      feed.pullArmed();
      await pumpEventQueue();
      expect(http.asked, [1]);
      client.appToken = fakeAppToken;
      await feed.refresh(pulled: true);
      expect(http.officialAsked, [0]);
      expect(bvids(feed), ['BV9']);
      expect(feed.source, FeedSource.official);
    });

    test('a failed early page is not shown as the release\'s answer: the release asks again', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = held();
      await feed.refresh();
      http.failing.add(1);
      feed.pullArmed();
      await pumpEventQueue();
      feed.pullDisarmed();
      feed.pullArmed();
      await pumpEventQueue();
      expect(http.asked, [1, 1], reason: 'a failure within the window is not asked again by an arming');
      http.failing.clear();
      http.pages[1] = [feedItem('BV2')];
      await feed.refresh(pulled: true);
      expect(http.asked, [1, 1, 1]);
      expect(bvids(feed), ['BV2', 'BV1']);
      expect(lines('feed early page failed').single.f.keys, unorderedEquals(['error', 'status']));
    });
  });

  group('the picture connection', () {
    late DateTime now;
    late _PictureHttp pictureHttp;
    late PictureSession pictures;

    setUp(() {
      now = DateTime(2026, 10, 23, 12);
      pictureHttp = _PictureHttp();
      pictures = PictureSession(pictureHttp, now: () => now);
    });

    FeedModel connected({
      PictureSession? Function()? session,
      DateTime Function()? clock,
      String Function()? format,
      Duration minimumRefresh = Duration.zero,
    }) => FeedModel(
      client: BiliClient(
        transport: http,
        cookies: CookieJar(Canned.cookies),
        logger: Logger(session: 'test'),
      ),
      logger: Logger(session: 'test')..add(logs),
      officialWanted: () => false,
      now: clock ?? () => now,
      pictures: session ?? () => pictures,
      coverFormat: format,
      minimumRefresh: minimumRefresh,
    )..beforeShow = (fresh) => CoverPrefetch([for (final _ in fresh) Future.value(true)]);

    List<LogEvent> lines(String msg) => [
      for (final event in logs.events)
        if (event.msg == msg) event,
    ];

    List<Map<String, Object?>> done() => [
      for (final line in lines('feed covers done')) line.f.map((key, value) => MapEntry(key, value.toJson())),
    ];

    test(
      "a refresh opens it while page 1 is out, asking i1 for the top card's cover; the first load asks the host",
      () async {
        http.pages[1] = [
          {...feedItem('BV1'), 'pic': 'http://i1.hdslb.com/bfs/archive/BV1.jpg'},
        ];
        final feed = connected();
        await feed.refresh();
        final launch = pictureHttp.sent.single;
        expect(launch.method, 'HEAD');
        expect('${launch.url}', 'https://i1.hdslb.com/', reason: 'no picture shown yet to ask for');
        pictureHttp.sent.clear();

        now = now.add(const Duration(minutes: 1));
        http.pages[1] = [feedItem('BV2')];
        final gate = http.gates[1] = Completer<void>();
        final refresh = feed.refresh();
        await pumpEventQueue();
        expect(http.asked, [1, 1]);
        expect(gate.isCompleted, isFalse, reason: 'page 1 still out');
        final head = pictureHttp.sent.single;
        expect(head.method, 'HEAD');
        expect('${head.url}', 'https://i1.hdslb.com/bfs/archive/BV1.jpg');
        gate.complete();
        await refresh;

        await feed.refresh();
        expect(pictureHttp.sent, hasLength(1), reason: 'answered moments ago: the connection is still open');
      },
    );

    test('a pull armed opens it once; the release that takes its page asks nothing more', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = connected();
      await feed.refresh();
      pictureHttp.sent.clear();
      now = now.add(const Duration(minutes: 1));
      http.pages[1] = [feedItem('BV2')];
      final hold = Completer<void>();
      pictureHttp.hold = hold.future;
      feed.pullArmed();
      await pumpEventQueue();
      expect(pictureHttp.sent.single.method, 'HEAD');
      feed.pullDisarmed();
      feed.pullArmed();
      await feed.refresh(pulled: true);
      hold.complete();
      await pumpEventQueue();
      expect(pictureHttp.sent, hasLength(1));
      expect(http.asked, [1, 1]);
    });

    test("once the shown covers are all in or failed, one line says when the 3rd and the last came and whether the "
        'connection was open as they were asked for', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = connected();
      await feed.refresh();
      now = now.add(const Duration(minutes: 1));
      http.pages[1] = [for (var i = 2; i < 7; i++) feedItem('BV$i')];
      final covers = [for (var i = 0; i < 5; i++) Completer<bool>()];
      feed.beforeShow = (_) => CoverPrefetch([for (final cover in covers) cover.future]);
      await feed.refresh();
      final asked = now;
      expect(done(), hasLength(1), reason: 'the first load only');

      for (final (ms, index, ok) in [(120, 0, true), (180, 3, false), (260, 1, true), (310, 4, true), (700, 2, true)]) {
        now = asked.add(Duration(milliseconds: ms));
        covers[index].complete(ok);
        await pumpEventQueue();
      }
      expect(done(), hasLength(2));
      expect(done().last, {
        'of': 5,
        'ready': 4,
        'failed': 1,
        'thirdMs': 310,
        'lastMs': 700,
        'warm': true,
        'warmed': 'ok',
        'early': false,
        'format': 'jpg',
      });
      expect(lines('feed covers').last.f.keys, unorderedEquals(['ready', 'failed', 'of', 'early']));
    });

    test('the line gives the format the covers were asked in, as they were asked', () async {
      var format = 'avif';
      http.pages[1] = [feedItem('BV1')];
      final feed = connected(format: () => format);
      await feed.refresh();
      await pumpEventQueue();
      expect(done().last['format'], 'avif');

      now = now.add(const Duration(minutes: 1));
      http.pages[1] = [feedItem('BV2')];
      final cover = Completer<bool>();
      feed.beforeShow = (_) => CoverPrefetch([cover.future]);
      await feed.refresh();
      format = 'jpg';
      cover.complete(true);
      await pumpEventQueue();
      expect(done().last['format'], 'avif', reason: 'AVIF went off after the covers were asked');
    });

    test('a warm still out as the covers are asked for is noted; on the PC there is no connection to warm', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = connected();
      await feed.refresh();
      now = now.add(const Duration(minutes: 1));
      pictureHttp.hold = Completer<void>().future;
      http.pages[1] = [feedItem('BV2')];
      await feed.refresh();
      await pumpEventQueue();
      expect(done().last, {
        'of': 1,
        'ready': 1,
        'failed': 0,
        'lastMs': 0,
        'warm': false,
        'warming': true,
        'warmed': 'pending',
        'early': false,
        'format': 'jpg',
      });

      final pc = connected(session: () => null);
      http.pages[1] = [feedItem('BV3')];
      await pc.refresh();
      await pumpEventQueue();
      expect(done(), hasLength(3));
      expect(done().last['warm'], false);
      expect(done().last['warmed'], 'none');
      expect(done().last.containsKey('warming'), isFalse);
    });

    test("the line says what the refresh's warm came to: none when it sent none, failed apart from ok", () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = connected();
      await feed.refresh();
      await pumpEventQueue();
      expect(done().last['warmed'], 'ok', reason: 'the host itself was asked');

      now = now.add(const Duration(minutes: 1));
      pictureHttp.error = TimeoutException('head');
      http.pages[1] = [feedItem('BV2')];
      await feed.refresh();
      await pumpEventQueue();
      expect(pictureHttp.sent, hasLength(2));
      expect(done().last['warm'], false);
      expect(done().last['warmed'], 'failed');

      pictureHttp.error = null;
      http.pages[1] = [feedItem('BV3')];
      await feed.refresh();
      await pumpEventQueue();
      expect(done().last['warmed'], 'ok');

      http.pages[1] = [feedItem('BV4')];
      await feed.refresh();
      await pumpEventQueue();
      expect(pictureHttp.sent, hasLength(3), reason: 'answered moments ago: no warm sent');
      expect(done().last['warm'], true);
      expect(done().last['warmed'], 'none');
    });

    test("a held pull's covers count from when its page came in, and the line says early", () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = connected();
      await feed.refresh();
      now = now.add(const Duration(minutes: 1));
      http.pages[1] = [feedItem('BV2'), feedItem('BV3'), feedItem('BV4')];
      final covers = [for (var i = 0; i < 3; i++) Completer<bool>()];
      feed.beforeShow = (_) => CoverPrefetch([for (final cover in covers) cover.future]);
      feed.pullArmed();
      await pumpEventQueue();
      final landed = now;
      now = landed.add(const Duration(milliseconds: 200));
      covers[0].complete(true);
      covers[1].complete(true);
      await pumpEventQueue();
      now = landed.add(const Duration(milliseconds: 900));
      await feed.refresh(pulled: true);
      expect(done(), hasLength(1), reason: 'one still out');
      now = landed.add(const Duration(milliseconds: 1000));
      covers[2].complete(true);
      await pumpEventQueue();
      expect(done(), hasLength(2));
      expect(done().last, {
        'of': 3,
        'ready': 3,
        'failed': 0,
        'thirdMs': 1000,
        'lastMs': 1000,
        'warm': true,
        'warmed': 'ok',
        'early': true,
        'format': 'jpg',
      });
    });

    test('with covers still out 10 s after they were asked for, it logs what came, timed out; a model disposed first '
        'logs nothing and leaves no timer', () {
      fakeAsync((async) {
        final start = DateTime(2026, 10, 23, 12);
        final feed = connected(session: () => null, clock: () => start.add(async.elapsed));
        http.pages[1] = [feedItem('BV1'), feedItem('BV2')];
        final first = Completer<bool>();
        feed.beforeShow = (_) => CoverPrefetch([first.future, Completer<bool>().future]);
        unawaited(feed.refresh());
        async.flushMicrotasks();
        expect(feed.cards, hasLength(2));
        async.elapse(const Duration(milliseconds: 400));
        first.complete(true);
        async.elapse(const Duration(seconds: 9));
        expect(done(), isEmpty);
        async.elapse(const Duration(seconds: 1));
        expect(done(), [
          {
            'of': 2,
            'ready': 1,
            'failed': 0,
            'lastMs': 400,
            'warm': false,
            'warmed': 'none',
            'early': false,
            'timedOut': true,
            'format': 'jpg',
          },
        ]);

        http.pages[1] = [feedItem('BV3')];
        feed.beforeShow = (_) => CoverPrefetch([Completer<bool>().future]);
        unawaited(feed.refresh());
        async.flushMicrotasks();
        expect(bvids(feed), ['BV3', 'BV1', 'BV2']);
        feed.dispose();
        expect(async.pendingTimers, isEmpty);
        async.elapse(const Duration(seconds: 11));
        expect(done(), hasLength(1));
      });
    });

    test('a model disposed while page 1 is out asks for no covers when the page lands, logs nothing and leaves no '
        'timer', () {
      fakeAsync((async) {
        final start = DateTime(2026, 10, 23, 12);
        final feed = connected(clock: () => start.add(async.elapsed));
        var asked = false;
        feed.beforeShow = (_) {
          asked = true;
          return CoverPrefetch([Completer<bool>().future]);
        };
        http.pages[1] = [feedItem('BV1')];
        final gate = http.gates[1] = Completer<void>();
        String? result = 'unfinished';
        unawaited(feed.refresh().then((value) => result = value));
        async.flushMicrotasks();
        feed.dispose();
        gate.complete();
        async.flushMicrotasks();
        expect(result, isNull);
        expect(asked, isFalse);
        expect(feed.cards, isEmpty);
        expect(async.pendingTimers, isEmpty);
        async.elapse(const Duration(seconds: 11));
        expect(logs.events, isEmpty);
      });
    });
  });

  group('the minimum refresh', () {
    late FakeAsync clock;
    final start = DateTime(2026, 10, 23, 12);

    FeedModel timed() => FeedModel(
      client: BiliClient(
        transport: http,
        cookies: CookieJar(Canned.cookies),
        logger: Logger(session: 'test'),
      ),
      logger: Logger(session: 'test')..add(logs),
      officialWanted: () => false,
      now: () => start.add(clock.elapsed),
      pictures: () => null,
    )..beforeShow = (fresh) => CoverPrefetch([for (final _ in fresh) Future.value(true)]);

    /// A model showing BV1 after its first load.
    FeedModel showing(FakeAsync async) {
      clock = async;
      http.pages[1] = [feedItem('BV1')];
      final feed = timed();
      unawaited(feed.refresh());
      async.flushMicrotasks();
      expect(bvids(feed), ['BV1'], reason: 'the first load');
      return feed;
    }

    /// Moves the clock to [ms] after [from].
    void Function(int ms) clockFrom(FakeAsync async, Duration from) =>
        (ms) => async.elapse(Duration(milliseconds: ms) - (async.elapsed - from));

    List<LogEvent> lines(String msg) => [
      for (final event in logs.events)
        if (event.msg == msg) event,
    ];

    test(
      'with cards shown, a page in at 300 ms swaps at 1500 ms, its covers asked at 300 ms and counted at the swap',
      () {
        fakeAsync((async) {
          final feed = showing(async);
          final t0 = async.elapsed;
          final till = clockFrom(async, t0);
          http.pages[1] = [feedItem('BV2'), feedItem('BV3'), feedItem('BV4')];
          final gate = http.gates[1] = Completer<void>();
          final covers = [for (var i = 0; i < 3; i++) Completer<bool>()];
          int? askedAt;
          feed.beforeShow = (_) {
            askedAt = (async.elapsed - t0).inMilliseconds;
            return CoverPrefetch([for (final cover in covers) cover.future]);
          };
          String? result = 'unfinished';
          unawaited(feed.refresh().then((value) => result = value));
          till(300);
          gate.complete();
          async.flushMicrotasks();
          expect(askedAt, 300, reason: 'asked for as the answer lands');
          till(800);
          covers[0].complete(true);
          till(1100);
          covers[1].complete(true);
          till(1499);
          expect(bvids(feed), ['BV1']);
          expect(feed.loading, isTrue, reason: 'the TV stays up');
          expect(result, 'unfinished');
          expect(lines('feed covers'), hasLength(1), reason: 'the first load only');
          till(1500);
          expect(bvids(feed), ['BV2', 'BV3', 'BV4', 'BV1']);
          expect(feed.loading, isFalse);
          expect(result, isNull);
          final line = lines('feed covers').last;
          expect(line.f['ready']?.toJson(), 2, reason: 'loaded during the wait');
          expect(line.f['of']?.toJson(), 3);
          till(1700);
          covers[2].complete(true);
          async.flushMicrotasks();
          final done = lines('feed covers done').last;
          expect(done.f['thirdMs']?.toJson(), 1400, reason: 'from the answer, not the swap');
          expect(done.f['lastMs']?.toJson(), 1400);
        });
      },
    );

    for (final (releaseMs, swapMs) in [(2000, 2000), (800, 1500)]) {
      test('a held pull counts the minimum from when it armed: released at $releaseMs ms, it swaps at $swapMs ms', () {
        fakeAsync((async) {
          final feed = showing(async);
          final till = clockFrom(async, async.elapsed);
          http.pages[1] = [feedItem('BV2')];
          feed.pullArmed();
          till(300);
          async.flushMicrotasks();
          till(releaseMs);
          unawaited(feed.refresh(pulled: true));
          async.flushMicrotasks();
          if (swapMs > releaseMs) {
            till(swapMs - 1);
            expect(bvids(feed), ['BV1'], reason: 'the rest of 1.5 s from the arming');
            till(swapMs);
          }
          expect(bvids(feed), ['BV2', 'BV1']);
        });
      });
    }

    test('a page in after 1500 ms swaps at once', () {
      fakeAsync((async) {
        final feed = showing(async);
        http.pages[1] = [feedItem('BV2')];
        final gate = http.gates[1] = Completer<void>();
        unawaited(feed.refresh());
        async.elapse(const Duration(milliseconds: 1800));
        expect(bvids(feed), ['BV1']);
        gate.complete();
        async.flushMicrotasks();
        expect(bvids(feed), ['BV2', 'BV1']);
        expect(feed.loading, isFalse);
      });
    });

    test('the first load is not held', () {
      fakeAsync((async) {
        clock = async;
        http.pages[1] = [feedItem('BV1')];
        final gate = http.gates[1] = Completer<void>();
        final feed = timed();
        unawaited(feed.refresh());
        async.elapse(const Duration(milliseconds: 300));
        gate.complete();
        async.flushMicrotasks();
        expect(bvids(feed), ['BV1']);
        expect(feed.loading, isFalse);
      });
    });

    test('a failure with cards shown is reported without waiting', () {
      fakeAsync((async) {
        final feed = showing(async);
        http.failing.add(1);
        String? result;
        unawaited(feed.refresh().then((value) => result = value));
        async.flushMicrotasks();
        expect(result, '网络请求失败（HTTP 500）');
        expect(bvids(feed), ['BV1']);
      });
    });

    test('a refresh started during the wait wins: the first never shows, the second waits its own 1500 ms', () {
      fakeAsync((async) {
        final feed = showing(async);
        final till = clockFrom(async, async.elapsed);
        http.pages[1] = [feedItem('BV2')];
        final first = http.gates[1] = Completer<void>();
        String? firstResult = 'unfinished';
        unawaited(feed.refresh().then((value) => firstResult = value));
        till(300);
        first.complete();
        till(1000);
        http.pages[1] = [feedItem('BV3')];
        final second = http.gates[1] = Completer<void>();
        unawaited(feed.refresh());
        till(1100);
        second.complete();
        till(1500);
        expect(firstResult, isNull);
        expect(bvids(feed), ['BV1']);
        till(2499);
        expect(bvids(feed), ['BV1']);
        till(2500);
        expect(bvids(feed), ['BV3', 'BV1']);
        expect(feed.loading, isFalse);
      });
    });

    test('disposed during the wait, the refresh ends at once with nothing shown and no timer left', () {
      fakeAsync((async) {
        final feed = showing(async);
        http.pages[1] = [feedItem('BV2')];
        final gate = http.gates[1] = Completer<void>();
        String? result = 'unfinished';
        unawaited(feed.refresh().then((value) => result = value));
        async.elapse(const Duration(milliseconds: 300));
        gate.complete();
        async.elapse(const Duration(milliseconds: 700));
        feed.dispose();
        async.flushMicrotasks();
        expect(result, isNull);
        expect(bvids(feed), ['BV1']);
        expect(async.pendingTimers, isEmpty);
        async.elapse(const Duration(seconds: 2));
        expect(lines('feed covers'), hasLength(1), reason: 'the first load only');
      });
    });
  });

  test('load more with nothing shown refreshes, and does not run twice at once', () async {
    http.pages[1] = [feedItem('BV1')];
    final feed = make();
    await feed.loadMore();
    expect(http.asked, [1]);
    http.gates[2] = Completer<void>();
    final first = feed.loadMore();
    final second = feed.loadMore();
    http.gates[2]!.complete();
    await Future.wait([first, second]);
    expect(http.asked.where((index) => index == 2), hasLength(1));
  });

  group('the official feed', () {
    late BiliClient client;
    var wanted = true;

    FeedModel official() {
      wanted = true;
      client = BiliClient(
        transport: http,
        cookies: CookieJar(Canned.cookies),
        logger: Logger(session: 'test'),
      )..appToken = fakeAppToken;
      return FeedModel(
        client: client,
        logger: Logger(session: 'test')..add(logs),
        officialWanted: () => wanted,
        minimumRefresh: Duration.zero,
      );
    }

    test('the phone asks as the Android phone app, the iPad as the iPad app', () async {
      http.officialPages[0] = [officialItem('BV1')];
      final phone = official();
      await phone.refresh();
      final pad = FeedModel(
        client: client,
        logger: Logger(session: 'test'),
        officialWanted: () => true,
        pad: () => true,
        minimumRefresh: Duration.zero,
      );
      await pad.refresh();
      expect(http.officialApps, ['android', 'android_i']);
      phone.dispose();
      pad.dispose();
    });

    test('without the app token it is never asked, whatever 开发者 says', () async {
      http.officialPages[0] = [officialItem('BV1')];
      http.pages[1] = [feedItem('BVweb')];
      http.pages[2] = [feedItem('BVweb2')];
      final feed = official();
      client.appToken = null;
      await feed.refresh();
      await feed.loadMore();
      expect(http.officialAsked, isEmpty);
      expect(http.asked, [1, 2]);
      expect(feed.source, FeedSource.web);
      expect(bvids(feed), ['BVweb', 'BVweb2']);
    });

    test('with the token it pages from 0, and 开发者 → 网页 goes back to the website', () async {
      http.officialPages[0] = [officialItem('BV1'), officialItem('BV2')];
      http.officialPages[1] = [officialItem('BV3')];
      final feed = official();
      await feed.refresh();
      expect(feed.source, FeedSource.official);
      expect(bvids(feed), ['BV1', 'BV2']);
      expect(feed.cards.first.viewsText, '10.4万');
      await feed.loadMore();
      expect(http.officialAsked, [0, 1]);
      expect(bvids(feed), ['BV1', 'BV2', 'BV3']);
      expect(http.asked, isEmpty, reason: 'the website is not asked as well');

      wanted = false;
      http.pages[1] = [feedItem('BVweb')];
      await feed.refresh();
      expect(feed.source, FeedSource.web);
      expect(http.asked, [1]);
      expect(http.officialAsked, [0, 1]);
    });

    test('only video cards are kept: ads and live rooms are dropped', () async {
      http.officialPages[0] = [
        officialItem('BV1'),
        officialItem('BVad', goto: 'ad_av'),
        officialItem('BVlive', goto: 'live'),
        {...officialItem('BVadinfo'), 'ad_info': <String, Object?>{}},
        officialItem('BV2'),
      ];
      final feed = official();
      await feed.refresh();
      expect(bvids(feed), ['BV1', 'BV2']);
    });

    test('a refused token brings the same load from the website, so 推荐 never goes blank', () async {
      http.officialCode = -101;
      http.pages[1] = [feedItem('BVweb1')];
      http.pages[2] = [feedItem('BVweb2')];
      final feed = official();
      expect(await feed.refresh(), isNull);
      expect(http.officialAsked, [0]);
      expect(http.asked, [1]);
      expect(feed.source, FeedSource.web);
      expect(bvids(feed), ['BVweb1']);
      await feed.loadMore();
      expect(http.officialAsked, [0], reason: 'the rest of the scroll stays on the website');
      expect(http.asked, [1, 2]);
    });

    test('a token refused mid-scroll (-2) loads that page from the website', () async {
      http.officialPages[0] = [officialItem('BV1')];
      final feed = official();
      await feed.refresh();
      http.officialCode = -2;
      http.pages[2] = [feedItem('BVweb2')];
      await feed.loadMore();
      expect(http.officialAsked, [0, 1]);
      expect(http.asked, [2], reason: "the website's own count, as if it had been read all along");
      expect(bvids(feed), ['BV1', 'BVweb2']);
      expect(feed.error, isNull);
    });

    test('any other official failure is a failure, not a switch', () async {
      http.officialCode = -352;
      final feed = official();
      await feed.refresh();
      expect(http.asked, isEmpty);
      expect(feed.error, '请求过于频繁，请稍后再试');
    });

    test("failures log the error's type and Bilibili's code or the HTTP status, never its words", () async {
      http.officialCode = -352;
      final feed = official();
      await feed.refresh();
      wanted = false;
      http.failing.add(1);
      await feed.refresh();
      http.failing.clear();
      http.pages[1] = [feedItem('BV1')];
      await feed.refresh();
      http.dislikeCode = -400;
      http.officialCode = 0;
      http.officialPages[0] = [officialItem('BV2')];
      wanted = true;
      await feed.refresh();
      await feed.dislike(feed.cards.first, feed.cards.first.dislike!.video!);
      Iterable<Map<String, LogValue>> fields(String message) =>
          logs.events.where((event) => event.msg == message).map((event) => event.f);
      expect(fields('feed refresh failed'), [
        {'error': const LogString('BiliAPIError'), 'code': const LogInt(-352)},
        {'error': const LogString('BiliHTTPError'), 'status': const LogInt(500)},
      ]);
      expect(fields('feed dislike failed'), [
        {'error': const LogString('BiliAPIError'), 'code': const LogInt(-400)},
      ]);
    });

    group('不感兴趣', () {
      Future<(FeedModel, FeedCard)> shown() async {
        http.officialPages[0] = [officialItem('BV1'), officialItem('BV2')];
        final feed = official();
        await feed.refresh();
        return (feed, feed.cards.first);
      }

      test('turns the card over at once and sends its reason; 撤销 takes it back', () async {
        final (feed, card) = await shown();
        final gate = http.dislikeGate = Completer<void>();
        final sent = feed.dislike(card, card.dislike!.video!);
        expect(feed.dislikeOf(card)?.reason.id, 1, reason: 'optimistic');
        expect(await feed.dislike(card, card.dislike!.uploader!), isNull, reason: 'a second tap is dropped');
        gate.complete();
        http.dislikeGate = null;
        expect(await sent, isNull);
        expect(http.dislikes, hasLength(1));
        expect(http.dislikes.single['reason_id'], '1');
        expect(http.dislikes.single['goto'], 'av');
        expect(http.dislikes.single['id'], '${'BV1'.hashCode.abs()}');
        expect(feed.dislikeOf(feed.cards[1]), isNull);

        expect(await feed.undo(card), isNull);
        expect(feed.dislikeOf(card), isNull);
        expect(http.cancels.single['reason_id'], '1');
      });

      test("the uploader's reason, then a 反馈 picked from the sheet with its feedback id", () async {
        final (feed, card) = await shown();
        await feed.dislike(card, card.dislike!.uploader!);
        expect(http.dislikes.single['reason_id'], '4');
        final repeated = card.dislike!.repeated!;
        expect(await feed.sendReason(card, repeated), isNull);
        expect(http.dislikes.last['feedback_id'], '19');
        expect(http.dislikes.last.containsKey('reason_id'), isFalse);
        expect(feed.dislikeOf(card)?.feedback, repeated);
        expect(feed.dislikeOf(card)?.reason.id, 4, reason: 'the card stays turned over');
      });

      test('a failure turns the card back and hands back why', () async {
        final (feed, card) = await shown();
        http.dislikeCode = -400;
        expect(await feed.dislike(card, card.dislike!.video!), failedWith('B 站返回错误 -400：请求错误'));
        expect(feed.dislikeOf(card), isNull);

        http.dislikeCode = 0;
        await feed.dislike(card, card.dislike!.video!);
        http.dislikeCode = -400;
        expect(await feed.undo(card), isA<DislikeError>());
        expect(feed.dislikeOf(card)?.reason.id, 1, reason: 'still turned over: the server kept it');
        expect(await feed.sendReason(card, card.dislike!.tiles.first), isA<DislikeError>());
        expect(feed.dislikeOf(card)?.feedback, isNull);
      });

      for (final code in [-101, -2]) {
        test('a token turned down ($code) is no 需要登录: each call rolls back and says the token was refused', () async {
          final (feed, card) = await shown();
          http.dislikeCode = code;
          expect(await feed.dislike(card, card.dislike!.video!), isA<DislikeTokenRefused>());
          expect(feed.dislikeOf(card), isNull);

          http.dislikeCode = 0;
          await feed.dislike(card, card.dislike!.video!);
          http.dislikeCode = code;
          expect(await feed.undo(card), isA<DislikeTokenRefused>());
          expect(feed.dislikeOf(card)?.reason.id, 1);
          expect(await feed.sendReason(card, card.dislike!.tiles.first), isA<DislikeTokenRefused>());
          expect(feed.dislikeOf(card)?.feedback, isNull);
        });
      }

      test('with no token held the call is refused for the token, and nothing is sent', () async {
        final (feed, card) = await shown();
        client.appToken = null;
        expect(await feed.dislike(card, card.dislike!.video!), isA<DislikeTokenRefused>());
        expect(feed.dislikeOf(card), isNull);
        expect(http.dislikes, isEmpty);
      });

      test('a web card has nothing to send', () async {
        http.pages[1] = [feedItem('BVweb')];
        final feed = make();
        await feed.refresh();
        final card = feed.cards.single;
        expect(card.dislike, isNull);
        expect(await feed.dislike(card, const FeedReason(id: 1, name: '不感兴趣', kind: FeedReasonKind.dislike)), isNull);
        expect(feed.dislikeOf(card), isNull);
        expect(http.dislikes, isEmpty);
      });

      test('a refresh forgets the cards it replaced', () async {
        final (feed, card) = await shown();
        await feed.dislike(card, card.dislike!.video!);
        await feed.refresh();
        expect(feed.dislikeOf(feed.cards.first), isNull);
      });
    });
  });

  group('the official feed as the iPhone app asks it', () {
    late BiliClient client;
    late DateTime now;

    FeedModel iphone({bool pad = false}) {
      now = DateTime(2026, 11, 12, 12);
      final logger = Logger(session: 'test')..add(logs);
      client = BiliClient(transport: http, cookies: CookieJar(Canned.cookies), logger: logger)
        ..appToken = fakeIphoneToken;
      return FeedModel(client: client, logger: logger, pad: () => pad, now: () => now, minimumRefresh: Duration.zero);
    }

    /// Each official request's `idx`, `pull`, `flush` and `open_event`.
    List<(String?, String?, String?, String?)> asked() => [
      for (final query in http.officialQueries) (query['idx'], query['pull'], query['flush'], query['open_event']),
    ];

    test("the launch's first page is cold and names no card; a refresh then names the first card shown, and more "
        'below names it too', () async {
      http.officialNext.addAll([
        [officialItem('BV1', idx: 30), officialItem('BV2', idx: 29)],
        [officialItem('BV3', idx: 40), officialItem('BV4', idx: 39)],
        [officialItem('BV5', idx: 28)],
      ]);
      final feed = iphone();
      await feed.refresh();
      await feed.refresh();
      await feed.loadMore();
      expect(asked(), [('0', '1', '0', 'cold'), ('30', '1', '6', ''), ('40', '0', '8', '')]);
      expect(bvids(feed), ['BV3', 'BV4', 'BV1', 'BV2', 'BV5']);
      expect(feed.source, FeedSource.official);
    });

    test('the card named is the first shown that has an idx', () async {
      http.pages[1] = [feedItem('BVweb')];
      http.officialNext.addAll([
        [officialItem('BV1'), officialItem('BV2', idx: 29)],
        [officialItem('BV3', idx: 40)],
        [officialItem('BV4', idx: 28)],
      ]);
      final feed = iphone();
      client.appToken = null;
      await feed.refresh();
      client.appToken = fakeIphoneToken;
      await feed.refresh();
      await feed.refresh();
      await feed.loadMore();
      expect(asked(), [
        ('0', '1', '0', 'cold'),
        ('29', '1', '6', ''),
        ('40', '0', '8', ''),
      ], reason: "the website's card has no idx, nor has BV1");
    });

    test('a first page that fails is asked cold again; once one has come, none is', () async {
      http.officialCode = -352;
      final feed = iphone();
      await feed.refresh();
      http.officialCode = -101;
      http.pages[1] = [feedItem('BVweb')];
      await feed.refresh();
      http.officialCode = 0;
      http.officialNext.add([officialItem('BV1', idx: 30)]);
      await feed.refresh();
      await feed.refresh();
      expect(asked(), [
        ('0', '1', '0', 'cold'),
        ('0', '1', '0', 'cold'),
        ('0', '1', '0', 'cold'),
        ('30', '1', '6', ''),
      ]);
    });

    test('while the cold request is out, a second one is an ordinary refresh', () async {
      final gate = http.officialGates[0] = Completer<void>();
      http.officialNext.addAll([
        [officialItem('BV1', idx: 30)],
        [officialItem('BV2', idx: 31)],
      ]);
      final feed = iphone();
      final first = feed.refresh();
      await pumpEventQueue();
      final second = feed.refresh(replace: true);
      await pumpEventQueue();
      expect(asked(), [('0', '1', '0', 'cold'), ('0', '1', '6', '')]);
      gate.complete();
      await Future.wait([first, second]);
    });

    test("a held pull's early page names the first card shown, as the refresh that takes it would", () async {
      http.officialNext.addAll([
        [officialItem('BV1', idx: 30)],
        [officialItem('BV2', idx: 31)],
      ]);
      final feed = iphone();
      await feed.refresh();
      feed.pullArmed();
      await pumpEventQueue();
      expect(asked(), [('0', '1', '0', 'cold'), ('30', '1', '6', '')]);
      await feed.refresh(pulled: true);
      expect(asked(), hasLength(2), reason: 'the release joined the early page');
      expect(bvids(feed), ['BV2', 'BV1']);
    });

    test("a pull held before any official page has come asks the cold page early", () async {
      http.pages[1] = [feedItem('BVweb')];
      http.officialNext.add([officialItem('BV1', idx: 30)]);
      final feed = iphone();
      client.appToken = null;
      await feed.refresh();
      client.appToken = fakeIphoneToken;
      feed.pullArmed();
      await pumpEventQueue();
      expect(asked(), [('0', '1', '0', 'cold')]);
      await feed.refresh(pulled: true);
      await feed.refresh();
      expect(asked(), [('0', '1', '0', 'cold'), ('30', '1', '6', '')]);
    });

    test('the iPad passes the same card and cold start', () async {
      http.officialNext.addAll([
        [officialItem('BV1', idx: 30)],
        [officialItem('BV2', idx: 31)],
      ]);
      final feed = iphone(pad: true);
      await feed.refresh();
      await feed.refresh();
      expect(asked(), [('0', '1', '0', 'cold'), ('30', '1', '6', '')]);
      expect(http.officialQueries.first.containsKey('autoplay_card'), isFalse);
    });

    test('no log line names a track id, the flow data or the token, from a page, a failure or a 不感兴趣', () async {
      http.officialNext.addAll([
        [officialItem('BV1', idx: 30, trackId: 'track-0001', flowData: '{"flow_card_type":"rcmd"}')],
        [officialItem('BV2', idx: 31, trackId: 'track-0002', flowData: '{"flow_card_type":"rcmd"}')],
      ]);
      final feed = iphone();
      await feed.refresh();
      expect(feed.cards.single.trackId, 'track-0001');
      expect(feed.cards.single.flowData, '{"flow_card_type":"rcmd"}');
      await feed.loadMore();
      http.dislikeCode = -400;
      await feed.dislike(feed.cards.first, feed.cards.first.dislike!.video!);
      http.officialCode = -352;
      await feed.refresh();
      http.officialCode = -101;
      http.pages[2] = [feedItem('BVweb')];
      await feed.loadMore();
      expect(
        logs.events.map((event) => event.msg),
        containsAll([
          'feed page',
          'feed card types',
          'feed dislike failed',
          'feed refresh failed',
          'official feed refused, web feed instead',
          'app token rejected',
        ]),
      );
      for (final event in logs.events) {
        final text = event.encode();
        for (final secret in ['track-', 'flow_card_type', 'ACCESS', 'REFRESH']) {
          expect(text, isNot(contains(secret)), reason: event.msg);
        }
      }
    });

    test('the Android identity still pages by index, with no card named and no cold start', () async {
      http.officialPages[0] = [officialItem('BV1', idx: 30), officialItem('BV2', idx: 29)];
      http.officialPages[1] = [officialItem('BV3', idx: 28)];
      final feed = iphone();
      client.appToken = fakeAppToken;
      await feed.refresh();
      await feed.loadMore();
      await feed.refresh();
      expect(asked(), [('0', 'true', '8', null), ('1', 'false', '8', null), ('0', 'true', '8', null)]);
      expect(http.officialApps, everyElement('android'));
    });
  });

  group('batches (122)', () {
    test('a refresh puts its page on top and the cards before it under 刚刚看到这里, unchanged; load more still adds at '
        'the bottom', () async {
      http.pages[1] = [feedItem('BV1'), feedItem('BV2')];
      http.pages[2] = [feedItem('BV3')];
      final feed = make();
      await feed.refresh();
      await feed.loadMore();
      final before = feed.cards;
      http.pages[1] = [feedItem('BV4'), feedItem('BV5'), feedItem('BV6')];
      await feed.refresh();
      expect(bvids(feed), ['BV4', 'BV5', 'BV6', 'BV1', 'BV2', 'BV3']);
      expect(feed.dividerAt, 3);
      expect([for (final card in feed.newest) card.bvid], ['BV4', 'BV5', 'BV6']);
      for (var i = 0; i < before.length; i++) {
        expect(identical(feed.cards[3 + i], before[i]), isTrue, reason: 'the old cards as they were');
      }

      http.pages[2] = [feedItem('BV7'), feedItem('BV4')];
      await feed.loadMore();
      expect(bvids(feed), ['BV4', 'BV5', 'BV6', 'BV1', 'BV2', 'BV3', 'BV7']);
      expect(feed.dividerAt, 3, reason: 'load more leaves it where it was');
      expect(http.asked, [1, 2, 1, 2]);
    });

    test('a second refresh leaves one divider, under its own page', () async {
      http.pages[1] = [feedItem('BV1'), feedItem('BV2')];
      final feed = make();
      await feed.refresh();
      http.pages[1] = [feedItem('BV3')];
      await feed.refresh();
      expect(feed.dividerAt, 1);
      http.pages[1] = [feedItem('BV4'), feedItem('BV5')];
      await feed.refresh();
      expect(bvids(feed), ['BV4', 'BV5', 'BV3', 'BV1', 'BV2']);
      expect(feed.dividerAt, 2);
    });

    test('an old card the page brings again moves up into it, one turned over by 不感兴趣 goes, and no 不感兴趣 '
        'carries over', () async {
      final client = BiliClient(
        transport: http,
        cookies: CookieJar(Canned.cookies),
        logger: Logger(session: 'test'),
      )..appToken = fakeAppToken;
      final feed = FeedModel(
        client: client,
        logger: Logger(session: 'test')..add(logs),
        officialWanted: () => true,
        minimumRefresh: Duration.zero,
      );
      http.officialPages[0] = [officialItem('BV1'), officialItem('BV2'), officialItem('BV3'), officialItem('BV4')];
      await feed.refresh();
      await feed.dislike(feed.cards[1], feed.cards[1].dislike!.video!);
      await feed.dislike(feed.cards[2], feed.cards[2].dislike!.video!);
      http.officialPages[0] = [officialItem('BV5'), officialItem('BV3')];
      await feed.refresh();
      expect(bvids(feed), ['BV5', 'BV3', 'BV1', 'BV4']);
      expect(feed.dividerAt, 2);
      expect([for (final card in feed.cards) feed.dislikeOf(card)], everyElement(isNull));
    });

    test('a page that brings back every card shown puts no divider', () async {
      http.pages[1] = [feedItem('BV1'), feedItem('BV2')];
      final feed = make();
      await feed.refresh();
      http.pages[1] = [feedItem('BV2'), feedItem('BV1')];
      await feed.refresh();
      expect(bvids(feed), ['BV2', 'BV1']);
      expect(feed.dividerAt, isNull);
    });

    test("the first load and a refresh that replaces put no divider: another account's cards never stay", () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = make();
      await feed.refresh();
      expect(feed.dividerAt, isNull);
      http.pages[1] = [feedItem('BV2')];
      await feed.refresh();
      expect(feed.dividerAt, 1);
      http.pages[1] = [feedItem('BV3'), feedItem('BV1')];
      await feed.refresh(replace: true);
      expect(bvids(feed), ['BV3', 'BV1']);
      expect(feed.dividerAt, isNull);
      expect([for (final card in feed.newest) card.bvid], ['BV3', 'BV1']);
    });

    test('a failed or empty refresh leaves the cards and the divider as they were', () async {
      http.pages[1] = [feedItem('BV1')];
      final feed = make();
      await feed.refresh();
      http.pages[1] = [feedItem('BV2')];
      await feed.refresh();
      final shown = feed.cards;
      http.failing.add(1);
      expect(await feed.refresh(), isNotNull);
      http.failing.clear();
      http.pages[1] = [];
      expect(await feed.refresh(), FeedModel.emptyMessage);
      expect(identical(feed.cards, shown), isTrue);
      expect(feed.dividerAt, 1);
    });

    test('at most keptCards stay through a refresh, the oldest going from the bottom', () async {
      const first = FeedModel.keptCards - 50;
      const page = 100;
      http.pages[1] = [for (var i = 0; i < first; i++) feedItem('BVa$i')];
      final feed = make();
      await feed.refresh();
      http.pages[1] = [for (var i = 0; i < page; i++) feedItem('BVb$i')];
      await feed.refresh();
      expect(feed.cards, hasLength(FeedModel.keptCards));
      expect(feed.dividerAt, page);
      expect(bvids(feed)[page], 'BVa0');
      expect(bvids(feed).last, 'BVa${FeedModel.keptCards - page - 1}');
    });
  });

  group('每次刷新数量', () {
    late BiliClient client;
    var pages = 3;

    FeedModel feed() {
      pages = 3;
      client = BiliClient(
        transport: http,
        cookies: CookieJar(Canned.cookies),
        logger: Logger(session: 'test'),
      )..appToken = fakeAppToken;
      return FeedModel(
        client: client,
        logger: Logger(session: 'test')..add(logs),
        officialWanted: () => true,
        refreshPages: () => pages,
        minimumRefresh: Duration.zero,
      );
    }

    List<Map<String, Object?>> items(String prefix, int count) => [
      for (var i = 0; i < count; i++) officialItem('BV$prefix$i'),
    ];

    /// Lets the extra pages come in, as many event-queue turns as they need.
    Future<void> settled(FeedModel feed) async {
      for (var turn = 0; turn < 50 && feed.loading; turn++) {
        await pumpEventQueue();
      }
      expect(feed.loading, isFalse);
    }

    List<String> newest(FeedModel feed) => [for (final card in feed.newest) card.bvid];

    test('every page keeps its big cards where the server puts them, as the official app shows them when scrolling, '
        'whether the extra page comes before the swap or after', () async {
      // The extra pages land within the hold a refresh over cards on screen keeps, as on the phone.
      final model = FeedModel(
        client: BiliClient(
          transport: http,
          cookies: CookieJar(Canned.cookies),
          logger: Logger(session: 'test'),
        )..appToken = fakeAppToken,
        logger: Logger(session: 'test')..add(logs),
        officialWanted: () => true,
        refreshPages: () => pages,
        minimumRefresh: const Duration(milliseconds: 200),
      );
      pages = 1;
      http.officialPages[0] = items('old', 1);
      await model.refresh();
      pages = 3;
      http.officialPages[0] = items('a', 2);
      http.officialPages[1] = [officialItem('BVbig1', goto: 'inline_av_v2'), ...items('b', 2)];
      http.officialPages[2] = [officialItem('BVbig2', goto: 'inline_av_v2'), ...items('c', 1)];
      await model.refresh();
      await settled(model);
      final cards = model.cards;
      expect([for (final card in cards) card.bvid].take(3), ['BVa0', 'BVa1', 'BVbig1']);
      expect(
        [
          for (final card in cards)
            if (card.big != null) card.bvid,
        ],
        ['BVbig1', 'BVbig2'],
      );
    });

    test('page 1\'s big card stays on top and the extra pages\' are drawn as ordinary ones', () async {
      final model = feed();
      http.officialPages[0] = [officialItem('BVbig0', goto: 'inline_av_v2'), ...items('a', 1)];
      http.officialPages[1] = [officialItem('BVbig1', goto: 'inline_av_v2'), ...items('b', 1)];
      http.officialPages[2] = items('c', 1);
      await model.refresh();
      await settled(model);
      expect(model.cards.first.bvid, 'BVbig0');
      expect(
        [
          for (final card in model.cards)
            if (card.big != null) card.bvid,
        ],
        ['BVbig0', 'BVbig1'],
      );
    });

    test('a big card on an extra page that comes after the swap stays big, under page 1', () async {
      final model = FeedModel(
        client: BiliClient(
          transport: http,
          cookies: CookieJar(Canned.cookies),
          logger: Logger(session: 'test'),
        )..appToken = fakeAppToken,
        logger: Logger(session: 'test')..add(logs),
        officialWanted: () => true,
        refreshPages: () => 2,
        minimumRefresh: Duration.zero,
      );
      http.officialPages[0] = items('a', 2);
      http.officialPages[1] = [officialItem('BVbig1', goto: 'inline_av_v2'), ...items('b', 1)];
      http.officialGates[1] = Completer<void>();
      await model.refresh();
      expect(model.cards.first.bvid, 'BVa0', reason: 'page 1 shows before the extra page comes');
      http.officialGates[1]!.complete();
      await settled(model);
      expect(model.cards.first.bvid, 'BVa0');
      expect(
        [
          for (final card in model.cards)
            if (card.big != null) card.bvid,
        ],
        ['BVbig1'],
      );
    });

    test('one page shows as before: one call, and the refresh is done when it comes back', () async {
      http.officialPages[0] = items('a', 2);
      http.officialPages[1] = items('b', 2);
      final model = feed();
      pages = 1;
      await model.refresh();
      expect(model.loading, isFalse);
      await pumpEventQueue();
      expect(http.officialAsked, [0]);
      expect(bvids(model), ['BVa0', 'BVa1']);
    });

    test('three pages: page 1 shows as the refresh comes back, then two more calls one after another, their cards '
        'under it in order and above 刚刚看到这里', () async {
      http.officialPages[0] = items('old', 2);
      final model = feed();
      pages = 1;
      await model.refresh();
      pages = 3;
      http.officialPages[0] = items('a', 2);
      http.officialPages[1] = [officialItem('BVa1'), ...items('b', 2), officialItem('BVold0')];
      http.officialPages[2] = items('c', 2);
      http.officialGates[1] = Completer<void>();
      http.officialAsked.clear();

      await model.refresh();
      expect(bvids(model), ['BVa0', 'BVa1', 'BVold0', 'BVold1'], reason: 'page 1 alone at first');
      expect(model.dividerAt, 2);
      expect(model.loading, isTrue, reason: 'the extra pages are still coming');
      await pumpEventQueue();
      expect(http.officialAsked, [0, 1], reason: 'one call out at a time');

      http.officialGates[1]!.complete();
      await settled(model);
      expect(http.officialAsked, [0, 1, 2]);
      expect(bvids(model), [
        'BVa0',
        'BVa1',
        'BVb0',
        'BVb1',
        'BVc0',
        'BVc1',
        'BVold0',
        'BVold1',
      ], reason: 'a card already shown is not shown twice');
      expect(model.dividerAt, 6);
      expect(newest(model), ['BVa0', 'BVa1', 'BVb0', 'BVb1', 'BVc0', 'BVc1']);
      expect(model.error, isNull);

      http.officialPages[3] = items('d', 1);
      await model.loadMore();
      expect(http.officialAsked, [0, 1, 2, 3], reason: 'load more goes on from the last extra page');
      expect(bvids(model).last, 'BVd0');
      expect(model.dividerAt, 6);

      final logged = [
        for (final event in logs.events.where((event) => event.msg == 'feed page'))
          (event.f['index']?.toJson(), event.f['new']?.toJson()),
      ];
      expect(logged.sublist(1), [(0, 2), (1, 2), (2, 2), (3, 1)]);
    });

    test('a page that adds nothing still counts: no more than pages - 1 extra calls', () async {
      http.officialPages[0] = items('a', 2);
      http.officialPages[1] = items('a', 2);
      http.officialPages[2] = [];
      final model = feed();
      await model.refresh();
      await settled(model);
      expect(http.officialAsked, [0, 1, 2]);
      expect(bvids(model), ['BVa0', 'BVa1']);
      expect(model.dividerAt, isNull);
      expect(model.exhausted, isFalse);
    });

    test('an extra page that fails keeps page 1, says nothing and asks no more', () async {
      http.officialPages[0] = items('a', 2);
      http.officialGates[1] = Completer<void>();
      final model = feed();
      expect(await model.refresh(), isNull);
      http.officialCode = -352;
      http.officialGates[1]!.complete();
      await settled(model);
      expect(http.officialAsked, [0, 1]);
      expect(bvids(model), ['BVa0', 'BVa1']);
      expect(model.error, isNull);
      expect(model.canLoadMore, isTrue);
      final line = logs.events.singleWhere((event) => event.msg == 'feed extra page failed');
      expect(line.f['code']?.toJson(), -352);
      expect(line.f['page']?.toJson(), 2);
    });

    test("a refresh while extra pages are coming stops the first's: its late page never shows", () async {
      http.officialPages[0] = items('a', 2);
      http.officialPages[1] = items('b', 2);
      http.officialGates[1] = Completer<void>();
      final model = feed();
      await model.refresh();
      await pumpEventQueue();
      pages = 1;
      http.officialPages[0] = items('n', 1);
      await model.refresh();
      http.officialGates[1]!.complete();
      await settled(model);
      await pumpEventQueue();
      expect(http.officialAsked, [0, 1, 0], reason: 'the first refresh asks nothing after the second starts');
      expect(bvids(model), ['BVn0', 'BVa0', 'BVa1']);
      expect(model.dividerAt, 1);
      expect(newest(model), ['BVn0']);
      final stopped = logs.events.singleWhere((event) => event.msg == 'feed extra pages stopped');
      expect(stopped.f['why']?.toJson(), 'refresh');
    });

    test('disposed while extra pages are coming, nothing more is asked or shown', () async {
      http.officialPages[0] = items('a', 1);
      http.officialPages[1] = items('b', 1);
      http.officialGates[1] = Completer<void>();
      final model = feed();
      await model.refresh();
      await pumpEventQueue();
      model.dispose();
      http.officialGates[1]!.complete();
      await pumpEventQueue();
      expect(http.officialAsked, [0, 1]);
      expect(bvids(model), ['BVa0']);
      final stopped = logs.events.singleWhere((event) => event.msg == 'feed extra pages stopped');
      expect(stopped.f['why']?.toJson(), 'disposed');
    });

    test('a refresh read from the website asks no extra pages', () async {
      http.pages[1] = [feedItem('BVweb1')];
      http.pages[2] = [feedItem('BVweb2')];
      final model = feed();
      client.appToken = null;
      await model.refresh();
      await pumpEventQueue();
      expect(model.source, FeedSource.web);
      expect(model.loading, isFalse);
      expect(http.asked, [1]);

      http.officialCode = -101;
      client.appToken = fakeAppToken;
      await model.refresh();
      await pumpEventQueue();
      expect(model.source, FeedSource.web, reason: 'the token refused: the same load from the website');
      expect(model.loading, isFalse);
      expect(http.officialAsked, [0]);
      expect(http.asked, [1, 1]);
    });

    test('load more while extra pages are coming asks nothing; once they are in it asks the next', () async {
      http.officialPages[0] = items('a', 1);
      http.officialPages[1] = items('b', 1);
      http.officialPages[2] = items('c', 1);
      http.officialGates[1] = Completer<void>();
      final model = feed();
      await model.refresh();
      expect(model.canLoadMore, isFalse);
      await model.loadMore();
      await pumpEventQueue();
      expect(http.officialAsked, [0, 1]);

      http.officialGates[1]!.complete();
      await settled(model);
      expect(model.canLoadMore, isTrue);
      expect(http.officialAsked, [0, 1, 2]);
      http.officialPages[3] = items('d', 1);
      await model.loadMore();
      expect(http.officialAsked, [0, 1, 2, 3]);
      expect(bvids(model), ['BVa0', 'BVb0', 'BVc0', 'BVd0']);
    });

    test("a held pull's early page is followed by the extra pages too", () async {
      http.officialPages[0] = items('old', 1);
      final model = feed();
      pages = 1;
      await model.refresh();
      pages = 2;
      http.officialPages[0] = items('a', 1);
      http.officialPages[1] = items('b', 1);
      model.pullArmed();
      await pumpEventQueue();
      await model.refresh(pulled: true);
      await settled(model);
      expect(http.officialAsked, [0, 0, 1]);
      expect(bvids(model), ['BVa0', 'BVb0', 'BVold0']);
      expect(model.dividerAt, 2);
    });

    test('at most keptCards stay, the oldest going from the bottom as the extra pages come', () async {
      const first = FeedModel.keptCards - 10;
      http.officialPages[0] = items('old', first);
      final model = feed();
      pages = 1;
      await model.refresh();
      pages = 3;
      http.officialPages[0] = items('a', 5);
      http.officialPages[1] = items('b', 10);
      http.officialPages[2] = items('c', 10);
      await model.refresh();
      await settled(model);
      expect(model.cards, hasLength(FeedModel.keptCards));
      expect(model.dividerAt, 25);
      expect(bvids(model)[25], 'BVold0');
      expect(bvids(model).last, 'BVold${FeedModel.keptCards - 25 - 1}');
    });

    test("extra pages are logged as extra; page 1's and load more's lines are not", () async {
      http.officialPages[0] = items('a', 1);
      http.officialPages[1] = items('b', 1);
      http.officialPages[2] = items('c', 1);
      final model = feed();
      await model.refresh();
      await settled(model);
      http.officialPages[3] = items('d', 1);
      await model.loadMore();
      final logged = [
        for (final event in logs.events.where((event) => event.msg == 'feed page'))
          (event.f['index']?.toJson(), event.f['extra']?.toJson()),
      ];
      expect(logged, [(0, null), (1, true), (2, true), (3, null)]);
    });

    group('with the minimum refresh held', () {
      final start = DateTime(2026, 11, 16, 12);

      /// Showing BVold0 after a one-page first load, with three pages a refresh from then on: `changes` lists the cards
      /// at each notify that changed [FeedModel.cards], `inserts` each [FeedModel.beforeInsert] call.
      ({FeedModel model, List<List<String>> changes, List<String> inserts}) showing(FakeAsync async) {
        pages = 1;
        client = BiliClient(
          transport: http,
          cookies: CookieJar(Canned.cookies),
          logger: Logger(session: 'test'),
        )..appToken = fakeAppToken;
        final model = FeedModel(
          client: client,
          logger: Logger(session: 'test')..add(logs),
          officialWanted: () => true,
          refreshPages: () => pages,
          now: () => start.add(async.elapsed),
          pictures: () => null,
        );
        http.officialPages[0] = items('old', 1);
        unawaited(model.refresh());
        async.flushMicrotasks();
        expect(bvids(model), ['BVold0']);
        pages = 3;
        http.officialAsked.clear();
        final changes = <List<String>>[];
        var last = model.cards;
        model.addListener(() {
          if (identical(model.cards, last)) return;
          last = model.cards;
          changes.add(bvids(model));
        });
        final inserts = <String>[];
        model.beforeInsert = (above, added) {
          String names(List<FeedCard> cards) => [for (final card in cards) card.bvid].join(' ');
          final shown = added.any((card) => model.cards.any((other) => identical(other, card)));
          inserts.add('${names(above)} + ${names(added)}${shown ? ' already shown' : ''}');
          return CoverPrefetch([for (final _ in added) Future.value(true)]);
        };
        return (model: model, changes: changes, inserts: inserts);
      }

      test('extra pages in during the hold show with page 1 in the one swap, their covers asked as they come', () {
        fakeAsync((async) {
          final (:model, :changes, :inserts) = showing(async);
          http.officialPages[0] = items('a', 2);
          http.officialPages[1] = items('b', 2);
          http.officialPages[2] = [officialItem('BVa0'), officialItem('BVold0'), officialItem('BVc0')];
          unawaited(model.refresh());
          async.elapse(const Duration(milliseconds: 300));
          expect(http.officialAsked, [0, 1, 2], reason: 'asked while the TV is held');
          expect(bvids(model), ['BVold0'], reason: 'nothing shows before the minimum');
          expect(inserts, ['BVa0 BVa1 + BVb0 BVb1', 'BVa0 BVa1 BVb0 BVb1 + BVold0 BVc0']);
          expect(model.loading, isTrue);

          async.elapse(const Duration(milliseconds: 1200));
          expect(changes, [
            ['BVa0', 'BVa1', 'BVb0', 'BVb1', 'BVold0', 'BVc0'],
          ], reason: 'one swap; an old card an extra page brings moves up into the batch, as page 1 does');
          expect(model.dividerAt, isNull, reason: 'no card from before is left under it');
          expect([for (final card in model.refreshed) card.bvid], ['BVa0', 'BVa1']);
          expect(model.newest, model.cards);
          expect(model.loading, isFalse, reason: 'the extra pages are all in');

          http.officialPages[3] = items('d', 1);
          unawaited(model.loadMore());
          async.flushMicrotasks();
          expect(http.officialAsked, [0, 1, 2, 3], reason: 'load more goes on from the last extra page');
        });
      });

      test('an extra page in after the swap goes in under page 1, its covers asked before it shows', () {
        fakeAsync((async) {
          final (:model, :changes, :inserts) = showing(async);
          http.officialPages[0] = items('a', 2);
          http.officialPages[1] = items('b', 2);
          http.officialPages[2] = items('c', 1);
          final late = http.officialGates[1] = Completer<void>();
          unawaited(model.refresh());
          async.elapse(const Duration(milliseconds: 1500));
          expect(changes, [
            ['BVa0', 'BVa1', 'BVold0'],
          ], reason: 'page 1 never waits for them');
          expect(model.dividerAt, 2);
          expect(model.loading, isTrue);
          expect(model.canLoadMore, isFalse);

          late.complete();
          async.flushMicrotasks();
          expect(changes.sublist(1), [
            ['BVa0', 'BVa1', 'BVb0', 'BVb1', 'BVold0'],
            ['BVa0', 'BVa1', 'BVb0', 'BVb1', 'BVc0', 'BVold0'],
          ]);
          expect(inserts, [
            'BVa0 BVa1 + BVb0 BVb1',
            'BVa0 BVa1 BVb0 BVb1 + BVc0',
          ], reason: 'asked before the cards went in');
          expect(model.dividerAt, 5);
          expect(model.loading, isFalse);
          expect(http.officialAsked, [0, 1, 2]);
        });
      });

      test("a held pull's extra pages start at the release: a pull let go under its trigger costs one call", () {
        fakeAsync((async) {
          final (:model, :changes, inserts: _) = showing(async);
          http.officialPages[0] = items('a', 1);
          http.officialPages[1] = items('b', 1);
          model.pullArmed();
          async.elapse(const Duration(milliseconds: 600));
          expect(http.officialAsked, [0], reason: 'page 1 alone while held');
          model.pullDisarmed();
          async.elapse(const Duration(seconds: 2));
          expect(http.officialAsked, [0]);

          model.pullArmed();
          async.elapse(const Duration(milliseconds: 600));
          expect(http.officialAsked, [0], reason: 'the unseen answer is taken again');
          unawaited(model.refresh(pulled: true));
          async.flushMicrotasks();
          expect(http.officialAsked, [0, 1, 2], reason: 'the extra pages once let go');
          expect(changes, [
            ['BVa0', 'BVold0'],
            ['BVa0', 'BVb0', 'BVold0'],
          ], reason: 'held past the minimum already, page 1 shows at the release and the extra pages after');
        });
      });

      test('a refresh during the hold stops the extra pages of the one it replaced', () {
        fakeAsync((async) {
          final (:model, :changes, inserts: _) = showing(async);
          http.officialPages[0] = items('a', 1);
          http.officialPages[1] = items('b', 1);
          final gate = http.officialGates[1] = Completer<void>();
          unawaited(model.refresh());
          async.elapse(const Duration(milliseconds: 300));
          pages = 1;
          http.officialPages[0] = items('n', 1);
          unawaited(model.refresh());
          gate.complete();
          async.elapse(const Duration(seconds: 2));
          expect(changes, [
            ['BVn0', 'BVold0'],
          ]);
          expect(http.officialAsked, [0, 1, 0]);
          expect(model.loading, isFalse);
          final stopped = logs.events.singleWhere((event) => event.msg == 'feed extra pages stopped');
          expect(stopped.f['why']?.toJson(), 'refresh');
        });
      });

      test('an extra page that fails during the hold leaves page 1 to show on time', () {
        fakeAsync((async) {
          final (:model, :changes, inserts: _) = showing(async);
          http.officialPages[0] = items('a', 1);
          final gate = http.officialGates[1] = Completer<void>();
          String? result = 'unfinished';
          unawaited(model.refresh().then((value) => result = value));
          async.elapse(const Duration(milliseconds: 300));
          http.officialCode = -352;
          gate.complete();
          async.elapse(const Duration(milliseconds: 1200));
          expect(result, isNull);
          expect(changes, [
            ['BVa0', 'BVold0'],
          ]);
          expect(model.loading, isFalse);
          expect(model.error, isNull);
          expect(http.officialAsked, [0, 1]);
        });
      });
    });
  });
}
