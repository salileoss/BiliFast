import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/offline/auto/fav_auto_cache.dart';
import 'package:bilifast/offline/auto/fav_auto_cache_store.dart';
import 'package:bilifast/offline/auto/favourite_parts.dart';
import 'package:bilifast/offline/auto/folder_cache.dart';
import 'package:bilifast/offline/fake_offline_library.dart';
import 'package:bilifast/offline/offline_models.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'auto_cache_support.dart';

const folder = OfflineFavFolder(id: 32, title: '二乃');

/// A folder's videos and their views, from memory, 20 to a page. [calls] lists what was asked (`list 1`, `video 1001`);
/// [failures] makes a call throw, by `list <page>` or `video <aid>`; [holds] keeps one waiting.
class FakeFolderApi implements FolderCacheApi {
  FakeFolderApi({this.elapsed});

  /// Stamps each call with the test's clock when given.
  final Duration Function()? elapsed;

  final videos = <FavVideo>[];
  final details = <int, VideoDetail>{};
  final calls = <String>[];
  final stamps = <Duration>[];
  final failures = <String, Object>{};
  final holds = <String, Completer<void>>{};

  /// Adds a video of [parts] parts; [listed] is the part count the list gives (0: none given).
  void add(int aid, {int parts = 1, int? listed, bool invalid = false, VideoDetail? detail}) {
    videos.add(
      FavVideo(aid: aid, bvid: bvidOf(aid), title: '收藏标题$aid', parts: listed ?? parts, invalid: invalid),
    );
    details[aid] = detail ?? videoDetail(aid, parts: parts);
  }

  Future<T> _answer<T>(String call, T Function() value) async {
    calls.add(call);
    if (elapsed case final elapsed?) stamps.add(elapsed());
    if (holds[call] case final hold?) await hold.future;
    if (failures[call] case final failure?) throw failure;
    return value();
  }

  @override
  Future<FavFolderPage> folderVideos({required int folderId, required int page}) => _answer('list $page', () {
    final items = videos.skip((page - 1) * 20).take(20).toList();
    return FavFolderPage(videos: items, hasMore: videos.length > page * 20);
  });

  @override
  Future<VideoDetail> video({required int aid}) => _answer('video $aid', () {
    final detail = details[aid];
    if (detail == null) throw const BiliError.api(code: -404, message: '啥都木有');
    return detail;
  });
}

