import 'dart:convert';
import 'dart:io';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bilifast/offline/auto/fav_auto_cache_store.dart';
import 'package:bilifast/offline/auto/favourite_parts.dart';
import 'package:bilifast/offline/offline_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'auto_cache_support.dart';

void main() {
  late Directory folder;
  late String path;
  late MemorySink sink;
  late Logger logger;

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('fav_auto_cache');
    path = '${folder.path}${Platform.pathSeparator}fav_auto_cache.json';
    sink = MemorySink();
    logger = Logger(session: 'test')..add(sink);
  });

  tearDown(() async {
    if (await folder.exists()) await folder.delete(recursive: true);
  });

  group('the store', () {
    test('keeps each account\'s baseline, seen and waiting favourites across launches', () async {
      final store = await FavAutoCacheStore.load(path, logger: logger);
      store
        ..baseline(1, [11, 12], more: true)
        ..wait(1, const FavWaiting(aid: 13, folder: OfflineFavFolder(id: 5, title: '二乃')), seen: false)
        ..wait(1, const FavWaiting(aid: 14), seen: true)
        ..see(2, [21]);
      expect(store.refused(1, 14), 1);
      await store.settle();

      final again = await FavAutoCacheStore.load(path, logger: logger);
      expect(again.baselined(1), isTrue);
      expect(again.hasOlder(1), isTrue);
      expect(again.baselined(2), isFalse);
      expect(again.hasOlder(2), isFalse);
      expect([11, 12, 14].every((aid) => again.seen(1, aid)), isTrue);
      expect(again.seen(1, 13), isFalse);
      expect(again.known(1, 13), isTrue);
      expect(again.waiting(1), const [
        FavWaiting(aid: 13, folder: OfflineFavFolder(id: 5, title: '二乃')),
        FavWaiting(aid: 14, tries: 1),
      ]);
      expect(again.seen(2, 21), isTrue);
    });

    test('a waiting favourite told again keeps its place and takes the newer folder', () {
      final store = FavAutoCacheStore.memory(logger: logger)
        ..wait(1, const FavWaiting(aid: 13), seen: true)
        ..wait(1, const FavWaiting(aid: 14), seen: true)
        ..wait(1, const FavWaiting(aid: 13, folder: OfflineFavFolder(id: 5, title: '二乃')), seen: false);
      expect(store.waiting(1).map((entry) => entry.aid), [13, 14]);
      expect(store.waiting(1).first.folder?.id, 5);
    });

    test('seen favourites are capped, the oldest dropped first', () {
      final store = FavAutoCacheStore.memory(logger: logger)
        ..see(1, [for (var aid = 1; aid <= FavAutoCacheStore.seenLimit + 5; aid++) aid]);
      expect(store.seen(1, 5), isFalse);
      expect(store.seen(1, 6), isTrue);
      expect(store.seen(1, FavAutoCacheStore.seenLimit + 5), isTrue);
    });

    test('waiting favourites are capped, the oldest dropped first and logged', () {
      final store = FavAutoCacheStore.memory(logger: logger);
      for (var aid = 1; aid <= FavAutoCacheStore.waitingLimit + 2; aid++) {
        store.wait(1, FavWaiting(aid: aid), seen: true);
      }
      final waiting = store.waiting(1).map((entry) => entry.aid);
      expect(waiting, hasLength(FavAutoCacheStore.waitingLimit));
      expect(waiting.first, 3);
      expect(waiting.last, FavAutoCacheStore.waitingLimit + 2);
      expect(store.seen(1, 1), isTrue, reason: 'dropped, it is still no new favourite');
      final dropped = sink.events.where((event) => event.msg == 'fav auto cache waiting dropped');
      expect(dropped.map((event) => event.f['count']), const [LogInt(1), LogInt(1)]);
    });

    test('clear drops every account and keeps a hold', () async {
      final store = await FavAutoCacheStore.load(path, logger: logger);
      final until = DateTime(2026, 11, 30, 18);
      store
        ..baseline(1, [11])
        ..hold(until)
        ..clear();
      await store.settle();
      final again = await FavAutoCacheStore.load(path, logger: logger);
      expect(again.baselined(1), isFalse);
      expect(again.seen(1, 11), isFalse);
      expect(again.heldUntil, until);
    });

    test('a hold is kept across launches beside the accounts', () async {
      final store = await FavAutoCacheStore.load(path, logger: logger);
      final until = DateTime(2026, 11, 30, 18);
      store
        ..hold(until)
        ..baseline(1, [11]);
      await store.settle();
      final again = await FavAutoCacheStore.load(path, logger: logger);
      expect(again.heldUntil, until);
      expect(again.baselined(1), isTrue);
      expect(sink.events.map((event) => event.msg), isNot(contains('fav auto cache store entries ignored')));
      expect((await FavAutoCacheStore.load(null, logger: logger)).heldUntil, isNull);
    });

    test('an unreadable file is set aside and the store starts empty', () async {
      await File(path).writeAsString('{not json');
      final store = await FavAutoCacheStore.load(path, logger: logger);
      expect(store.baselined(1), isFalse);
      expect(File('$path.bad').existsSync(), isTrue);
      expect(sink.events.map((event) => event.msg), contains('fav auto cache store unreadable, starting empty'));
    });

    test('an account of the wrong shape is skipped, the rest read', () async {
      await File(path).writeAsString(
        jsonEncode({
          'x': {'baselined': true},
          '7': 'no',
          '1': {
            'baselined': true,
            'seen': [11, 'a'],
            'waiting': [
              {'aid': 13},
              {'aid': 'b'},
            ],
          },
        }),
      );
      final store = await FavAutoCacheStore.load(path, logger: logger);
      expect(store.baselined(1), isTrue);
      expect(store.seen(1, 11), isTrue);
      expect(store.waiting(1), const [FavWaiting(aid: 13)]);
    });
  });

  group('favouriteParts', () {
    const folder = OfflineFavFolder(id: 5, title: '二乃');

    test('a video of one part has no part title', () {
      final parts = favouriteParts(videoDetail(3001), folder);
      expect(parts, hasLength(1));
      final part = parts.single;
      expect(part.cid, 30011);
      expect(part.page, 1);
      expect(part.partTitle, isNull);
      expect(part.title, '视频标题3001');
      expect(part.ownerName, '演示UP主');
      expect(part.ownerFace, isNotEmpty);
      expect(part.collection, isNull);
      expect(part.favFolder, folder);
    });

    test('a video in a 合集 keeps the 合集 and its place across the sections', () {
      SeasonEpisode episode(int aid) => SeasonEpisode(
        aid: aid,
        bvid: bvidOf(aid),
        cid: aid * 10 + 1,
        title: '',
        cover: '',
        duration: 1,
        pubdate: 0,
        views: 0,
        danmaku: 0,
      );
      final season = UgcSeason(
        id: 77,
        title: '星铁',
        intro: '',
        sections: [
          SeasonSection(id: 1, title: '', episodes: [episode(3000), episode(3002)]),
          SeasonSection(id: 2, title: '', episodes: [episode(3001)]),
        ],
      );
      final parts = favouriteParts(videoDetail(3001, parts: 2, season: season), folder);
      expect(parts.map((part) => part.collection).toSet(), {const OfflineCollection(id: 77, title: '星铁', index: 2)});
      expect(parts.map((part) => part.partTitle), ['第1话', '第2话']);
      expect(parts.map((part) => part.page), [1, 2]);
    });

    test('a page the video page can\'t show has nothing to cache', () {
      final detail = videoDetail(3001);
      final redirected = VideoDetail(
        bvid: detail.bvid,
        aid: detail.aid,
        title: detail.title,
        cover: detail.cover,
        pubdate: 0,
        duration: 1,
        desc: '',
        descParts: const [],
        copyright: 1,
        owner: detail.owner,
        stat: detail.stat,
        pages: detail.pages,
        season: null,
        staff: const [],
        width: 1,
        height: 1,
        honor: null,
        redirectURL: 'https://www.bilibili.com/bangumi/play/ep1',
      );
      expect(favouriteParts(redirected, folder), isEmpty);
    });
  });
}