void main() {
  late FakeFolderApi api;
  late FakeOfflineLibrary library;
  late TestEnvironment environment;
  late MemorySink sink;
  late Logger logger;
  late FavAutoCacheStore holds;
  var now = DateTime(2026, 12, 2, 12);

  setUp(() {
    holds = FavAutoCacheStore.memory();
    now = DateTime(2026, 12, 2, 12);
    api = FakeFolderApi();
    library = FakeOfflineLibrary();
    environment = TestEnvironment();
    sink = MemorySink();
    logger = Logger(session: 'test')..add(sink);
  });

  FolderCache make({Duration gap = Duration.zero}) =>
      FolderCache(
        api: api,
        library: library,
        environment: environment,
        holds: holds,
        gap: gap,
        now: () => now,
        logger: logger,
      );

  List<OfflineRequest> queued() => [
    for (final batch in library.enqueued) ...batch.parts,
  ];

  OfflineItem cachedPart(int aid, {int parts = 3, int part = 1, OfflineFavFolder? folder}) => OfflineItem(
    request: favouriteParts(videoDetail(aid, parts: parts), folder)[part - 1],
    state: OfflineState.done,
    addedAt: DateTime(2026, 12, 1),
  );

  LogEvent line(String msg) => sink.events.singleWhere((event) => event.msg == msg);

  test('queues every part of every video on the folder\'s line, page after page', () async {
    for (var aid = 1001; aid <= 1025; aid++) {
      api.add(aid, parts: aid == 1001 ? 2 : 1);
    }
    final outcome = await make().cacheAll(folder);
    expect(outcome.stop, FolderCacheStop.finished);
    expect(outcome.queued, 25);
    expect(outcome.alreadyCached, 0);
    expect(outcome.invalid, 0);
    expect(api.calls.where((call) => call.startsWith('list')), ['list 1', 'list 2']);
    expect(api.calls.take(3), ['list 1', 'video 1001', 'video 1002']);
    expect(api.calls.indexOf('list 2'), api.calls.indexOf('video 1020') + 1);
    final parts = queued();
    expect(parts, hasLength(26));
    expect(parts.take(2).map((part) => part.cid), [10011, 10012]);
    expect(parts.every((part) => part.favFolder == folder && part.isAutoCached), isTrue);
    expect(library.enqueued.every((batch) => !batch.resume && batch.quality == null), isTrue);
  });

  test('an empty folder finishes after one list call', () async {
    final outcome = await make().cacheAll(folder);
    expect(outcome.stop, FolderCacheStop.finished);
    expect(api.calls, ['list 1']);
    expect(library.enqueued, isEmpty);
  });

  group('skips', () {
    test('已失效 videos without a view', () async {
      api
        ..add(1001, invalid: true)
        ..add(1002);
      final outcome = await make().cacheAll(folder);
      expect(api.calls, ['list 1', 'video 1002']);
      expect(outcome.invalid, 1);
      expect(outcome.queued, 1);
    });

    test('a video whose every part the list counts is cached, without a view', () async {
      library = FakeOfflineLibrary(items: [for (var part = 1; part <= 3; part++) cachedPart(1001, part: part)]);
      api
        ..add(1001, parts: 3)
        ..add(1002);
      final outcome = await make().cacheAll(folder);
      expect(api.calls, ['list 1', 'video 1002']);
      expect(outcome.alreadyCached, 1);
      expect(outcome.queued, 1);
    });

    test('a list without the part count asks the view, which finds it cached', () async {
      library = FakeOfflineLibrary(items: [cachedPart(1001, parts: 1)]);
      api.add(1001, listed: 0);
      final outcome = await make().cacheAll(folder);
      expect(api.calls, ['list 1', 'video 1001']);
      expect(outcome.alreadyCached, 1);
      expect(outcome.queued, 0);
      expect(library.enqueued, isEmpty);
    });

    test('a video gone from its view counts as 已失效 and the run goes on', () async {
      api
        ..add(1001)
        ..add(1002);
      api.failures['video 1001'] = const BiliError.api(code: 62002, message: '稿件不可见');
      final outcome = await make().cacheAll(folder);
      expect(api.calls, ['list 1', 'video 1001', 'video 1002']);
      expect(outcome.invalid, 1);
      expect(outcome.queued, 1);
      expect(outcome.stop, FolderCacheStop.finished);
    });

    test('a page the app can\'t show counts as 已失效', () async {
      final plain = videoDetail(1001);
      api.add(
        1001,
        detail: VideoDetail(
          bvid: plain.bvid,
          aid: plain.aid,
          title: plain.title,
          cover: plain.cover,
          pubdate: 0,
          duration: plain.duration,
          desc: '',
          descParts: const [],
          copyright: 1,
          owner: plain.owner,
          stat: plain.stat,
          pages: plain.pages,
          season: null,
          staff: const [],
          width: 1920,
          height: 1080,
          honor: null,
          redirectURL: 'https://www.bilibili.com/bangumi/play/ep1',
        ),
      );
      final outcome = await make().cacheAll(folder);
      expect(outcome.invalid, 1);
      expect(library.enqueued, isEmpty);
    });
  });

  group('a part already cached', () {
    test('keeps the video on its folder\'s line: only the missing parts go there', () async {
      const other = OfflineFavFolder(id: 33, title: '三玖');
      library = FakeOfflineLibrary(items: [cachedPart(1001, folder: other)]);
      api.add(1001, parts: 3);
      final outcome = await make().cacheAll(folder);
      expect(outcome.queued, 1);
      expect(queued().map((part) => part.cid), [10012, 10013]);
      expect(queued().every((part) => part.favFolder == other), isTrue);
    });

    test('from the 缓存 sheet, keeps the rest off any folder but auto-cached', () async {
      library = FakeOfflineLibrary(items: [cachedPart(1001)]);
      api.add(1001, parts: 3);
      await make().cacheAll(folder);
      expect(queued().map((part) => part.cid), [10012, 10013]);
      expect(queued().every((part) => part.favFolder == null && part.isAutoCached), isTrue);
    });
  });

  group('asks nothing', () {
    test('while the library is held for risk control', () async {
      api.add(1001);
      library.heldForRiskControl = true;
      final outcome = await make().cacheAll(folder);
      expect(outcome.stop, FolderCacheStop.riskControl);
      expect(api.calls, isEmpty);
    });

    test('logged out', () async {
      api.add(1001);
      environment.set(const LoggedOut());
      final outcome = await make().cacheAll(folder);
      expect(outcome.stop, FolderCacheStop.loggedOut);
      expect(api.calls, isEmpty);
    });

    test('while 收藏后自动缓存 is held for risk control', () async {
      api.add(1001);
      holds.hold(now.add(const Duration(hours: 1)));
      expect((await make().cacheAll(folder)).stop, FolderCacheStop.riskControl);
      expect(api.calls, isEmpty);
      now = now.add(const Duration(hours: 2));
      expect((await make().cacheAll(folder)).stop, FolderCacheStop.finished);
    });

    test('after its own risk control, for 6 h, and holds 收藏后自动缓存 too', () async {
      api.add(1001);
      api.failures['video 1001'] = const BiliError.api(code: -352, message: '风控校验失败');
      final cache = make();
      expect((await cache.cacheAll(folder)).stop, FolderCacheStop.riskControl);
      expect(holds.heldUntil, now.add(FavAutoCache.riskHold));
      api.calls.clear();
      expect((await cache.cacheAll(folder)).stop, FolderCacheStop.riskControl);
      expect(api.calls, isEmpty);
    });

    test('before the account is known', () async {
      environment.set(const AccountUnknown());
      expect((await make().cacheAll(folder)).stop, FolderCacheStop.loggedOut);
      expect(api.calls, isEmpty);
    });
  });

  group('stops, retrying nothing,', () {
    Future<FolderCacheOutcome> failing(String call, Object error) {
      api
        ..add(1001)
        ..add(1002);
      api.failures[call] = error;
      return make().cacheAll(folder);
    }

    final cases = <(String, Object, FolderCacheStop)>[
      ('list 1', const BiliError.api(code: -101, message: '账号未登录'), FolderCacheStop.loggedOut),
      ('video 1001', const BiliError.api(code: -101, message: '账号未登录'), FolderCacheStop.loggedOut),
      ('list 1', const BiliError.api(code: -352, message: '风控校验失败'), FolderCacheStop.riskControl),
      ('video 1001', const BiliError.api(code: -412, message: '请求被拦截'), FolderCacheStop.riskControl),
      ('video 1001', const BiliError.http(412), FolderCacheStop.riskControl),
      ('list 1', const BiliError.network('timedOut'), FolderCacheStop.failed),
      ('video 1001', const BiliError.api(code: -400, message: '请求错误'), FolderCacheStop.failed),
      ('video 1001', const BiliError.decoding('pages'), FolderCacheStop.failed),
    ];
    for (final (call, error, stop) in cases) {
      test('on $call answering $error', () async {
        final outcome = await failing(call, error);
        expect(outcome.stop, stop);
        expect(api.calls.last, call);
        expect(api.calls.where((asked) => asked == call), hasLength(1));
        expect(library.enqueued, isEmpty);
        expect((line('folder cache failed').f['error']! as LogString).value, isNot(contains('BiliError')));
      });
    }

    test('when the library is held for risk control mid-run, before it queues', () async {
      api.add(1001);
      final hold = api.holds['video 1001'] = Completer<void>();
      final run = make().cacheAll(folder);
      await pumpEventQueue();
      library.heldForRiskControl = true;
      hold.complete();
      final outcome = await run;
      expect(outcome.stop, FolderCacheStop.riskControl);
      expect(library.enqueued, isEmpty);
    });

    test('when the account logs out mid-run', () async {
      api
        ..add(1001)
        ..add(1002);
      final hold = api.holds['video 1001'] = Completer<void>();
      final run = make().cacheAll(folder);
      await pumpEventQueue();
      environment.set(const LoggedOut());
      hold.complete();
      final outcome = await run;
      expect(outcome.stop, FolderCacheStop.loggedOut);
      expect(library.enqueued, isEmpty);
      expect(api.calls, ['list 1', 'video 1001']);
    });

    test('when another account logs in mid-run', () async {
      api.add(1001);
      final hold = api.holds['video 1001'] = Completer<void>();
      final run = make().cacheAll(folder);
      await pumpEventQueue();
      environment.set(loggedIn, mid: 2);
      hold.complete();
      expect((await run).stop, FolderCacheStop.failed);
      expect(library.enqueued, isEmpty);
    });
  });

  test('a second folder waits for the first run, so two never call at once', () async {
    api
      ..add(1001)
      ..add(1002);
    final hold = api.holds['video 1001'] = Completer<void>();
    final cache = make();
    final first = cache.cacheAll(folder);
    final second = cache.cacheAll(const OfflineFavFolder(id: 77, title: '另一个'));
    await pumpEventQueue();
    expect(api.calls, ['list 1', 'video 1001']);
    expect(cache.isRunning(77), isTrue);
    hold.complete();
    await first;
    await second;
    expect(api.calls.where((call) => call == 'list 1'), hasLength(2));
    expect(api.calls.indexOf('video 1002'), lessThan(api.calls.lastIndexOf('list 1')));
  });

  test('waits the gap before every call after the first', () {
    fakeAsync((async) {
      api = FakeFolderApi(elapsed: () => async.elapsed);
      for (var aid = 1001; aid <= 1021; aid++) {
        api.add(aid);
      }
      FolderCacheOutcome? outcome;
      make(gap: const Duration(seconds: 1)).cacheAll(folder).then((value) => outcome = value);
      async.flushMicrotasks();
      expect(api.calls, ['list 1']);
      async.elapse(const Duration(milliseconds: 999));
      expect(api.calls, ['list 1'], reason: 'nothing before the gap');
      async.elapse(const Duration(seconds: 30));
      expect(outcome?.stop, FolderCacheStop.finished);
      expect(api.calls, [
        'list 1',
        for (var aid = 1001; aid <= 1020; aid++) 'video $aid',
        'list 2',
        'video 1021',
      ]);
      expect(api.stamps, [for (var second = 0; second < 23; second++) Duration(seconds: second)]);
    });
  });

  test('looks at most maxVideos videos with a view a run, then stops with limit', () async {
    for (var aid = 1001; aid <= 1000 + FolderCache.maxVideos + 1; aid++) {
      api.add(aid);
    }
    final outcome = await make().cacheAll(folder);
    expect(outcome.stop, FolderCacheStop.limit);
    expect(outcome.queued, FolderCache.maxVideos);
    expect(api.calls.where((call) => call.startsWith('video')), hasLength(FolderCache.maxVideos));
    expect(api.calls, isNot(contains('video ${1001 + FolderCache.maxVideos}')));
    expect(api.calls.last, 'list 11', reason: 'the page that holds the next video, which waits for another tap');
  });

  test('a folder of exactly maxVideos finishes', () async {
    for (var aid = 1001; aid <= 1000 + FolderCache.maxVideos; aid++) {
      api.add(aid);
    }
    expect((await make().cacheAll(folder)).stop, FolderCacheStop.finished);
  });

  test('one run per folder: a second tap shares the first run', () async {
    api.add(1001);
    final hold = api.holds['list 1'] = Completer<void>();
    final cache = make();
    expect(cache.isRunning(folder.id), isFalse);
    final first = cache.cacheAll(folder);
    final second = cache.cacheAll(folder);
    expect(identical(first, second), isTrue);
    expect(cache.isRunning(folder.id), isTrue);
    expect(cache.isRunning(33), isFalse);
    hold.complete();
    await first;
    expect(cache.isRunning(folder.id), isFalse);
    expect(api.calls.where((call) => call == 'list 1'), hasLength(1));
    expect(library.enqueued, hasLength(1));
    final again = cache.cacheAll(folder);
    expect(identical(again, first), isFalse);
    await again;
  });

  test('logs one line at the start and one at the end', () async {
    api
      ..add(1001)
      ..add(1002, invalid: true);
    await make().cacheAll(folder);
    expect(line('folder cache start').f, {'folder': const LogInt(32)});
    expect(line('folder cache end').f, {
      'folder': const LogInt(32),
      'queued': const LogInt(1),
      'cached': const LogInt(0),
      'invalid': const LogInt(1),
      'views': const LogInt(1),
      'stop': const LogString('finished'),
    });
  });
}
